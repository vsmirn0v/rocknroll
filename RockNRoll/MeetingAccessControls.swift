import ConferenceCore
import SwiftUI
import UIKit

/// Layout preference and incoming subscriptions are independent. Opening tools
/// captures this value and never asks a renderer or transport to change state.
struct MeetingViewState: Equatable {
    let layout: MeetingLayoutMode
    let display: ConferenceDisplayMode
    var manualFocus = false
    var effectiveLayout: MeetingLayoutMode? = nil
    var galleryAvailable = true
    var selectedLayout: MeetingLayoutMode { display == .audioOnly ? layout : effectiveLayout ?? layout }

    var title: String {
        switch display {
        case .all: return selectedLayout.title
        case .screenShares: return L("Shares only")
        case .audioOnly: return L("Audio only")
        }
    }
    var symbol: String { display == .all ? selectedLayout.symbol : display.symbol }
    var permitsLayout: Bool { true }
}

/// One owned transient panel per call. Deferred actions cannot reach a retired
/// call even when an SDK retains its overlay during an engine transition.
@MainActor
final class MeetingPanelOwner {
    private(set) var generation = UUID()
    private(set) var retired = false
    weak var controller: UIViewController?
    func invalidate() {
        generation = UUID()
        let presented = controller
        // UIKit can ignore a dismissal during an unfinished presentation.
        // Retirement is immediate; only removal of the old surface waits.
        if let presented, presented.isBeingPresented, let transition = presented.transitionCoordinator {
            transition.animate(alongsideTransition: nil) { [weak presented] _ in
                presented?.dismiss(animated: false)
            }
        } else if presented?.isBeingDismissed != true {
            presented?.dismiss(animated: false)
        }
    }
    func retire() { retired = true; invalidate() }
    func validity(from anchor: UIView) -> () -> Bool {
        let generation = generation
        return { [weak self, weak anchor] in
            self?.retired == false && self?.generation == generation && anchor?.window != nil
        }
    }
}

/// Single retained glass surface; contextual stream tools detach into a compact icon-only pill.
final class MeetingAccessControls: UIView {
    let viewButton: UIButton = MeetingMenuButton(type: .system)
    let moreButton: UIButton = MeetingMenuButton(type: .system)
    let scaleButton = UIButton(type: .system)
    let pinButton = UIButton(type: .system)
    private let controls = UIView()
    var sharesToolbarSurface = false {
        didSet {
            guard sharesToolbarSurface != oldValue else { return }
            setNeedsLayout()
        }
    }
    var hostsViewAndMoreInHeader = false {
        didSet {
            guard hostsViewAndMoreInHeader != oldValue else { return }
            if !hostsViewAndMoreInHeader { reclaimViewAndMoreButtons() }
            setNeedsLayout()
        }
    }
    var textButton: UIButton? {
        didSet {
            guard oldValue !== textButton else { return }
            oldValue?.removeFromSuperview()
            if let textButton {
                textButton.configuration?.title = nil
                textButton.configuration?.contentInsets = NSDirectionalEdgeInsets(top: 4, leading: 6, bottom: 4, trailing: 6)
                controls.addSubview(textButton)
            }
            setNeedsLayout()
        }
    }
    var snapButton: UIButton? {
        didSet {
            guard oldValue !== snapButton else { return }
            oldValue?.removeFromSuperview()
            if let snapButton {
                snapButton.configuration?.title = nil
                snapButton.configuration?.contentInsets = NSDirectionalEdgeInsets(top: 4, leading: 6, bottom: 4, trailing: 6)
                controls.addSubview(snapButton)
            }
            setNeedsLayout()
        }
    }
    var capturedTextMode = false
    private var snapWidth: CGFloat { snapButton?.isHidden == false ? 44 : 0 }
    private var textWidth: CGFloat { textButton?.isHidden == false ? 44 : 0 }
    private var scaleWidth: CGFloat { scaleButton.isHidden ? 0 : 44 }
    private var pinWidth: CGFloat { pinButton.isHidden ? 0 : 44 }
    private let reminderIndicator = UIView()
    let reminderHost = MeetingReminderHost()
    private var reminderBadgeCount = 0
    var reminderActions: [UIMenuElement] = []
    func menuWithReminders(_ menu: UIMenu?) -> UIMenu? {
        guard !reminderActions.isEmpty else { return menu }
        return UIMenu(children: [UIMenu(title: L("Next meeting"), options: .displayInline, children: reminderActions)] + (menu?.children ?? []))
    }
    func setReminderBadge(_ count: Int) {
        guard count != reminderBadgeCount else { return }
        reminderBadgeCount = count
        reminderIndicator.isHidden = count == 0
        moreButton.accessibilityValue = count > 0 ? L("%d meeting reminders", count) : nil
    }
    private let surface = MeetingChromeContainer(radius: 22)
    private let divider = UIView()
    private var renderedState: MeetingViewState?

