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
    var volumeControls: ParticipantVolumeControls? {
        didSet {
            guard isViewLoaded else { return }
            updateDetail()
            refresh(preservePosition: true)
        }
    }
    private(set) var showsVolumes = false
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
    private lazy var volumesButton = UIBarButtonItem(title: nil, style: .plain,
        target: self, action: #selector(toggleVolumes))
    private var refreshPending = false
    private var pendingPreservesPosition = true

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
        guard !isAdjustingVolume else {
            refreshPending = true
            pendingPreservesPosition = pendingPreservesPosition && preservePosition
            return
        }
        title = L("Participants") + " · \(roster.orderedIDs.count)"
        updateVolumesButton()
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
        guard !isAdjustingVolume else { refreshPending = true; return }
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
        cell.onOpenDetails = { [weak self] in self?.showDetail(for: status.id) }
        cell.onVolumeInteractionEnded = { [weak self] in
            // UIControl clears isTracking after delivering its final touch event.
            DispatchQueue.main.async { self?.flushDeferredRefresh() }
        }
        cell.onVolumeChange = { [weak self, weak cell] value in
            guard let self, self.showsVolumes, let current = self.roster.participants[status.id],
                  !current.isLocal, let controls = self.volumeControls else { return }
            controls.setLevel(min(2, max(0, (value * 20).rounded() / 20)), current.id)
            cell?.updateInlineVolume(controls.level(current.id))
            self.updateDetail()
        }
        return cell.configure(status, volume: status.isLocal ? nil : volumeControls?.level(status.id),
            pinned: [status.videoKey, status.shareKey].compactMap { $0 }.contains { $0 == pinnedKey },
            showsVolumes: showsVolumes)
    }

    private func updateVolumesButton() {
        let available = volumeControls != nil && roster.participants.values.contains { !$0.isLocal }
        volumesButton.title = showsVolumes ? L("Done") : L("Volumes")
        volumesButton.accessibilityLabel = showsVolumes ? L("Done adjusting volumes") : L("Volumes")
        volumesButton.accessibilityIdentifier = "participant.volumes.toggle"
        volumesButton.accessibilityTraits = showsVolumes ? [.button, .selected] : [.button]
        navigationItem.leftBarButtonItem = available ? volumesButton : nil
    }

    @objc func toggleVolumes() {
        guard volumeControls != nil, roster.participants.values.contains(where: { !$0.isLocal }) else { return }
        let anchor = tableView.indexPathsForVisibleRows?.sorted().first
        let offset = tableView.contentOffset
        let delta = anchor.map { tableView.rectForRow(at: $0).minY - offset.y }
        showsVolumes.toggle()
        updateVolumesButton()
        // A mode change invalidates every cached row height. Value changes below
        // only update the retained slider and its readout, never reload the list.
        UIView.performWithoutAnimation {
            tableView.reloadData()
            tableView.layoutIfNeeded()
            let y = anchor.flatMap { path in delta.map { tableView.rectForRow(at: path).minY - $0 } } ?? offset.y
            let minimum = -tableView.adjustedContentInset.top
            let maximum = max(minimum, tableView.contentSize.height - tableView.bounds.height + tableView.adjustedContentInset.bottom)
            tableView.setContentOffset(CGPoint(x: 0, y: min(maximum, max(minimum, y))), animated: false)
        }
    }

    private var isAdjustingVolume: Bool {
        tableView.visibleCells.contains { ($0 as? ParticipantListCell)?.isTrackingVolume == true }
    }

    private func flushDeferredRefresh() {
        guard refreshPending, !isAdjustingVolume else { return }
        let preservePosition = pendingPreservesPosition
        refreshPending = false
        pendingPreservesPosition = true
        refresh(preservePosition: preservePosition)
    }

    func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        switch source.itemIdentifier(for: indexPath) {
        case .participant(let id):
            showDetail(for: id)
        case .automatic: onPin?(nil)
        case .more:
            guard let onMoreControls else { return }
            dismiss(animated: true, completion: onMoreControls)
        case nil: break
        }
    }

    private func showDetail(for id: String) {
        guard let status = roster.participants[id] else { return }
        searchBar.resignFirstResponder()
        let controller = ParticipantDetailViewController(status: status)
        controller.onPin = { [weak self] key in self?.onPin?(key) }
        controller.onVolumeChange = { [weak self] in self?.updateVisibleCells() }
        controller.onClose = { [weak self] in self?.close() }
        detail = controller
        updateDetail()
        navigationController?.pushViewController(controller, animated: true)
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
    var onOpenDetails: (() -> Void)?
    var onVolumeChange: ((Double) -> Void)?
    var onVolumeInteractionEnded: (() -> Void)?
    var isTrackingVolume: Bool { volumeSlider?.isTracking == true }
    private let avatar = UILabel()
    private let name = UILabel()
    private let annotation = UILabel()
    private let speaking = UIImageView(image: UIImage(systemName: "waveform"))
    private let sharing = UIImageView(image: UIImage(systemName: "rectangle.on.rectangle"))
    private let microphone = UIImageView()
    private let identityRow = ParticipantIdentityRow()
    private let contentStack = UIStackView()
    private var volumeRow: UIStackView?
    private var volumeSlider: ParticipantVolumeSlider?
    private let volumeLabel = UILabel()
    private var volumeReadoutWidth: NSLayoutConstraint?
    private var renderedStatus: ParticipantStatus?
    private var renderedPinned = false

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
        [avatar, identity, indicators].forEach(identityRow.addArrangedSubview)
        identityRow.spacing = 10
        identityRow.alignment = .center
        identityRow.onActivate = { [weak self] in self?.onOpenDetails?() }
        contentStack.axis = .vertical
        contentStack.spacing = 2
        contentStack.addArrangedSubview(identityRow)
        contentStack.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(contentStack)
        NSLayoutConstraint.activate([
            avatar.widthAnchor.constraint(equalToConstant: 36), avatar.heightAnchor.constraint(equalToConstant: 36),
            contentStack.leadingAnchor.constraint(equalTo: contentView.layoutMarginsGuide.leadingAnchor),
            contentStack.trailingAnchor.constraint(equalTo: contentView.layoutMarginsGuide.trailingAnchor),
            contentStack.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 11),
            contentStack.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -11),
            contentView.heightAnchor.constraint(greaterThanOrEqualToConstant: 60)
        ])
        isAccessibilityElement = true
        accessibilityTraits = [.button]
    }
    required init?(coder: NSCoder) { nil }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        if previousTraitCollection?.preferredContentSizeCategory != traitCollection.preferredContentSizeCategory {
            updateVolumeReadoutWidth()
        }
    }

    func configure(_ status: ParticipantStatus, volume: Double?, pinned: Bool, showsVolumes: Bool) -> Bool {
        renderedStatus = status
        renderedPinned = pinned
        let inlineVolume = showsVolumes && !status.isLocal && volume != nil
        let notes = [status.screenShareOn ? L("Sharing screen") : nil,
                     inlineVolume ? nil : status.volumeAnnotation(volume), pinned ? L("Pinned") : nil].compactMap { $0 }
        let summary = notes.joined(separator: " · ")
        let changedHeight = name.text != status.displayName || annotation.text != summary ||
            (volumeRow?.isHidden == false) != inlineVolume
        name.text = status.displayName
        avatar.text = status.initials
        // Speaking changes must not take width from the name or move a live slider.
        speaking.alpha = status.speaking ? 1 : 0
        sharing.isHidden = !status.screenShareOn
        microphone.image = UIImage(systemName: status.microphoneOn ? "mic" : "mic.slash")
        annotation.text = summary
        annotation.isHidden = notes.isEmpty
        accessibilityIdentifier = "participant.row." + status.id
        accessibilityLabel = status.displayName
        updateAccessibilityValue(status, volume: volume, pinned: pinned)
        accessibilityHint = L("Participant details")
        if inlineVolume { configureVolume(value: volume ?? 1, status: status) }
        volumeRow?.isHidden = !inlineVolume
        volumeSlider?.isEnabled = inlineVolume
        isAccessibilityElement = !inlineVolume
        identityRow.isAccessibilityElement = inlineVolume
        identityRow.accessibilityLabel = accessibilityLabel
        identityRow.accessibilityValue = accessibilityValue
        identityRow.accessibilityHint = accessibilityHint
        identityRow.accessibilityTraits = [.button]
        identityRow.accessibilityIdentifier = "participant.identity." + status.id
        accessibilityElements = inlineVolume ? [identityRow, volumeSlider! as UIView] : nil
        return changedHeight
    }

    func updateInlineVolume(_ value: Double) {
        guard let renderedStatus else { return }
        configureVolume(value: value, status: renderedStatus)
        updateAccessibilityValue(renderedStatus, volume: value, pinned: renderedPinned)
    }

    private func updateAccessibilityValue(_ status: ParticipantStatus, volume: Double?, pinned: Bool) {
        accessibilityValue = [status.mediaDescription, status.speaking ? L("Speaking") : nil,
            status.volumeAnnotation(volume), pinned ? L("Pinned") : nil].compactMap { $0 }.joined(separator: ", ")
        identityRow.accessibilityValue = accessibilityValue
    }

    private func configureVolume(value: Double, status: ParticipantStatus) {
        if volumeSlider == nil {
            let slider = ParticipantVolumeSlider()
            slider.minimumValue = 0
            slider.maximumValue = 2
            slider.minimumTrackTintColor = .lightGray
            slider.maximumTrackTintColor = .darkGray
            slider.thumbTintColor = .white
            let sliderHeight = slider.heightAnchor.constraint(greaterThanOrEqualToConstant: 44)
            sliderHeight.priority = .init(999)
            sliderHeight.isActive = true
            slider.addAction(UIAction { [weak self, weak slider] _ in
                guard let slider, slider.isEnabled else { return }
                self?.onVolumeChange?(Double(slider.value))
            }, for: .valueChanged)
            slider.addAction(UIAction { [weak self] _ in self?.onVolumeInteractionEnded?() },
                for: [.touchUpInside, .touchUpOutside, .touchCancel])
            volumeLabel.font = .preferredFont(forTextStyle: .caption1)
            volumeLabel.adjustsFontForContentSizeCategory = true
            volumeLabel.textColor = .secondaryLabel
            volumeLabel.isAccessibilityElement = false
            volumeLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
            volumeReadoutWidth = volumeLabel.widthAnchor.constraint(equalToConstant: 0)
            volumeReadoutWidth?.isActive = true
            updateVolumeReadoutWidth()
            let row = UIStackView(arrangedSubviews: [slider, volumeLabel])
            row.spacing = 10
            row.alignment = .center
            let height = row.heightAnchor.constraint(greaterThanOrEqualToConstant: 44)
            height.priority = .init(999)
            height.isActive = true
            contentStack.addArrangedSubview(row)
            volumeRow = row
            volumeSlider = slider
        }
        guard let volumeSlider else { return }
        if !volumeSlider.isTracking { volumeSlider.value = Float(value) }
        let text = value.formatted(.percent.precision(.fractionLength(0)))
        volumeLabel.text = text
        volumeSlider.accessibilityIdentifier = "participant.inline-volume." + status.id
        volumeSlider.accessibilityLabel = L("Volume for %@", status.name)
        volumeSlider.accessibilityValue = text
        volumeSlider.accessibilityHint = L("Only changes what you hear")
    }

    private func updateVolumeReadoutWidth() {
        volumeLabel.font = UIFontMetrics(forTextStyle: .caption1).scaledFont(
            for: .monospacedDigitSystemFont(ofSize: 12, weight: .regular), compatibleWith: traitCollection)
        // Reserve the widest readout so changing 100% to 95% never moves the
        // track under the user's finger. The measurement follows Dynamic Type.
        let width = (0...40).map {
            (Double($0) / 20).formatted(.percent.precision(.fractionLength(0))).size(withAttributes: [.font: volumeLabel.font!]).width
        }.max() ?? CGFloat.zero
        volumeReadoutWidth?.constant = ceil(width)
    }
}

private final class ParticipantIdentityRow: UIStackView {
    var onActivate: (() -> Void)?
    override func accessibilityActivate() -> Bool {
        guard let onActivate else { return false }
        onActivate()
        return true
    }
}
