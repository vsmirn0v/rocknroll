import UIKit

/// A local listening preference never changes the participant's microphone.
final class ParticipantDetailViewController: UIViewController {
    let participantID: String
    var onPin: ((String?) -> Void)?
    var onVolumeChange: (() -> Void)?
    var onClose: (() -> Void)?
    private(set) var status: ParticipantStatus?
    private var lastKnownStatus: ParticipantStatus
    private var pinnedKey: String?
    private var volumeControls: ParticipantVolumeControls?
    private var canPin = false
    private let nameLabel = UILabel()
    private let mediaLabel = UILabel()
    private let avatar = UILabel()
    private let departedLabel = UILabel()
    private let ownAudioLabel = UILabel()
    private let audioContainer = UIView()
    private let audioCard = UIStackView()
    private let volumeLabel = UILabel()
    private let volumeIcon = UIImageView()
    let volumeSlider = ParticipantVolumeSlider()
    let muteButton = UIButton(type: .system)
    let resetButton = UIButton(type: .system)
    let pinVideoButton = UIButton(type: .system)
    let pinScreenButton = UIButton(type: .system)
    private let pinActions = UIStackView()

    init(status: ParticipantStatus) {
        participantID = status.id
        self.status = status
        lastKnownStatus = status
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { nil }

    func update(_ status: ParticipantStatus?, pinnedKey: String?,
                volumeControls: ParticipantVolumeControls?, canPin: Bool) {
        self.status = status
        if let status { lastKnownStatus = status }
        self.pinnedKey = pinnedKey
        self.volumeControls = volumeControls
        self.canPin = canPin
        if isViewLoaded { render() }
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        overrideUserInterfaceStyle = .dark
        title = L("Participant details")
        view.backgroundColor = .systemBackground
        view.tintColor = .label
        navigationItem.rightBarButtonItem = UIBarButtonItem(
            barButtonSystemItem: .close, target: self, action: #selector(close))
        navigationItem.rightBarButtonItem?.tintColor = .secondaryLabel
        navigationItem.rightBarButtonItem?.accessibilityLabel = L("Done")
        navigationItem.rightBarButtonItem?.accessibilityIdentifier = "participant.close"
        let scroll = UIScrollView()
        let content = UIStackView()
        content.axis = .vertical
        content.spacing = 20
        for (label, style) in [(nameLabel, UIFont.TextStyle.title3), (mediaLabel, .caption1),
                               (departedLabel, .body), (ownAudioLabel, .footnote)] {
            label.font = .preferredFont(forTextStyle: style)
            label.adjustsFontForContentSizeCategory = true
            label.numberOfLines = 0
        }
        mediaLabel.textColor = .secondaryLabel
        departedLabel.textColor = .secondaryLabel
        departedLabel.text = L("Participant left the meeting")
        departedLabel.accessibilityIdentifier = "participant.departed"
        ownAudioLabel.textColor = .secondaryLabel
        ownAudioLabel.text = L("Your microphone is controlled from the call toolbar.")
        avatar.backgroundColor = .tertiarySystemFill
        avatar.textColor = .secondaryLabel
        avatar.textAlignment = .center
        avatar.font = UIFontMetrics(forTextStyle: .body).scaledFont(
            for: .systemFont(ofSize: 17, weight: .medium), maximumPointSize: 24)
        avatar.adjustsFontForContentSizeCategory = true
        avatar.layer.cornerRadius = 24
        avatar.clipsToBounds = true
        avatar.isAccessibilityElement = false
        let identityText = UIStackView(arrangedSubviews: [nameLabel, mediaLabel])
        identityText.axis = .vertical
        identityText.spacing = 6
        let identity = UIStackView(arrangedSubviews: [avatar, identityText])
        identity.spacing = 12
        identity.alignment = .center
        avatar.widthAnchor.constraint(equalToConstant: 48).isActive = true
        avatar.heightAnchor.constraint(equalToConstant: 48).isActive = true
        content.addArrangedSubview(identity)
        content.addArrangedSubview(departedLabel)
        content.addArrangedSubview(ownAudioLabel)
        configureAudio()
        audioCard.translatesAutoresizingMaskIntoConstraints = false
        audioContainer.addSubview(audioCard)
        let audioBottom = audioCard.bottomAnchor.constraint(equalTo: audioContainer.bottomAnchor)
        audioBottom.priority = .init(999)
        NSLayoutConstraint.activate([
            audioCard.leadingAnchor.constraint(equalTo: audioContainer.leadingAnchor),
            audioCard.trailingAnchor.constraint(equalTo: audioContainer.trailingAnchor),
            audioCard.topAnchor.constraint(equalTo: audioContainer.topAnchor), audioBottom
        ])
        content.addArrangedSubview(audioContainer)
        pinActions.axis = .vertical
        pinActions.spacing = 4
        for (button, kind) in [(pinVideoButton, "video"), (pinScreenButton, "screen")] {
            button.accessibilityIdentifier = "participant.pin." + kind + "." + participantID
            button.contentHorizontalAlignment = .leading
            button.titleLabel?.numberOfLines = 0
            let height = button.heightAnchor.constraint(greaterThanOrEqualToConstant: 44)
            height.priority = .init(999)
            height.isActive = true
            pinActions.addArrangedSubview(button)
        }
        pinVideoButton.addAction(UIAction { [weak self] _ in self?.pin(screen: false) }, for: .touchUpInside)
        pinScreenButton.addAction(UIAction { [weak self] _ in self?.pin(screen: true) }, for: .touchUpInside)
        content.addArrangedSubview(pinActions)
        scroll.translatesAutoresizingMaskIntoConstraints = false
        content.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(scroll)
        scroll.addSubview(content)
        NSLayoutConstraint.activate([
            scroll.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            scroll.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            scroll.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            content.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor, constant: 20),
            content.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor, constant: -20),
            content.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor, constant: 16),
            content.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor, constant: -20),
            content.widthAnchor.constraint(equalTo: scroll.frameLayoutGuide.widthAnchor, constant: -40)
        ])
        render()
    }

    private func configureAudio() {
        audioCard.axis = .vertical
        audioCard.spacing = 6
        audioCard.backgroundColor = .secondarySystemBackground
        audioCard.layer.cornerRadius = 16
        audioCard.layoutMargins = UIEdgeInsets(top: 14, left: 14, bottom: 10, right: 14)
        audioCard.isLayoutMarginsRelativeArrangement = true
        let heading = UILabel()
        heading.text = L("Volume for you")
        heading.font = .preferredFont(forTextStyle: .body)
        heading.adjustsFontForContentSizeCategory = true
        heading.numberOfLines = 0
        volumeLabel.font = .preferredFont(forTextStyle: .callout)
        volumeLabel.adjustsFontForContentSizeCategory = true
        volumeLabel.textColor = .secondaryLabel
        volumeLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        volumeLabel.isAccessibilityElement = false
        let titleRow = UIStackView(arrangedSubviews: [heading, volumeLabel])
        titleRow.spacing = 8
        titleRow.alignment = .firstBaseline
        audioCard.addArrangedSubview(titleRow)
        let helper = UILabel()
        helper.text = L("Only changes what you hear")
        helper.textColor = .secondaryLabel
        helper.font = .preferredFont(forTextStyle: .caption1)
        helper.adjustsFontForContentSizeCategory = true
        helper.numberOfLines = 0
        audioCard.addArrangedSubview(helper)
        volumeSlider.minimumValue = 0
        volumeSlider.maximumValue = 2
        volumeSlider.minimumTrackTintColor = .lightGray
        volumeSlider.maximumTrackTintColor = .darkGray
        volumeSlider.thumbTintColor = .white
        volumeSlider.accessibilityIdentifier = "participant.volume." + participantID
        volumeSlider.accessibilityHint = L("Only changes what you hear")
        volumeSlider.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            self.setVolume((Double(self.volumeSlider.value) * 20).rounded() / 20)
        }, for: .valueChanged)
        volumeIcon.contentMode = .scaleAspectFit
        volumeIcon.tintColor = .secondaryLabel
        volumeIcon.widthAnchor.constraint(equalToConstant: 20).isActive = true
        volumeSlider.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
        let sliderRow = UIStackView(arrangedSubviews: [volumeIcon, volumeSlider])
        sliderRow.spacing = 10
        audioCard.addArrangedSubview(sliderRow)
        let ticks = UIStackView()
        ticks.distribution = .equalSpacing
        ticks.isLayoutMarginsRelativeArrangement = true
        ticks.layoutMargins.left = 30
        for value in [0.0, 1, 2] {
            let label = UILabel()
            label.text = value.formatted(.percent.precision(.fractionLength(0)))
            label.font = .preferredFont(forTextStyle: .caption2)
            label.adjustsFontForContentSizeCategory = true
            label.textColor = .secondaryLabel
            label.isAccessibilityElement = false
            ticks.addArrangedSubview(label)
        }
        audioCard.addArrangedSubview(ticks)
        muteButton.accessibilityIdentifier = "participant.mute." + participantID
        resetButton.accessibilityIdentifier = "participant.reset." + participantID
        for button in [muteButton, resetButton] {
            button.titleLabel?.numberOfLines = 0
            button.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
            button.contentHorizontalAlignment = .leading
        }
        resetButton.setTitle(L("Reset to 100%"), for: .normal)
        muteButton.addAction(UIAction { [weak self] _ in
            guard let self, let volumeControls else { return }
            self.setVolume(volumeControls.level(self.participantID) == 0 ? 1 : 0)
        }, for: .touchUpInside)
        resetButton.addAction(UIAction { [weak self] _ in self?.setVolume(1) }, for: .touchUpInside)
        let actions = UIStackView(arrangedSubviews: [muteButton, resetButton])
        actions.axis = .vertical
        actions.spacing = 0
        audioCard.addArrangedSubview(actions)
    }

    private func render() {
        nameLabel.text = lastKnownStatus.displayName
        avatar.text = lastKnownStatus.initials
        mediaLabel.text = lastKnownStatus.mediaDescription + (lastKnownStatus.speaking ? " · " + L("Speaking") : "")
        departedLabel.isHidden = status != nil
        ownAudioLabel.isHidden = !lastKnownStatus.isLocal
        audioContainer.isHidden = lastKnownStatus.isLocal || volumeControls == nil
        volumeSlider.accessibilityLabel = L("Volume for %@", lastKnownStatus.name)
        renderVolume()
        for (button, key, label) in [(pinVideoButton, status?.videoKey, L("Video")),
                                     (pinScreenButton, status?.shareKey, L("Screen"))] {
            button.isHidden = !canPin || key == nil
            button.isEnabled = status != nil && canPin && key != nil
            let pinned = key != nil && key == pinnedKey
            var configuration = UIButton.Configuration.plain()
            configuration.title = pinned ? L("Unpin %@", label.lowercased()) : L("Pin %@", label.lowercased())
            configuration.image = UIImage(systemName: pinned ? "pin.slash" : "pin")
            configuration.imagePadding = 10
            configuration.baseForegroundColor = .label
            button.configuration = configuration
        }
        pinActions.isHidden = pinVideoButton.isHidden && pinScreenButton.isHidden
    }

    private func renderVolume() {
        let value = volumeControls?.level(participantID) ?? 1
        let available = status != nil && !lastKnownStatus.isLocal && volumeControls != nil
        if !volumeSlider.isTracking { volumeSlider.value = Float(value) }
        let text = value.formatted(.percent.precision(.fractionLength(0)))
        volumeLabel.text = text
        volumeSlider.accessibilityValue = text
        volumeSlider.isEnabled = available
        resetButton.isEnabled = available && value != 1
        muteButton.isEnabled = available
        let label = value == 0 ? L("Unmute for me") : L("Mute for me")
        var configuration = UIButton.Configuration.plain()
        configuration.title = label
        configuration.image = UIImage(systemName: value == 0 ? "speaker.wave.2" : "speaker.slash")
        configuration.imagePadding = 10
        configuration.baseForegroundColor = .label
        muteButton.configuration = configuration
        volumeIcon.image = UIImage(systemName: value == 0 ? "speaker.slash" : "speaker.wave.2")
    }

    private func setVolume(_ value: Double) {
        guard let status, !status.isLocal, let volumeControls else { return }
        volumeControls.setLevel(min(2, max(0, value)), participantID)
        renderVolume()
        onVolumeChange?()
    }

    private func pin(screen: Bool) {
        guard canPin, let status, let key = screen ? status.shareKey : status.videoKey else { return }
        onPin?(pinnedKey == key ? nil : key)
    }

    @objc private func close() { onClose?() }
}

final class ParticipantVolumeSlider: UISlider {
    override func accessibilityIncrement() { adjust(by: 0.05) }
    override func accessibilityDecrement() { adjust(by: -0.05) }
    private func adjust(by delta: Float) {
        guard isEnabled else { return }
        value = min(maximumValue, max(minimumValue, value + delta))
        sendActions(for: .valueChanged)
    }
}