    func reclaimViewAndMoreButtons() {
        for button in [viewButton, moreButton] {
            if button.superview !== controls {
                controls.addSubview(button)
            }
            button.isHidden = false
            (button as? MeetingMenuButton)?.boundedSymbolSide = nil
        }
    }

    func fittingSize(availableWidth: CGFloat) -> CGSize {
        if capturedTextMode { return CGSize(width: 264, height: 48) }
        if hostsViewAndMoreInHeader {
            let count = [snapButton, textButton, scaleButton, pinButton].compactMap { $0 }.filter { !$0.isHidden }.count
            guard count > 0 else { return .zero }
            return CGSize(width: min(availableWidth, CGFloat(count) * 44 + 8), height: 44)
        }
        let extras = snapWidth + textWidth + scaleWidth + pinWidth
        let width = min(88 + extras, max(88, availableWidth))
        let slots = max(2, floor(width / 44))
        let rows: CGFloat = 88 + extras > width ? 1 + ceil((extras / 44) / slots) : 1
        return CGSize(width: width, height: rows > 1 ? 44 * rows : 48)
    }
    override init(frame: CGRect) {
        super.init(frame: frame)
        accessibilityIdentifier = "Meeting access controls"
        addSubview(surface)
        surface.contentView.addSubview(controls)
        divider.backgroundColor = .separator
        controls.addSubview(divider)
        divider.isUserInteractionEnabled = false
        for button in [viewButton, moreButton, scaleButton, pinButton] {
            button.configuration = .plain()
            button.configuration?.baseForegroundColor = .label
            button.configuration?.imagePadding = 0
            button.configuration?.contentInsets = NSDirectionalEdgeInsets(top: 4, leading: 6, bottom: 4, trailing: 6)
            button.configuration?.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(pointSize: 17, weight: .medium)
            button.imageView?.adjustsImageSizeForAccessibilityContentSizeCategory = false
            button.showsLargeContentViewer = true
            controls.addSubview(button)
        }
        scaleButton.isHidden = true
        pinButton.isHidden = true
        pinButton.accessibilityIdentifier = "call.share.pin"
        viewButton.accessibilityIdentifier = "call.view"
        moreButton.accessibilityIdentifier = "call.more"
        moreButton.configuration?.image = UIImage(systemName: "ellipsis")
        moreButton.accessibilityLabel = L("More")
        moreButton.largeContentTitle = L("More")
        moreButton.largeContentImage = UIImage(systemName: "ellipsis")
        reminderIndicator.backgroundColor = .systemOrange
        reminderIndicator.layer.cornerRadius = 3
        reminderIndicator.isHidden = true
        reminderIndicator.isUserInteractionEnabled = false
        reminderIndicator.isAccessibilityElement = false
        reminderIndicator.accessibilityIdentifier = "Meeting reminder indicator"
        moreButton.addSubview(reminderIndicator)
    }
    required init?(coder: NSCoder) { nil }
    func setSharePin(from source: UIButton?) {
        if pinButton.isHidden != (source == nil) {
            pinButton.isHidden = source == nil
            setNeedsLayout()
        }
        guard let source else { return }
        if pinButton.accessibilityLabel != source.accessibilityLabel || pinButton.configuration?.image != source.configuration?.image {
            pinButton.configuration?.image = source.configuration?.image
            pinButton.accessibilityLabel = source.accessibilityLabel
            pinButton.largeContentTitle = source.accessibilityLabel
            pinButton.accessibilityHint = source.accessibilityHint
            setNeedsLayout()
        }
        pinButton.isEnabled = source.isEnabled
    }
    private var scaleZoomed = false
    func configureScale(zoomed: Bool, available: Bool) {
        SharedScreenScale.configure(scaleButton, zoomed: zoomed, available: available)
        scaleButton.configuration?.baseForegroundColor = zoomed ? .systemOrange : .label
        if zoomed != scaleZoomed { scaleZoomed = zoomed; setNeedsLayout() }
    }
    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        setNeedsLayout(); superview?.setNeedsLayout()
    }
    func update(_ state: MeetingViewState) {
        guard renderedState != state else { return }
        renderedState = state
        viewButton.configuration?.image = UIImage(systemName: state.symbol)
        viewButton.accessibilityLabel = L("View: %@", state.title)
        viewButton.accessibilityValue = L("Layout: %@", state.display == .all ? state.selectedLayout.title : state.layout.title)
        viewButton.accessibilityHint = L("Choose layout and incoming video")
        viewButton.largeContentTitle = viewButton.accessibilityLabel
        viewButton.largeContentImage = UIImage(systemName: state.symbol)
        setNeedsLayout()
    }
    override func layoutSubviews() {
        super.layoutSubviews()
        surface.frame = bounds
        surface.layoutIfNeeded()
        controls.frame = bounds
        if snapButton?.configuration?.title != nil { snapButton?.configuration?.title = nil }
        if textButton?.configuration?.title != nil { textButton?.configuration?.title = nil }
        if scaleButton.configuration?.title != nil { scaleButton.configuration?.title = nil }
        if pinButton.configuration?.title != nil { pinButton.configuration?.title = nil }
        if viewButton.configuration?.title != nil { viewButton.configuration?.title = nil }

        let rtl = effectiveUserInterfaceLayoutDirection == .rightToLeft
        if hostsViewAndMoreInHeader {
            divider.isHidden = true
            let shareButtons = [snapButton, textButton, scaleButton, pinButton].compactMap { $0 }.filter { !$0.isHidden }
            let ordered = rtl ? Array(shareButtons.reversed()) : shareButtons
            let inset = floor(max(0, (bounds.width - CGFloat(ordered.count) * 44) / 2))
            for (index, button) in ordered.enumerated() {
                button.frame = CGRect(x: inset + CGFloat(index) * 44, y: 0, width: 44, height: bounds.height)
            }
            controls.accessibilityElements = ordered
            return
        }

        reclaimViewAndMoreButtons()
        divider.isHidden = false
        controls.accessibilityElements = nil
        let leading = snapWidth + textWidth + scaleWidth + pinWidth
        if leading + 88 > bounds.width {
            // A narrow fold pane retains all actions without shrinking their touch targets.
            let extras = [snapButton, textButton, scaleButton, pinButton].compactMap { $0 }.filter { !$0.isHidden }
            let slots = max(2, Int(bounds.width / 44))
            for (index, button) in extras.enumerated() {
                let column = index % slots
                let x = rtl ? bounds.width - CGFloat(column + 1) * 44 : CGFloat(column) * 44
                button.frame = CGRect(x: x, y: CGFloat(index / slots) * 44, width: 44, height: 44)
            }
            let y = max(0, bounds.height - 44)
            viewButton.frame = CGRect(x: rtl ? 44 : bounds.width - 88, y: y, width: 44, height: 44)
            moreButton.frame = CGRect(x: rtl ? 0 : bounds.width - 44, y: y, width: 44, height: 44)
            divider.frame = CGRect(x: rtl ? 44 : bounds.width - 44, y: y + 10, width: 1, height: 24)
            reminderIndicator.frame = CGRect(x: rtl ? 7 : 31, y: 10, width: 6, height: 6)
            controls.accessibilityElements = extras + [viewButton, moreButton]
            return
        }
        let viewW = max(44, bounds.width - 44 - leading)
        if rtl {
            moreButton.frame = CGRect(x: 0, y: 0, width: 44, height: bounds.height)
            viewButton.frame = CGRect(x: 44, y: 0, width: viewW, height: bounds.height)
            pinButton.frame = CGRect(x: viewButton.frame.maxX, y: 0, width: pinWidth, height: bounds.height)
            scaleButton.frame = CGRect(x: pinButton.frame.maxX, y: 0, width: scaleWidth, height: bounds.height)
            textButton?.frame = CGRect(x: scaleButton.frame.maxX, y: 0, width: textWidth, height: bounds.height)
            snapButton?.frame = CGRect(x: scaleButton.frame.maxX + textWidth, y: 0, width: snapWidth, height: bounds.height)
            divider.frame = CGRect(x: 44, y: 10, width: 1, height: max(0, bounds.height - 20))
            reminderIndicator.frame = CGRect(x: 7, y: 10, width: 6, height: 6)
        } else {
            snapButton?.frame = CGRect(x: 0, y: 0, width: snapWidth, height: bounds.height)
            textButton?.frame = CGRect(x: snapWidth, y: 0, width: textWidth, height: bounds.height)
            scaleButton.frame = CGRect(x: snapWidth + textWidth, y: 0, width: scaleWidth, height: bounds.height)
            pinButton.frame = CGRect(x: snapWidth + textWidth + scaleWidth, y: 0, width: pinWidth, height: bounds.height)
            viewButton.frame = CGRect(x: leading, y: 0, width: viewW, height: bounds.height)
            moreButton.frame = CGRect(x: viewButton.frame.maxX, y: 0, width: 44, height: bounds.height)
            divider.frame = CGRect(x: viewButton.frame.maxX, y: 10, width: 1, height: max(0, bounds.height - 20))
            reminderIndicator.frame = CGRect(x: 31, y: 10, width: 6, height: 6)
        }
    }
}

