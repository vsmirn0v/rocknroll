import UIKit

struct ParticipantStatus: Equatable {
    let id: String
    let name: String
    let isLocal: Bool
    let microphoneOn: Bool
    let cameraOn: Bool
    let screenShareOn: Bool
    let isSpeaking: Bool
    let videoKey: String?
    let shareKey: String?
}

struct ParticipantVolumeControls {
    var level: (String) -> Double
    var setLevel: (Double, String) -> Void
}

final class ParticipantPanelViewController: UIViewController, UISearchBarDelegate, UITableViewDelegate {
    var onDismiss: (() -> Void)?
    var onClose: (() -> Void)?
    var onPin: ((String?) -> Void)?
    var onMoreControls: (() -> Void)?
    var volumeControls: ParticipantVolumeControls?
    private(set) var roster = ParticipantRoster()
    private var lastStatuses: [ParticipantStatus] = []
    let tableView = UITableView(frame: .zero, style: .plain)
    let searchBar = UISearchBar()
    private let resultLabel = UILabel()
    private let emptyLabel = UILabel()
    private var pinnedKey: String?
    private weak var detail: ParticipantDetailViewController?
    private enum Section: Hashable { case participants, actions }
    private enum Row: Hashable { case participant(String), automatic, more }
    private var source: UITableViewDiffableDataSource<Section, Row>!