/// Camera-safe content reserves one context row; shared media still uses its
/// full display canvas. Hidden chrome uses the same safe content geometry.
struct MeetingAccessGeometry {
    let toolbar: CGRect
    let access: CGRect
    let pagination: CGRect
    let stage: CGRect
    let inline: Bool
    let combinedShareDock: Bool
    let detachedSharePill: Bool
    static func availableAccessWidth(base: CallPresentationGeometry, gallery: Bool) -> CGFloat {
        if let fold = base.fold { return fold.second.width }
        let width = gallery || base.rail ? base.stage.width : base.toolbar.width
        return max(88, width - (gallery ? 160 : 0))
    }
    init(base: CallPresentationGeometry, bounds: CGRect, insets: UIEdgeInsets, accessSize: CGSize, largeText: Bool,
         gallery: Bool = false, hasGalleryPagination: Bool = true, focusedShare: Bool = false, isRightToLeft: Bool = false) {
        let safe = CallPresentationGeometry.safeContentRect(bounds: bounds, insets: insets)
        combinedShareDock = false
        detachedSharePill = focusedShare && !gallery && base.fold == nil && bounds.height > bounds.width &&
            safe.width >= 228 && safe.width < CallPresentationGeometry.singleRowWidth
        inline = !detachedSharePill && accessSize != .zero && base.fold == nil && !gallery && !base.rail && !largeText && accessSize.height <= 48 && safe.width >= 360 + accessSize.width + 8
        if accessSize == .zero && (!gallery || !hasGalleryPagination) && base.fold == nil {
            toolbar = base.toolbar
            access = .zero
            pagination = .zero
            stage = base.stage
        } else if detachedSharePill {
            toolbar = base.toolbar
            let width = min(accessSize.width, safe.width)
            access = CGRect(x: isRightToLeft ? base.stage.minX : base.stage.maxX - width, y: base.toolbar.minY - accessSize.height - 8,
                width: width, height: accessSize.height)
            pagination = .zero
            stage = CGRect(x: base.stage.minX, y: base.stage.minY, width: base.stage.width,
                height: max(0, access.minY - base.stage.minY - 8))
        } else if let fold = base.fold {
            toolbar = base.toolbar
            let width = min(accessSize.width, fold.second.width)
            access = CGRect(x: fold.second.maxX - width, y: toolbar.minY - accessSize.height - 8,
                width: width, height: accessSize.height)
            pagination = CGRect(x: base.stage.minX, y: base.stage.maxY - accessSize.height,
                width: base.stage.width, height: accessSize.height)
            stage = gallery ? CGRect(x: base.stage.minX, y: base.stage.minY, width: base.stage.width,
                height: max(0, pagination.minY - base.stage.minY - 8)) : base.stage
        } else if gallery {
            toolbar = base.toolbar
            if accessSize == .zero {
                let rowHeight: CGFloat = 44
                let y = base.rail ? safe.maxY - rowHeight : toolbar.minY - rowHeight - 8
                access = .zero
                pagination = CGRect(x: base.stage.minX, y: y, width: base.stage.width, height: rowHeight)
                stage = CGRect(x: base.stage.minX, y: base.stage.minY, width: base.stage.width,
                    height: max(0, y - base.stage.minY - 8))
            } else {
                let y = base.rail ? safe.maxY - accessSize.height : toolbar.minY - accessSize.height - 8
                if isRightToLeft && !base.rail {
                    access = CGRect(x: base.stage.minX, y: y, width: accessSize.width, height: accessSize.height)
                    pagination = CGRect(x: access.maxX + 8, y: y, width: max(0, base.stage.maxX - access.maxX - 8), height: accessSize.height)
                } else {
                    access = CGRect(x: base.stage.maxX - accessSize.width, y: y, width: accessSize.width, height: accessSize.height)
                    pagination = CGRect(x: base.stage.minX, y: y, width: max(0, access.minX - base.stage.minX - 8), height: accessSize.height)
                }
                stage = CGRect(x: base.stage.minX, y: base.stage.minY, width: base.stage.width,
                    height: max(0, y - base.stage.minY - 8))
            }
        } else if base.rail {
            pagination = .zero
            toolbar = base.toolbar
            access = CGRect(x: max(safe.minX, toolbar.minX - accessSize.width - 8), y: safe.maxY - accessSize.height,
                width: accessSize.width, height: accessSize.height)
            stage = CGRect(x: base.stage.minX, y: base.stage.minY, width: base.stage.width,
                height: max(0, access.minY - base.stage.minY - 8))
        } else if inline {
            pagination = .zero
            let width = min(440, safe.width - accessSize.width - 8)
            let x = safe.midX - (width + accessSize.width + 8) / 2
            toolbar = CGRect(x: x, y: base.toolbar.minY, width: width + accessSize.width + 8, height: base.toolbar.height)
            let accessX = isRightToLeft
                ? toolbar.minX + 54 + 8
                : toolbar.maxX - 54 - 8 - accessSize.width
            access = CGRect(x: accessX, y: toolbar.midY - accessSize.height / 2,
                width: accessSize.width, height: accessSize.height)
            stage = base.stage
        } else {
            pagination = .zero
            toolbar = base.toolbar
            let clampedWidth = min(accessSize.width, toolbar.width)
            let accessX = isRightToLeft ? toolbar.minX : toolbar.maxX - clampedWidth
            access = CGRect(x: accessX,
                y: toolbar.minY - accessSize.height - 8, width: clampedWidth, height: accessSize.height)
            stage = CGRect(x: base.stage.minX, y: base.stage.minY, width: base.stage.width,
                height: max(0, access.minY - base.stage.minY - 8))
        }
    }
}