    override func viewDidLoad() {
        super.viewDidLoad()
        overrideUserInterfaceStyle = .dark
        view.backgroundColor = .systemBackground
        view.tintColor = .label
        navigationItem.rightBarButtonItem = UIBarButtonItem(
            barButtonSystemItem: .close, target: self, action: #selector(close))
        navigationItem.rightBarButtonItem?.tintColor = .secondaryLabel
        navigationItem.rightBarButtonItem?.accessibilityLabel = L("Done")
        navigationItem.rightBarButtonItem?.accessibilityIdentifier = "participant.close"
        navigationItem.backButtonTitle = L("Participants")
        searchBar.placeholder = L("Search participants")
        searchBar.accessibilityIdentifier = "participant.search"
        searchBar.searchTextField.accessibilityLabel = L("Search participants")
        searchBar.searchTextField.autocorrectionType = .no
        searchBar.searchTextField.autocapitalizationType = .none
        searchBar.searchBarStyle = .minimal
        searchBar.delegate = self
        resultLabel.font = .preferredFont(forTextStyle: .caption1)
        resultLabel.adjustsFontForContentSizeCategory = true
        resultLabel.textColor = .secondaryLabel
        resultLabel.numberOfLines = 0
        resultLabel.accessibilityIdentifier = "participant.search.results"
        let search = UIStackView(arrangedSubviews: [searchBar, resultLabel])
        search.axis = .vertical
        search.spacing = 2
        search.layoutMargins = UIEdgeInsets(top: 0, left: 8, bottom: 8, right: 8)
        search.isLayoutMarginsRelativeArrangement = true
        tableView.delegate = self
        tableView.accessibilityIdentifier = "Participant list"
        tableView.backgroundColor = .systemBackground
        tableView.keyboardDismissMode = .interactive
        tableView.rowHeight = UITableView.automaticDimension
        tableView.estimatedRowHeight = 64
        tableView.separatorInset = UIEdgeInsets(top: 0, left: 60, bottom: 0, right: 16)
        tableView.register(ParticipantListCell.self, forCellReuseIdentifier: "participant")
        emptyLabel.textColor = .secondaryLabel
        emptyLabel.font = .preferredFont(forTextStyle: .body)
        emptyLabel.adjustsFontForContentSizeCategory = true
        emptyLabel.numberOfLines = 0
        emptyLabel.textAlignment = .center
        for child in [search, tableView] {
            child.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(child)
        }
        NSLayoutConstraint.activate([
            search.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 8),
            search.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -8),
            search.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            tableView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            tableView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            tableView.topAnchor.constraint(equalTo: search.bottomAnchor),
            tableView.bottomAnchor.constraint(equalTo: view.keyboardLayoutGuide.topAnchor)
        ])
        source = UITableViewDiffableDataSource<Section, Row>(tableView: tableView) { [weak self] table, path, row in
            guard let self else { return nil }
            switch row {
            case .participant(let id):
                let cell = table.dequeueReusableCell(withIdentifier: "participant", for: path) as! ParticipantListCell
                if let status = self.roster.participants[id] { _ = self.configure(cell, status: status) }
                return cell
            case .automatic, .more:
                let cell = UITableViewCell(style: .default, reuseIdentifier: nil)
                var content = cell.defaultContentConfiguration()
                content.text = row == .automatic ? L("Return to automatic view") : L("More participant controls")
                content.textProperties.color = .label
                cell.contentConfiguration = content
                cell.accessibilityIdentifier = row == .automatic ? "participant.automatic" : "participant.more"
                cell.accessibilityTraits.insert(.button)
                return cell
            }
        }
        refresh(preservePosition: false)
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        if isViewLoaded { refresh(preservePosition: true) }
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        onDismiss?()
    }

    func update(_ statuses: [ParticipantStatus], pinnedKey: String?) {
        // Audio-level callbacks often repeat the same roster. Keep the existing
        // fast path so an open participant sheet does no work for unchanged state.
        guard self.pinnedKey != pinnedKey || lastStatuses != statuses else { return }
        lastStatuses = statuses
        roster.update(statuses)
        self.pinnedKey = pinnedKey
        updateDetail()
        if isViewLoaded { refresh(preservePosition: true) }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        guard let navigation = navigationController, navigation.modalPresentationStyle == .popover else { return }
        let size = CGSize(width: 440, height: min(600, max(260, tableView.contentSize.height + 130)))
        if navigation.preferredContentSize != size { navigation.preferredContentSize = size }
    }

    func searchBar(_ searchBar: UISearchBar, textDidChange searchText: String) {
        roster.query = searchText
        refresh(preservePosition: false)
    }

    func searchBarSearchButtonClicked(_ searchBar: UISearchBar) { searchBar.resignFirstResponder() }

    func searchBarTextDidBeginEditing(_ searchBar: UISearchBar) {
        guard let sheet = navigationController?.sheetPresentationController,
              sheet.detents.contains(where: { $0.identifier == .large }) else { return }
        sheet.animateChanges { sheet.selectedDetentIdentifier = .large }
    }

    private func refresh(preservePosition: Bool) {
        title = L("Participants") + " · \(roster.orderedIDs.count)"
        let visible = roster.visibleIDs
        let filtering = !roster.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        resultLabel.text = L("%d of %d participants", visible.count, roster.orderedIDs.count)
        resultLabel.isHidden = !filtering
        emptyLabel.text = filtering ? L("No participants found") : L("No musicians are connected yet.")
        tableView.backgroundView = visible.isEmpty ? emptyLabel : nil
        var snapshot = NSDiffableDataSourceSnapshot<Section, Row>()
        snapshot.appendSections([.participants, .actions])
        snapshot.appendItems(visible.map(Row.participant), toSection: .participants)
        if pinnedKey != nil, onPin != nil { snapshot.appendItems([.automatic], toSection: .actions) }
        if onMoreControls != nil { snapshot.appendItems([.more], toSection: .actions) }
        if source.snapshot().itemIdentifiers == snapshot.itemIdentifiers {
            updateVisibleCells()
            if !preservePosition { tableView.setContentOffset(CGPoint(x: 0, y: -tableView.adjustedContentInset.top), animated: false) }
            return
        }
        let offset = tableView.contentOffset
        let anchor = tableView.indexPathsForVisibleRows?.sorted().first
        let anchorRow = anchor.flatMap { source.itemIdentifier(for: $0) }
        let anchorDelta = anchor.map { tableView.rectForRow(at: $0).minY - offset.y }
        source.apply(snapshot, animatingDifferences: false) { [weak self] in
            guard let self else { return }
            self.tableView.layoutIfNeeded()
            var y = preservePosition ? offset.y : -self.tableView.adjustedContentInset.top
            if preservePosition, let anchorRow, let path = self.source.indexPath(for: anchorRow), let anchorDelta {
                y = self.tableView.rectForRow(at: path).minY - anchorDelta
            }
            let minimum = -self.tableView.adjustedContentInset.top
            let maximum = max(minimum, self.tableView.contentSize.height - self.tableView.bounds.height + self.tableView.adjustedContentInset.bottom)
            self.tableView.setContentOffset(CGPoint(x: 0, y: min(maximum, max(minimum, y))), animated: false)
            self.updateVisibleCells()
        }
    }

    private func updateVisibleCells() {
        var changedHeight = false
        for path in tableView.indexPathsForVisibleRows ?? [] {
            guard case .participant(let id) = source.itemIdentifier(for: path),
                  let status = roster.participants[id], let cell = tableView.cellForRow(at: path) as? ParticipantListCell else { continue }
            changedHeight = configure(cell, status: status) || changedHeight
        }
        if changedHeight {
            let offset = tableView.contentOffset
            UIView.performWithoutAnimation {
                tableView.beginUpdates()
                tableView.endUpdates()
                tableView.setContentOffset(offset, animated: false)
            }
        }
    }

    private func configure(_ cell: ParticipantListCell, status: ParticipantStatus) -> Bool {
        cell.configure(status, volume: volumeControls?.level(status.id), pinned: [status.videoKey, status.shareKey].compactMap { $0 }.contains { $0 == pinnedKey })
    }

    func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        switch source.itemIdentifier(for: indexPath) {
        case .participant(let id):
            guard let status = roster.participants[id] else { return }
            searchBar.resignFirstResponder()
            let controller = ParticipantDetailViewController(status: status)
            controller.onPin = { [weak self] key in self?.onPin?(key) }
            controller.onVolumeChange = { [weak self] in self?.updateVisibleCells() }
            controller.onClose = { [weak self] in self?.close() }
            detail = controller
            updateDetail()
            navigationController?.pushViewController(controller, animated: true)
        case .automatic: onPin?(nil)
        case .more:
            guard let onMoreControls else { return }
            dismiss(animated: true, completion: onMoreControls)
        case nil: break
        }
    }

    private func updateDetail() {
        guard let detail else { return }
        detail.update(roster.participants[detail.participantID], pinnedKey: pinnedKey,
            volumeControls: volumeControls, canPin: onPin != nil)
    }

    @objc private func close() {
        if let onClose { onClose() }
        else { dismiss(animated: true) }
    }
}