struct MeetingViewContent: View {
    let state: MeetingViewState
    var companionActions: [UIMenuElement] = []
    var performAction: (UIAction) -> Void = { _ in }
    let close: () -> Void
    let chooseLayout: (MeetingLayoutMode) -> Void
    let chooseDisplay: (ConferenceDisplayMode) -> Void
    let followSpeaker: () -> Void
    var body: some View {
        NavigationStack {
            List {
                if !companionActions.isEmpty {
                    Section(L("Shared content")) { MeetingActionRows(elements: companionActions, perform: performAction) }
                }
                Section {
                    ForEach(MeetingLayoutMode.allCases, id: \.self) { mode in
                        choice(mode.title, symbol: mode.symbol, selected: state.selectedLayout == mode,
                            identifier: "meeting.view.layout.\(mode == .grid ? "gallery" : "focus")") { chooseLayout(mode) }
                            .disabled(!state.permitsLayout || (mode == .grid && !state.galleryAvailable))
                    }
                } header: { Text(L("Layout")) } footer: {
                    if !state.galleryAvailable { Text(L("Gallery is available when more participants or screens are present.")) }
                }
                Section {
                    ForEach(Array(ConferenceDisplayMode.allCases.enumerated()), id: \.offset) { _, mode in
                        choice(mode == .screenShares ? L("Screen sharing only") : mode.title, symbol: mode.symbol,
                            selected: state.display == mode, identifier: "meeting.view.receive.\(mode.identifier)") { chooseDisplay(mode) }
                    }
                } header: { Text(L("Receive video")) } footer: { Text(L("Changes your incoming video only.")) }
                if state.manualFocus && state.permitsLayout {
                    Button(action: followSpeaker) { Label(L("Follow speaker"), systemImage: "waveform").frame(minHeight: 44) }
                        .accessibilityIdentifier("meeting.view.follow")
                }
            }.listStyle(.insetGrouped).accessibilityIdentifier("meeting.view.list")
                .navigationTitle(L("View")).navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .confirmationAction) {
                    Button(L("Done"), action: close).accessibilityIdentifier("meeting.view.done")
                } }
        }.tint(Color(red: 1, green: 0.60, blue: 0.33))
    }
    private func choice(_ title: String, symbol: String, selected: Bool, identifier: String,
                        action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: symbol).frame(width: 24).accessibilityHidden(true)
                Text(title).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 4)
                if selected { Image(systemName: "checkmark").accessibilityHidden(true) }
            }.frame(minHeight: 44)
        }.accessibilityIdentifier(identifier).accessibilityAddTraits(selected ? .isSelected : [])
    }
}

extension ConferenceDisplayMode {
    var identifier: String {
        switch self { case .all: "all"; case .screenShares: "shares"; case .audioOnly: "audio" }
    }
}