private final class ParticipantListCell: UITableViewCell {
    private let avatar = UILabel()
    private let name = UILabel()
    private let annotation = UILabel()
    private let speaking = UIImageView(image: UIImage(systemName: "waveform"))
    private let sharing = UIImageView(image: UIImage(systemName: "rectangle.on.rectangle"))
    private let microphone = UIImageView()

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        backgroundColor = .systemBackground
        accessoryType = .disclosureIndicator
        avatar.backgroundColor = .tertiarySystemFill
        avatar.textColor = .secondaryLabel
        avatar.textAlignment = .center
        avatar.font = UIFontMetrics(forTextStyle: .caption1).scaledFont(
            for: .systemFont(ofSize: 12, weight: .medium), maximumPointSize: 18)
        avatar.adjustsFontForContentSizeCategory = true
        avatar.isAccessibilityElement = false
        avatar.layer.cornerRadius = 18
        avatar.clipsToBounds = true
        name.font = .preferredFont(forTextStyle: .body)
        name.adjustsFontForContentSizeCategory = true
        name.numberOfLines = 0
        annotation.font = .preferredFont(forTextStyle: .caption1)
        annotation.adjustsFontForContentSizeCategory = true
        annotation.textColor = .secondaryLabel
        annotation.numberOfLines = 0
        let identity = UIStackView(arrangedSubviews: [name, annotation])
        identity.axis = .vertical
        identity.spacing = 2
        let indicators = UIStackView(arrangedSubviews: [speaking, sharing, microphone])
        indicators.spacing = 6
        for icon in [speaking, sharing, microphone] {
            icon.contentMode = .scaleAspectFit
            icon.tintColor = .secondaryLabel
            let width = icon.widthAnchor.constraint(equalToConstant: 16)
            width.priority = .init(999)
            width.isActive = true
            icon.heightAnchor.constraint(equalToConstant: 18).isActive = true
        }
        speaking.tintColor = .systemGreen
        sharing.tintColor = .systemTeal
        let row = UIStackView(arrangedSubviews: [avatar, identity, indicators])
        row.spacing = 10
        row.alignment = .center
        row.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(row)
        NSLayoutConstraint.activate([
            avatar.widthAnchor.constraint(equalToConstant: 36), avatar.heightAnchor.constraint(equalToConstant: 36),
            row.leadingAnchor.constraint(equalTo: contentView.layoutMarginsGuide.leadingAnchor),
            row.trailingAnchor.constraint(equalTo: contentView.layoutMarginsGuide.trailingAnchor),
            row.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 11),
            row.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -11),
            contentView.heightAnchor.constraint(greaterThanOrEqualToConstant: 60)
        ])
        isAccessibilityElement = true
        accessibilityTraits = [.button]
    }
    required init?(coder: NSCoder) { nil }

    func configure(_ status: ParticipantStatus, volume: Double?, pinned: Bool) -> Bool {
        let notes = [status.screenShareOn ? L("Sharing screen") : nil,
                     status.volumeAnnotation(volume), pinned ? L("Pinned") : nil].compactMap { $0 }
        let summary = notes.joined(separator: " · ")
        let changedHeight = name.text != status.displayName || annotation.text != summary
        name.text = status.displayName
        avatar.text = status.initials
        speaking.isHidden = !status.speaking
        sharing.isHidden = !status.screenShareOn
        microphone.image = UIImage(systemName: status.microphoneOn ? "mic" : "mic.slash")
        annotation.text = summary
        annotation.isHidden = notes.isEmpty
        accessibilityIdentifier = "participant.row." + status.id
        accessibilityLabel = status.displayName
        accessibilityValue = ([status.mediaDescription, status.speaking ? L("Speaking") : nil] + notes).compactMap { $0 }.joined(separator: ", ")
        accessibilityHint = L("Participant details")
        return changedHeight
    }
}
