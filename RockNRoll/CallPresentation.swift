import ConferenceCore
import UIKit

/// Fit and Fill share the same renderer and preserve the source aspect ratio.
enum SharedScreenScale {
    static func fill(content: CGSize, viewport: CGSize) -> CGFloat? {
        guard content.width > 0, content.height > 0, viewport.width > 0, viewport.height > 0 else { return nil }
        let x = viewport.width / content.width, y = viewport.height / content.height
        let scale = max(x, y) / min(x, y)
        return scale.isFinite ? max(1, scale) : nil
    }
    static func configure(_ button: UIButton, zoomed: Bool, available: Bool) {
        let label = zoomed ? L("Fit whole share") : L("Fill screen")
        guard button.accessibilityIdentifier != "Shared screen scale" || button.accessibilityLabel != label || button.isEnabled != available else { return }
        button.configuration?.image = UIImage(systemName: zoomed ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
        button.accessibilityLabel = label
        button.accessibilityIdentifier = "Shared screen scale"
        button.isEnabled = available
        button.superview?.setNeedsLayout()
    }
}

/// Available rectangles on either side of the active system division.
struct CallFold: Equatable {
    let first: CGRect
    let second: CGRect
    let sideBySide: Bool

    /// The share can draw under system chrome up to the edge of its pane.
    func mediaCanvas(in bounds: CGRect) -> CGRect {
        var pane = bounds
        if sideBySide { pane.size.width = max(0, min(bounds.maxX, first.maxX) - bounds.minX) }
        else { pane.size.height = max(0, min(bounds.maxY, first.maxY) - bounds.minY) }
        return pane
    }

    init?(safe: CGRect, division: CGRect) {
        let gap = division.intersection(safe)
        guard !gap.isNull, !gap.isEmpty else { return nil }
        sideBySide = gap.height >= gap.width
        if sideBySide {
            first = CGRect(x: safe.minX, y: safe.minY, width: gap.minX - safe.minX, height: safe.height)
            second = CGRect(x: gap.maxX, y: safe.minY, width: safe.maxX - gap.maxX, height: safe.height)
        } else {
            first = CGRect(x: safe.minX, y: safe.minY, width: safe.width, height: gap.minY - safe.minY)
            second = CGRect(x: safe.minX, y: gap.maxY, width: safe.width, height: safe.maxY - gap.maxY)
        }
        guard first.width >= 220, second.width >= 220, first.height >= 160, second.height >= 160 else { return nil }
    }
}

enum IOSTranscriptionIndicatorState: Equatable {
    case off
    case paused
    case local(modelTitle: String?)
    case remote
    case failed(String?)
}

/// Geometry belongs to the visible call window, independently of media providers.
struct CallPresentationGeometry {
    static let singleRowWidth: CGFloat = 520

    static func safeContentRect(bounds: CGRect, insets: UIEdgeInsets) -> CGRect {
        let edges = UIEdgeInsets(top: insets.top + 4, left: insets.left + 8,
            bottom: insets.bottom + 4, right: insets.right + 8)
        return CGRect(
            x: bounds.minX + min(edges.left, bounds.width),
            y: bounds.minY + min(edges.top, bounds.height),
            width: max(0, bounds.width - edges.left - edges.right),
            height: max(0, bounds.height - edges.top - edges.bottom))
    }
    let header: CGRect
    let toolbar: CGRect
    let stage: CGRect
    let rail: Bool
    let compactHeader: Bool
    let fold: CallFold?

    init(bounds: CGRect, insets: UIEdgeInsets, headerHeight: CGFloat,
         toolbarHeight: CGFloat = 68, hidden: Bool, largeText: Bool = false, allowsRail: Bool = true,
         statusOnly: Bool = false, floating: Bool = false, adaptiveHeader: Bool = false,
         fold: CallFold? = nil) {
        self.fold = fold
        if floating && hidden {
            let visible = Self(bounds: bounds, insets: insets, headerHeight: headerHeight,
                toolbarHeight: toolbarHeight, hidden: false, largeText: largeText,
                allowsRail: allowsRail, statusOnly: false, floating: true, adaptiveHeader: adaptiveHeader, fold: fold)
            header = statusOnly ? CGRect(x: visible.header.minX, y: visible.header.minY,
                width: visible.header.width, height: 44) : .zero
            toolbar = .zero; stage = visible.stage
            rail = visible.rail; compactHeader = statusOnly || visible.compactHeader
            return
        }
        let safe = Self.safeContentRect(bounds: bounds, insets: insets)
        rail = fold == nil && allowsRail && safe.width > safe.height && safe.height < 480 && safe.height >= 284
        compactHeader = floating || (rail && !largeText) || statusOnly
        if statusOnly && hidden {
            header = CGRect(x: safe.minX, y: safe.minY, width: safe.width, height: 44)
            toolbar = .zero
            stage = CGRect(x: bounds.minX, y: header.maxY + 6, width: bounds.width,
                           height: max(0, bounds.maxY - header.maxY - 6))
            return
        }
        if hidden {
            header = .zero; toolbar = .zero; stage = bounds
            return
        }
        if let fold {
            let body = fold.first
            let controls = fold.second
            let headerWidth = fold.sideBySide ? controls.maxX - body.minX : body.width
            let height: CGFloat = 44
            header = CGRect(x: body.minX, y: body.minY, width: headerWidth, height: height)
            toolbar = CGRect(x: controls.midX - min(520, controls.width) / 2, y: controls.maxY - toolbarHeight,
                width: min(520, controls.width), height: toolbarHeight)
            stage = CGRect(x: body.minX, y: header.maxY + 6, width: body.width,
                height: max(0, body.maxY - header.maxY - 6))
        } else if rail {
            let railWidth: CGFloat = largeText ? min(296, safe.width * 0.45) : 56
            let height = floating && !largeText ? min(safe.height, 320) : safe.height
            toolbar = CGRect(x: safe.maxX - railWidth, y: safe.midY - height / 2, width: railWidth, height: height)
            let width = max(0, safe.width - railWidth - 8)
            header = CGRect(x: compactHeader ? safe.minX : safe.minX + max(0, (width - 440) / 2), y: safe.minY,
                            width: compactHeader ? width : min(440, width),
                            height: compactHeader ? (adaptiveHeader && width < Self.singleRowWidth ? 90 : 44) : headerHeight)
            stage = CGRect(x: safe.minX, y: header.maxY + 6, width: width,
                           height: max(0, safe.maxY - header.maxY - 6))
        } else {
            let width = min(520, safe.width)
            toolbar = CGRect(x: safe.midX - width / 2, y: safe.maxY - toolbarHeight,
                             width: width, height: toolbarHeight)
            header = CGRect(x: floating ? safe.minX : safe.midX - min(440, safe.width) / 2, y: safe.minY,
                            width: floating ? safe.width : min(440, safe.width),
                            height: compactHeader ? (adaptiveHeader && safe.width < Self.singleRowWidth ? 90 : 44) : headerHeight)
            stage = CGRect(x: safe.minX, y: header.maxY + 6, width: safe.width,
                           height: max(0, toolbar.minY - header.maxY - 14))
        }
    }
}

/// Meeting chrome grows with text preferences while keeping the media and touch targets usable.
@MainActor
enum MeetingControlMetrics {
    static func captionFont(for traits: UITraitCollection) -> UIFont {
        UIFontMetrics(forTextStyle: .caption2).scaledFont(for: .systemFont(ofSize: 12, weight: .medium),
            maximumPointSize: 18, compatibleWith: traits)
    }
    static func boundSymbol(in button: UIButton) {
        button.configuration?.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(pointSize: 22, weight: .medium)
        button.imageView?.adjustsImageSizeForAccessibilityContentSizeCategory = false
        (button as? MeetingMenuButton)?.boundedSymbolSide = 22
    }
}

/// Keep meeting controls visible for the entire lifetime of a system menu.
class MeetingMenuButton: UIButton {
    var onMenuVisibilityChanged: ((Bool) -> Void)?
    var boundedSymbolSide: CGFloat? { didSet { setNeedsLayout() } }
    var minimumHitSize: CGSize = .zero
    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        guard minimumHitSize != .zero else { return super.point(inside: point, with: event) }
        let dx = min(0, (bounds.width - minimumHitSize.width) / 2)
        let dy = min(0, (bounds.height - minimumHitSize.height) / 2)
        return bounds.insetBy(dx: dx, dy: dy).contains(point)
    }
    override func layoutSubviews() {
        super.layoutSubviews()
        guard let side = boundedSymbolSide, let image = imageView else { return }
        // Configurations can grow the image independently of their capped title font.
        let center = image.center
        image.adjustsImageSizeForAccessibilityContentSizeCategory = false
        image.contentMode = .scaleAspectFit
        image.transform = .identity
        image.bounds.size = CGSize(width: side, height: side)
        image.center = center
    }
    override func contextMenuInteraction(_ interaction: UIContextMenuInteraction,
        willDisplayMenuFor configuration: UIContextMenuConfiguration, animator: UIContextMenuInteractionAnimating?) {
        super.contextMenuInteraction(interaction, willDisplayMenuFor: configuration, animator: animator)
        onMenuVisibilityChanged?(true)
    }
    override func contextMenuInteraction(_ interaction: UIContextMenuInteraction,
        willEndFor configuration: UIContextMenuConfiguration, animator: UIContextMenuInteractionAnimating?) {
        super.contextMenuInteraction(interaction, willEndFor: configuration, animator: animator)
        if let animator { animator.addCompletion { [weak self] in self?.onMenuVisibilityChanged?(false) } }
        else { onMenuVisibilityChanged?(false) }
    }
}

/// All call actions share an optical icon center, optional stateful circle backdrop, and accessibility caption baseline.
final class AlignedCallButton: MeetingMenuButton {
    enum CircleStyle: Equatable {
        case none
        case neutral
        case activeLight
        case activeAccent
        case mutedNeutral
        case activeTinted
        case destructiveFilled
    }

    var showsCaption = false { didSet { if oldValue != showsCaption { setNeedsLayout() } } }
    var circleStyle: CircleStyle = .none { didSet { if oldValue != circleStyle { setNeedsLayout() } } }
    var isHeroCenter = false { didSet { if oldValue != isHeroCenter { setNeedsLayout() } } }
    private let circleBackdrop = UIView()
    private let symbolView = UIImageView()
    private let caption = UILabel()
    private var symbolContent: UIView?

    override init(frame: CGRect) {
        super.init(frame: frame)
        circleBackdrop.isUserInteractionEnabled = false
        circleBackdrop.isAccessibilityElement = false
        circleBackdrop.layer.cornerCurve = .circular
        circleBackdrop.isHidden = true
        symbolView.contentMode = .scaleAspectFit
        symbolView.isUserInteractionEnabled = false
        caption.textAlignment = .center
        caption.numberOfLines = 1
        caption.lineBreakMode = .byTruncatingTail
        caption.adjustsFontSizeToFitWidth = true
        caption.minimumScaleFactor = 0.75
        caption.allowsDefaultTighteningForTruncation = true
        caption.isUserInteractionEnabled = false
        addSubview(circleBackdrop); addSubview(symbolView); addSubview(caption)
    }
    required init?(coder: NSCoder) { nil }
    /// Custom icons use the same optical slot as ordinary SF Symbols.
    /// UIKit's imageView is deliberately hidden by this control.
    func setSymbolContent(_ content: UIView?) {
        symbolContent?.removeFromSuperview()
        symbolContent = content
        if let content { content.isUserInteractionEnabled = false; addSubview(content) }
        setNeedsLayout()
    }
    override var intrinsicContentSize: CGSize { CGSize(width: 44, height: 54) }
    override func layoutSubviews() {
        super.layoutSubviews()
        imageView?.isHidden = true; titleLabel?.isHidden = true
        let font = MeetingControlMetrics.captionFont(for: traitCollection)
        caption.font = font
        caption.text = configuration?.title
        let effectiveForeground: UIColor
        switch circleStyle {
        case .none:
            effectiveForeground = configuration?.baseForegroundColor ?? tintColor ?? .white
        case .neutral, .mutedNeutral:
            effectiveForeground = UIColor.white.withAlphaComponent(0.88)
        case .activeLight:
            effectiveForeground = .black
        case .activeAccent:
            effectiveForeground = UIColor(red: 1, green: 0.60, blue: 0.33, alpha: 1)
        case .activeTinted, .destructiveFilled:
            effectiveForeground = .white
        }
        caption.textColor = circleStyle == .none ? effectiveForeground : (configuration?.baseForegroundColor ?? .white)
        symbolView.tintColor = effectiveForeground
        let alpha: CGFloat = isEnabled ? 1 : 0.4
        caption.alpha = alpha; symbolView.alpha = alpha
        caption.isHidden = !showsCaption
        let emphasizesControl = isHeroCenter && circleStyle != .mutedNeutral
        let pointSize: CGFloat = (!showsCaption && emphasizesControl) ? 24 : 22
        symbolView.image = configuration?.image?.withConfiguration(UIImage.SymbolConfiguration(pointSize: pointSize, weight: .medium))
        let textHeight = caption.sizeThatFits(CGSize(width: max(1, bounds.width - 2), height: .greatestFiniteMagnitude)).height
        let captionHeight = max(17, min(ceil(textHeight), max(17, bounds.height - 34)))
        let groupHeight: CGFloat = showsCaption ? 26 + 4 + captionHeight : 26
        let top = max(2, (bounds.height - groupHeight) / 2)
        symbolView.frame = CGRect(x: bounds.midX - 13, y: top, width: 26, height: 26)
        symbolView.isHidden = symbolContent != nil
        symbolContent?.frame = symbolView.frame
        symbolContent?.alpha = alpha
        caption.frame = CGRect(x: 1, y: top + 30, width: max(0, bounds.width - 2), height: captionHeight)

        let showCircle = !showsCaption && circleStyle != .none
        circleBackdrop.isHidden = !showCircle
        if showCircle {
            let maxSide = min(bounds.width, bounds.height)
            let desiredSide: CGFloat = emphasizesControl
                ? (bounds.width >= 54 ? 52 : 48)
                : (bounds.width >= 52 ? 46 : 44)
            let side = min(maxSide, desiredSide)
            circleBackdrop.frame = CGRect(x: bounds.midX - side / 2, y: bounds.midY - side / 2, width: side, height: side)
            circleBackdrop.layer.cornerRadius = side / 2
            circleBackdrop.alpha = alpha
            switch circleStyle {
            case .none:
                break
            case .neutral, .mutedNeutral:
                circleBackdrop.backgroundColor = UIColor.white.withAlphaComponent(0.09)
                circleBackdrop.layer.borderWidth = 1
                circleBackdrop.layer.borderColor = UIColor.white.withAlphaComponent(0.08).cgColor
            case .activeLight:
                circleBackdrop.backgroundColor = .white
                circleBackdrop.layer.borderWidth = 0
                circleBackdrop.layer.borderColor = nil
            case .activeAccent:
                circleBackdrop.backgroundColor = UIColor(red: 1, green: 0.60, blue: 0.33, alpha: 0.22)
                circleBackdrop.layer.borderWidth = 1.5
                circleBackdrop.layer.borderColor = UIColor(red: 1, green: 0.60, blue: 0.33, alpha: 0.72).cgColor
            case .activeTinted:
                circleBackdrop.backgroundColor = UIColor.white.withAlphaComponent(0.20)
                circleBackdrop.layer.borderWidth = 1
                circleBackdrop.layer.borderColor = UIColor.white.withAlphaComponent(0.25).cgColor
            case .destructiveFilled:
                circleBackdrop.backgroundColor = .systemRed
                circleBackdrop.layer.borderWidth = 0
                circleBackdrop.layer.borderColor = nil
            }
        }
    }
}

final class CallToolbar: UIView {
    private let surface = MeetingChromeContainer(radius: 32)
    private let endSurface = MeetingChromeContainer(radius: 32)
    private let leaveDivider = UIView()
    private let shareDivider = UIView()
    private var shareRowHeight: CGFloat = 0
    var separatesLast = false { didSet { if oldValue != separatesLast { setNeedsLayout() } } }
    var inlineAccessWidth: CGFloat = 0 { didSet { if oldValue != inlineAccessWidth { setNeedsLayout() } } }
    private let items: [UIView]
    var rail = false { didSet { if oldValue != rail { setNeedsLayout() } } }
    var largeText = false { didSet { if oldValue != largeText { setNeedsLayout() } } }
    var preferredHeight: CGFloat {
        let font = MeetingControlMetrics.captionFont(for: traitCollection)
        return largeText ? CGFloat((items.count + 1) / 2) * max(64, ceil(font.lineHeight) + 40) + 10 : 64
    }
    init(items: [UIView]) {
        self.items = items
        super.init(frame: .zero)
        overrideUserInterfaceStyle = .dark
        surface.frame = bounds
        surface.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        addSubview(surface)
        addSubview(endSurface)
        endSurface.isHidden = true
        leaveDivider.backgroundColor = UIColor.white.withAlphaComponent(0.16)
        leaveDivider.isUserInteractionEnabled = false
        leaveDivider.isAccessibilityElement = false
        surface.contentView.addSubview(leaveDivider)
        shareDivider.backgroundColor = leaveDivider.backgroundColor
        shareDivider.isHidden = true
        shareDivider.isUserInteractionEnabled = false
        surface.contentView.addSubview(shareDivider)
        items.forEach { $0.translatesAutoresizingMaskIntoConstraints = true; surface.contentView.addSubview($0) }
        accessibilityElements = items
        layer.cornerRadius = 32
        accessibilityIdentifier = "Meeting toolbar"
    }
    required init?(coder: NSCoder) { nil }
    /// Supplemental tools use MeetingAccessControls, outside the primary sequence.
    convenience init(share: UIView, camera: UIView, audio: UIView, microphone: UIView,
                     reactions: UIView, leave: UIView) {
        self.init(items: [share, camera, audio, microphone, reactions, leave])
    }
    func arrange(rail: Bool, largeText: Bool) { self.rail = rail; self.largeText = largeText }
    func placeAccessControls(_ access: MeetingAccessControls, geometry: MeetingAccessGeometry, in host: UIView) {
        access.sharesToolbarSurface = false
        if shareRowHeight != 0 {
            shareRowHeight = 0
            shareDivider.isHidden = true
            accessibilityElements = items
            setNeedsLayout()
        }
        if access.superview !== host { host.insertSubview(access, aboveSubview: self) }
        access.frame = geometry.access
    }
    override func layoutSubviews() {
        super.layoutSubviews()
        let isRTL = effectiveUserInterfaceLayoutDirection == .rightToLeft
        let separated = separatesLast && !rail && !largeText && items.count > 1
        endSurface.isHidden = !separated
        let destructiveCircle = (items.last as? AlignedCallButton)?.circleStyle == .destructiveFilled
        leaveDivider.isHidden = separated || largeText || items.count < 2 || destructiveCircle
        if separated {
            let ltrEnd = CGRect(x: bounds.maxX - 54, y: 0, width: 54, height: bounds.height)
            let ltrSurface = CGRect(x: 0, y: 0, width: ltrEnd.minX - 8 - inlineAccessWidth, height: bounds.height)
            let end = mirroredHorizontallyIfRTL(ltrEnd, within: bounds)
            surface.frame = mirroredHorizontallyIfRTL(ltrSurface, within: bounds)
            endSurface.frame = end
            surface.layoutIfNeeded(); endSurface.layoutIfNeeded()
            let area = surface.frame.insetBy(dx: 4, dy: 4)
            let width = area.width / CGFloat(items.count - 1)
            for (index, item) in items.enumerated() {
                setCaptions(in: item, visible: false)
                let isLast = index == items.count - 1
                let rect: CGRect
                if isLast {
                    rect = end.insetBy(dx: 4, dy: 4)
                } else {
                    let x = isRTL
                        ? area.maxX - CGFloat(index + 1) * width
                        : area.minX + CGFloat(index) * width
                    rect = CGRect(x: x, y: area.minY, width: width, height: area.height)
                }
                place(item, in: isLast ? endSurface : surface, frame: rect)
            }
            return
        }
        surface.frame = bounds; surface.layoutIfNeeded()
        shareDivider.frame = .zero
        let columns = rail ? (largeText ? 2 : 1) : largeText ? 2 : items.count
        let rows = (items.count + columns - 1) / columns
        let horizontalInset: CGFloat = (rail || bounds.width <= 320) ? 6 : 8
        let area = bounds.inset(by: UIEdgeInsets(top: 4, left: horizontalInset, bottom: 4, right: horizontalInset))
        let extent = rail ? area.height : area.width
        let usesGap = !leaveDivider.isHidden && !largeText && items.count > 1 && extent >= CGFloat(items.count) * 44 + 6
        let gap: CGFloat = usesGap ? 6 : 0
        let width = (area.width - (rail ? 0 : gap)) / CGFloat(columns)
        let height = (area.height - (rail ? gap : 0)) / CGFloat(rows)
        for (index, item) in items.enumerated() {
            setCaptions(in: item, visible: largeText)
            let last = index == items.count - 1
            let insetX: CGFloat = (rail || width <= 46) ? 0 : 1
            let ltrRect = CGRect(
                x: area.minX + CGFloat(index % columns) * width + (last && !rail ? gap : 0),
                y: area.minY + CGFloat(index / columns) * height + (last && rail ? gap : 0),
                width: width,
                height: height
            ).insetBy(dx: insetX, dy: 0)
            let rect = rail ? ltrRect : mirroredHorizontallyIfRTL(ltrRect, within: area)
            place(item, in: surface, frame: rect)
        }
        if let last = items.last, !leaveDivider.isHidden {
            let lastFrame = convert(last.bounds, from: last)
            let horizontalDividerX = isRTL ? (lastFrame.maxX + gap / 2) : (lastFrame.minX - gap / 2 - 1)
            leaveDivider.frame = rail ? CGRect(x: area.minX + 8, y: lastFrame.minY - gap / 2,
                width: max(0, area.width - 16), height: 1) : CGRect(x: horizontalDividerX,
                y: area.midY - 14, width: 1, height: 28)
        }
    }

    private func mirroredHorizontallyIfRTL(_ rect: CGRect, within container: CGRect) -> CGRect {
        guard effectiveUserInterfaceLayoutDirection == .rightToLeft else { return rect }
        return CGRect(
            x: container.minX + (container.maxX - rect.maxX),
            y: rect.minY,
            width: rect.width,
            height: rect.height
        )
    }
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        let hit = super.hitTest(point, with: event)
        // The wide layout reserves an empty slot for contextual tools. The
        // toolbar's bounding rectangle must not block controls in that slot.
        return hit === self ? nil : hit
    }
    private func place(_ item: UIView, in host: MeetingChromeContainer, frame: CGRect) {
        if item.superview !== host.contentView { host.contentView.addSubview(item) }
        item.frame = host.contentView.convert(frame, from: self)
    }
    private func setCaptions(in view: UIView, visible: Bool) {
        if let button = view as? AlignedCallButton { button.showsCaption = visible }
        else { view.subviews.forEach { setCaptions(in: $0, visible: visible) } }
    }
}

/// A stable floating row for meeting identity and actions at every window size.
/// The same button keeps its action and accessibility identity as the call resizes.
final class MeetingHeaderShortcut: MeetingMenuButton {
    private let pillBackground = UIView()
    private let symbol = UIImageView()
    private let value = UILabel()
    private let valuePill = UIView()
    private let caption = UILabel()
    private var pillMode = false
    private var badgeStyle = false
    private var pillFill: UIColor = UIColor.white.withAlphaComponent(0.09)
    private var pillBorder: UIColor? = UIColor.white.withAlphaComponent(0.08)

    override init(frame: CGRect) {
        super.init(frame: frame)
        pillBackground.layer.cornerCurve = .continuous
        pillBackground.isUserInteractionEnabled = false
        pillBackground.isAccessibilityElement = false
        pillBackground.isHidden = true
        addSubview(pillBackground)
        valuePill.layer.cornerCurve = .continuous
        valuePill.isUserInteractionEnabled = false
        valuePill.isAccessibilityElement = false
        valuePill.isHidden = true
        addSubview(valuePill)
        symbol.contentMode = .scaleAspectFit
        for label in [value, caption] {
            label.adjustsFontSizeToFitWidth = true
            label.minimumScaleFactor = 0.8
            label.textAlignment = .center
            label.isAccessibilityElement = false
        }
        for item in [symbol, value, caption] {
            item.isUserInteractionEnabled = false
            item.isHidden = true
            addSubview(item)
        }
    }
    required init?(coder: NSCoder) { nil }

    func setPortraitPill(value text: String? = nil, fill: UIColor? = nil, border: UIColor? = nil, badgeStyle: Bool = false) {
        let nextFill = fill ?? UIColor.white.withAlphaComponent(0.09)
        let nextBorder = border ?? (fill == nil ? UIColor.white.withAlphaComponent(0.08) : nil)
        guard !pillMode || caption.text != nil || value.text != text || pillFill != nextFill ||
                pillBorder != nextBorder || self.badgeStyle != badgeStyle else { return }
        pillMode = true
        caption.text = nil
        value.text = text
        pillFill = nextFill
        pillBorder = nextBorder
        self.badgeStyle = badgeStyle
        setNeedsLayout()
    }

    func clearPortraitMode() {
        guard pillMode || caption.text != nil || value.text != nil else { return }
        pillMode = false
        caption.text = nil
        value.text = nil
        badgeStyle = false
        setNeedsLayout()
    }

    func fittingPillWidth() -> CGFloat {
        let symbolW: CGFloat = 16
        guard let text = value.text, !text.isEmpty else { return 38 }
        let font = UIFont.monospacedDigitSystemFont(ofSize: 12, weight: .semibold)
        let textW = ceil((text as NSString).size(withAttributes: [.font: font]).width)
        let badgeExtra: CGFloat = badgeStyle ? 10 : 0
        return max(46, ceil(16 + symbolW + 5 + textW + badgeExtra))
    }

    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        let dx = min(0, (bounds.width - 44) / 2)
        let dy = min(0, (bounds.height - 44) / 2)
        return bounds.insetBy(dx: dx, dy: dy).contains(point)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        imageView?.isHidden = pillMode
        titleLabel?.isHidden = pillMode
        caption.isHidden = true
        pillBackground.isHidden = !pillMode
        symbol.isHidden = !pillMode
        value.isHidden = !pillMode || value.text == nil
        valuePill.isHidden = !pillMode || !badgeStyle || value.text == nil
        guard pillMode else { return }

        let pillHeight: CGFloat = min(32, max(26, bounds.height - 10))
        let pillFrame = CGRect(x: 0, y: floor((bounds.height - pillHeight) / 2), width: bounds.width, height: pillHeight)
        pillBackground.frame = pillFrame
        pillBackground.layer.cornerRadius = pillHeight / 2
        pillBackground.backgroundColor = pillFill
        pillBackground.layer.borderWidth = pillBorder == nil ? 0 : 1
        pillBackground.layer.borderColor = pillBorder?.cgColor

        let fg = configuration?.baseForegroundColor ?? .label
        symbol.image = configuration?.image?.withConfiguration(UIImage.SymbolConfiguration(pointSize: 15, weight: .medium))
        symbol.tintColor = fg

        let font = UIFont.monospacedDigitSystemFont(ofSize: 12, weight: .semibold)
        value.font = font
        value.textColor = badgeStyle ? .black : fg

        let symbolSide: CGFloat = 16
        let hasValue = !value.isHidden
        let gap: CGFloat = hasValue ? 5 : 0
        let rawTextW = hasValue ? ceil(value.intrinsicContentSize.width) : 0
        let badgePad: CGFloat = badgeStyle && hasValue ? 8 : 0
        let maxTextW = max(0, pillFrame.width - 12 - symbolSide - gap - badgePad)
        let textW = min(rawTextW, maxTextW)
        let totalW = symbolSide + gap + textW + badgePad
        let startX = floor(pillFrame.midX - totalW / 2)
        let mirrored = effectiveUserInterfaceLayoutDirection == .rightToLeft

        let symbolX = mirrored ? startX + textW + badgePad + gap : startX
        symbol.frame = CGRect(x: symbolX, y: floor(pillFrame.midY - symbolSide / 2), width: symbolSide, height: symbolSide)

        if hasValue {
            let valueX = mirrored ? startX : startX + symbolSide + gap
            let badgeW = textW + badgePad
            if badgeStyle {
                let badgeH: CGFloat = 17
                valuePill.frame = CGRect(x: valueX, y: floor(pillFrame.midY - badgeH / 2), width: badgeW, height: badgeH)
                valuePill.layer.cornerRadius = badgeH / 2
                valuePill.backgroundColor = .white
                value.frame = valuePill.frame
            } else {
                value.frame = CGRect(x: valueX, y: floor(pillFrame.midY - 9), width: textW, height: 18)
            }
        }
    }
}

final class CompactCallHeader: UIView {
    let minimize = MeetingMenuButton(type: .system)
    let details = MeetingMenuButton(type: .system)
    let assistant = MeetingHeaderShortcut(type: .system)
    let switcher = MeetingHeaderShortcut(type: .system)
    let previous = MeetingMenuButton(type: .system)
    let nextStream = MeetingMenuButton(type: .system)
    let automatic = MeetingMenuButton(type: .system)
    let pin = MeetingMenuButton(type: .system)
    let layoutButton = MeetingMenuButton(type: .system)
    let participants = MeetingHeaderShortcut(type: .system)
    let missed = MeetingMenuButton(type: .system)
    let conversation = MeetingHeaderShortcut(type: .system)
    let transcript = MeetingMenuButton(type: .system)
    let focus = MeetingMenuButton(type: .system)
    private let overflow = MeetingMenuButton(type: .system)
    weak var hostedViewButton: UIButton?
    weak var hostedMoreButton: UIButton?
    var onPortraitOverflowChanged: (([UIButton]) -> Void)?
    var onMenuVisibilityChanged: ((Bool) -> Void)? {
        didSet {
            layoutButton.onMenuVisibilityChanged = onMenuVisibilityChanged
            overflow.onMenuVisibilityChanged = onMenuVisibilityChanged
            transcript.onMenuVisibilityChanged = onMenuVisibilityChanged
        }
    }
    private let assistantBadge = UILabel()
    private let switcherBadge = UILabel()
    private let participantsBadge = UILabel()
    private let chatBadge = UILabel()
    private let missedBadge = UILabel()
    private let transcriptPill = UIView()
    private let transcriptDot = UIView()
    private let hostedViewPill = UIView()
    private let hostedMorePill = UIView()
    private let sourceLabel = UILabel()
    private let secondaryLabel = UILabel()
    private let privacyIcon = UIImageView()
    private let chevronIcon = UIImageView()
    private let speakerIndicator = ActiveSpeakerIndicator(font: .systemFont(ofSize: 13, weight: .medium))
    private let minimizeSurface = MeetingChromeContainer(radius: 22)
    private let identitySurface = MeetingChromeContainer(radius: 22)
    private let actionsSurface = MeetingChromeContainer(radius: 22)
    private let rowDivider = UIView()
    private var identityTitle = ""
    private var fallbackSubtitle: String?
    private var presenterName: String?
    var division: CGRect? { didSet { if oldValue != division { setNeedsLayout() } } }
    var actionRowOffset: CGFloat = 0 { didSet { if oldValue != actionRowOffset { setNeedsLayout() } } }
    private var callStatus: String?
    private var privacySymbol: String?
    private var privacyDescription: String?
    private var transcriptionState: IOSTranscriptionIndicatorState = .off
    private struct Identity: Equatable {
        let title: String
        let subtitle: String?
        let presenterName: String?
        let status: String?
        let speaker: CallSpeaker?
        let privacySymbol: String?
        let privacyDescription: String?
    }
    private var renderedIdentity: Identity?
    private struct Layout: Equatable {
        let mode: MeetingLayoutMode
        let followsSpeaker: Bool
    }
    private var renderedLayout: Layout?
    private struct WorkspaceState: Equatable {
        let minimizeAvailable: Bool
        let assistantAvailable: Bool
        let assistantSymbol: String
        let assistantColor: UIColor
        let assistantLabel: String
        let assistantAlertCount: Int
        let switcherAvailable: Bool
        let activeMeetingCount: Int
    }
    private var renderedWorkspace: WorkspaceState?
    private var availableActions = Set<ObjectIdentifier>()
    private var layoutAvailable = false
    private var disclosureOnly = false
    private var minimizeAvailable = false
    private var assistantAvailable = false
    private var switcherAvailable = false
    private var assistantAlertCount = 0
    private var activeMeetingCount = 0
    private var assistantColor: UIColor = .label
    private var assistantIsActive = false
    private var portraitOverflowCache: [ObjectIdentifier] = []
    private struct OverflowItem: Equatable {
        let button: ObjectIdentifier
        let title: String
        let enabled: Bool
        let menu: ObjectIdentifier?
    }
    private var overflowItems: [OverflowItem] = []
    private var actions: [UIButton] {
        [assistant, switcher, layoutButton, previous, automatic, nextStream, pin, participants, missed, conversation, transcript, focus]
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        accessibilityIdentifier = "Compact meeting header"
        backgroundColor = .clear
        addSubview(minimizeSurface); addSubview(identitySurface); addSubview(actionsSurface)
        minimize.configuration = .plain()
        minimize.configuration?.baseForegroundColor = .label
        minimize.configuration?.image = UIImage(systemName: "chevron.down")
        MeetingControlMetrics.boundSymbol(in: minimize)
        minimize.accessibilityLabel = L("Return to Home")
        minimize.accessibilityIdentifier = "call.minimize"
        minimize.showsLargeContentViewer = true
        minimize.largeContentTitle = L("Return to Home")
        minimize.largeContentImage = UIImage(systemName: "chevron.down")
        minimize.isHidden = true
        minimizeSurface.isHidden = true
        minimizeSurface.contentView.addSubview(minimize)
        details.contentHorizontalAlignment = .leading
        details.configuration = .plain()
        details.configuration?.titleLineBreakMode = .byTruncatingTail
        details.configuration?.image = UIImage(systemName: "info.circle")
        details.configuration?.imagePadding = 6
        details.configuration?.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attributes in
            var attributes = attributes
            attributes.font = UIFontMetrics(forTextStyle: .callout).scaledFont(for: .systemFont(ofSize: 15, weight: .medium), maximumPointSize: 20)
            return attributes
        }
        MeetingControlMetrics.boundSymbol(in: details)
        details.accessibilityIdentifier = "Meeting details"
        identitySurface.contentView.addSubview(details)
        rowDivider.backgroundColor = .separator
        rowDivider.isUserInteractionEnabled = false
        rowDivider.isHidden = true
        identitySurface.contentView.addSubview(rowDivider)
        sourceLabel.font = .systemFont(ofSize: 11)
        sourceLabel.textColor = .secondaryLabel
        sourceLabel.lineBreakMode = .byTruncatingTail
        sourceLabel.isUserInteractionEnabled = false
        sourceLabel.isAccessibilityElement = false
        speakerIndicator.isAccessibilityElement = false
        speakerIndicator.contentInset = 0
        details.addSubview(sourceLabel); details.addSubview(speakerIndicator)
        secondaryLabel.font = .preferredFont(forTextStyle: .caption1)
        secondaryLabel.textColor = .secondaryLabel
        secondaryLabel.isUserInteractionEnabled = false
        secondaryLabel.isAccessibilityElement = false
        details.addSubview(secondaryLabel)
        privacyIcon.contentMode = .scaleAspectFit
        privacyIcon.isUserInteractionEnabled = false
        privacyIcon.isAccessibilityElement = false
        details.addSubview(privacyIcon)
        chevronIcon.image = UIImage(systemName: "chevron.right", withConfiguration: UIImage.SymbolConfiguration(pointSize: 11, weight: .semibold))
        chevronIcon.tintColor = .tertiaryLabel
        chevronIcon.contentMode = .scaleAspectFit
        chevronIcon.isUserInteractionEnabled = false
        chevronIcon.isAccessibilityElement = false
        details.addSubview(chevronIcon)
        for view in [hostedViewPill, hostedMorePill] {
            view.backgroundColor = UIColor.white.withAlphaComponent(0.09)
            view.layer.cornerCurve = .continuous
            view.layer.borderWidth = 1
            view.layer.borderColor = UIColor.white.withAlphaComponent(0.08).cgColor
            view.isUserInteractionEnabled = false
            view.isAccessibilityElement = false
            view.isHidden = true
            identitySurface.contentView.addSubview(view)
        }
        transcriptPill.backgroundColor = UIColor.white.withAlphaComponent(0.09)
        transcriptPill.layer.borderWidth = 1
        transcriptPill.layer.borderColor = UIColor.white.withAlphaComponent(0.08).cgColor
        transcriptPill.isUserInteractionEnabled = false
        transcriptPill.isAccessibilityElement = false
        transcriptPill.layer.cornerCurve = .continuous
        transcriptPill.isHidden = true
        transcript.addSubview(transcriptPill)
        transcriptDot.isUserInteractionEnabled = false
        transcriptDot.isAccessibilityElement = false
        transcriptDot.layer.cornerRadius = 3
        transcriptDot.clipsToBounds = true
        transcriptDot.isHidden = true
        transcript.addSubview(transcriptDot)
        for (button, symbol, label) in [
            (assistant, "sparkles", L("Assistant mode")),
            (switcher, "rectangle.stack.badge.plus", L("Meetings & join another")),
            (layoutButton, "square.grid.2x2", L("Meeting layout")),
            (previous, "chevron.left", L("Previous stream")),
            (automatic, "arrow.triangle.2.circlepath", L("Automatic view")),
            (nextStream, "chevron.right", L("Next stream")),
            (pin, "pin", L("Pin")),
            (participants, "person.2.fill", L("Musicians")),
            (missed, "clock.arrow.circlepath", L("Catch up")),
            (conversation, "bubble.left", L("Chat")),
            (transcript, "captions.bubble", L("Live text")),
            (focus, "arrow.up.left.and.arrow.down.right", L("Hide controls"))
        ] {
            button.configuration = .plain()
            button.configuration?.baseForegroundColor = .label
            button.configuration?.image = UIImage(systemName: symbol)
            MeetingControlMetrics.boundSymbol(in: button)
            button.accessibilityLabel = label
            actionsSurface.contentView.addSubview(button)
        }
        transcript.accessibilityIdentifier = "call.transcript"
        transcript.showsLargeContentViewer = true
        transcript.largeContentTitle = L("Live text")
        transcript.largeContentImage = UIImage(systemName: "captions.bubble")
        transcript.minimumHitSize = CGSize(width: 44, height: 44)
        assistant.accessibilityIdentifier = "call.assistant"
        assistant.showsLargeContentViewer = true
        assistant.largeContentTitle = L("Assistant mode")
        assistant.largeContentImage = UIImage(systemName: "sparkles")
        assistant.isHidden = true
        switcher.accessibilityIdentifier = "call.switcher"
        switcher.showsLargeContentViewer = true
        switcher.largeContentTitle = L("Meetings & join another")
        switcher.largeContentImage = UIImage(systemName: "rectangle.stack.badge.plus")
        switcher.isHidden = true
        availableActions = Set(actions.filter {
            $0 !== layoutButton && $0 !== assistant && $0 !== switcher
        }.map(ObjectIdentifier.init))
        overflow.configuration = .plain()
        overflow.configuration?.baseForegroundColor = .label
        overflow.configuration?.image = UIImage(systemName: "ellipsis")
        MeetingControlMetrics.boundSymbol(in: overflow)
        overflow.showsMenuAsPrimaryAction = true
        overflow.accessibilityLabel = L("More meeting controls")
        overflow.accessibilityIdentifier = "More meeting controls"
        overflow.isHidden = true
        actionsSurface.contentView.addSubview(overflow)
        for (button, badge) in [(assistant, assistantBadge), (switcher, switcherBadge), (participants, participantsBadge),
                                (conversation, chatBadge), (missed, missedBadge)] {
            badge.font = .systemFont(ofSize: 10, weight: .semibold)
            badge.textAlignment = .center
            badge.textColor = .black; badge.backgroundColor = .systemOrange
            badge.layer.cornerRadius = 7; badge.clipsToBounds = true
            badge.isAccessibilityElement = false; badge.isUserInteractionEnabled = false
            badge.isHidden = true
            button.addSubview(badge)
        }
        chatBadge.backgroundColor = .white
        for badge in [switcherBadge, participantsBadge] {
            badge.textColor = .label
            badge.backgroundColor = .tertiarySystemGroupedBackground
        }
        automatic.configuration?.image = nil
        automatic.configuration?.title = L("Auto")
        automatic.configuration?.contentInsets = .zero
        automatic.configuration?.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attributes in
            var attributes = attributes
            attributes.font = UIFont.systemFont(ofSize: 12, weight: .medium)
            return attributes
        }
    }
    required init?(coder: NSCoder) { nil }

    func hostAccessButtons(view viewButton: UIButton?, more moreButton: UIButton?) {
        if hostedViewButton !== viewButton {
            if hostedViewButton?.superview === identitySurface.contentView { hostedViewButton?.removeFromSuperview() }
            hostedViewButton = viewButton
        }
        if hostedMoreButton !== moreButton {
            if hostedMoreButton?.superview === identitySurface.contentView { hostedMoreButton?.removeFromSuperview() }
            hostedMoreButton = moreButton
        }
        setNeedsLayout()
    }

    func setTranscriptionIndicator(_ state: IOSTranscriptionIndicatorState, menu: UIMenu? = nil) {
        transcriptionState = state
        transcript.menu = menu
        let differentiate = UIAccessibility.shouldDifferentiateWithoutColor
        let symbol: String
        let tint: UIColor
        let fill: UIColor
        let border: UIColor?
        let label: String
        let value: String?
        let showsDot: Bool

        switch state {
        case .local(let modelTitle):
            symbol = differentiate ? "iphone" : "captions.bubble.fill"
            tint = .systemTeal
            fill = UIColor.systemTeal.withAlphaComponent(0.22)
            border = UIColor.systemTeal.withAlphaComponent(0.55)
            label = L("Live text")
            value = modelTitle.map { L("Transcribed on this iPhone") + " · \($0)" } ?? L("Transcribed on this iPhone")
            showsDot = true
        case .remote:
            symbol = "captions.bubble.fill"
            tint = .systemOrange
            fill = UIColor.systemOrange.withAlphaComponent(0.22)
            border = UIColor.systemOrange.withAlphaComponent(0.55)
            label = L("Live text")
            value = L("Service transcript")
            showsDot = true
        case .failed(let reason):
            symbol = "exclamationmark.triangle.fill"
            tint = .systemRed
            fill = UIColor.systemRed.withAlphaComponent(0.22)
            border = UIColor.systemRed.withAlphaComponent(0.55)
            label = L("Live text")
            value = reason ?? L("Transcription stopped")
            showsDot = false
        case .paused:
            symbol = "captions.bubble"
            tint = UIColor.white.withAlphaComponent(0.72)
            fill = UIColor.white.withAlphaComponent(0.09)
            border = UIColor.white.withAlphaComponent(0.08)
            label = L("Live text")
            value = L("Transcription paused")
            showsDot = false
        case .off:
            symbol = "captions.bubble"
            tint = UIColor.white.withAlphaComponent(0.75)
            fill = UIColor.white.withAlphaComponent(0.09)
            border = UIColor.white.withAlphaComponent(0.08)
            label = L("Live text")
            value = nil
            showsDot = false
        }

        transcript.configuration?.image = UIImage(systemName: symbol)
        transcript.configuration?.baseForegroundColor = tint
        transcript.tintColor = tint
        transcript.accessibilityLabel = label
        transcript.accessibilityValue = value
        transcript.largeContentTitle = value ?? label
        transcript.largeContentImage = UIImage(systemName: symbol)
        transcriptPill.backgroundColor = fill
        transcriptPill.layer.borderWidth = border == nil ? 0 : 1
        transcriptPill.layer.borderColor = border?.cgColor
        transcriptDot.backgroundColor = tint
        transcriptDot.isHidden = !showsDot
        setNeedsLayout()
    }

    func setLayout(mode: ConferenceCore.MeetingLayoutMode, available: Bool,
                   choose: @escaping (ConferenceCore.MeetingLayoutMode) -> Void,
                   followSpeaker: (() -> Void)? = nil) {
        layoutAvailable = available
        layoutButton.isHidden = !available
        setNeedsLayout()
        guard available else { return }
        let layout = Layout(mode: mode, followsSpeaker: followSpeaker != nil)
        guard renderedLayout != layout else { return }
        renderedLayout = layout
        layoutButton.configuration?.image = UIImage(systemName: mode == .grid ? "square.grid.2x2" : "rectangle.inset.filled")
        layoutButton.accessibilityIdentifier = "Meeting layout menu"
        layoutButton.accessibilityLabel = L("Layout: %@", mode.title)
        layoutButton.showsMenuAsPrimaryAction = true
        var options: [UIMenuElement] = ConferenceCore.MeetingLayoutMode.allCases.map { option in
            UIAction(title: option.title, image: UIImage(systemName: option.symbol), state: mode == option ? .on : .off) { _ in choose(option) }
        }
        if let followSpeaker {
            options.append(UIAction(title: L("Follow speaker"), image: UIImage(systemName: "waveform")) { _ in followSpeaker() })
        }
        layoutButton.menu = UIMenu(children: options)
        setNeedsLayout()
    }
    func setCallWorkspaceControls(
        minimizeAvailable: Bool,
        assistantAvailable: Bool,
        assistantSymbol: String,
        assistantColor: UIColor,
        assistantLabel: String,
        assistantAlertCount: Int,
        switcherAvailable: Bool,
        activeMeetingCount: Int,
        assistantModeTitle: String? = nil
    ) {
        let nextState = WorkspaceState(
            minimizeAvailable: minimizeAvailable,
            assistantAvailable: assistantAvailable,
            assistantSymbol: assistantSymbol,
            assistantColor: assistantColor,
            assistantLabel: assistantLabel,
            assistantAlertCount: assistantAlertCount,
            switcherAvailable: switcherAvailable,
            activeMeetingCount: activeMeetingCount
        )
        guard renderedWorkspace != nextState else { return }
        renderedWorkspace = nextState
        self.minimizeAvailable = minimizeAvailable
        self.assistantAvailable = assistantAvailable
        self.switcherAvailable = switcherAvailable
        self.assistantAlertCount = assistantAlertCount
        self.activeMeetingCount = activeMeetingCount
        self.assistantColor = assistantColor
        self.assistantIsActive = assistantColor != .label || assistantAlertCount > 0 || (assistantModeTitle?.isEmpty == false && assistantSymbol != "sparkles")

        assistant.configuration?.image = UIImage(systemName: assistantSymbol)
        assistant.configuration?.baseForegroundColor = assistantColor
        assistant.configuration?.title = nil
        assistant.accessibilityLabel = assistantLabel
        assistant.accessibilityValue = [assistantModeTitle, assistantAlertCount > 0 ? "\(assistantAlertCount)" : nil].compactMap { $0 }.joined(separator: ", ")
        if assistant.accessibilityValue?.isEmpty == true { assistant.accessibilityValue = nil }
        assistant.largeContentTitle = assistantLabel
        assistant.largeContentImage = UIImage(systemName: assistantSymbol)
        assistantBadge.text = assistantAlertCount > 99 ? "99+" : String(assistantAlertCount)
        assistantBadge.isHidden = assistantAlertCount == 0

        let switcherSymbol = activeMeetingCount > 1 ? "rectangle.stack.fill" : activeMeetingCount == 1 ? "rectangle" : "rectangle.stack.badge.plus"
        let switcherLabel = activeMeetingCount > 1 ? L("Active meetings") : L("Meetings & join another")
        switcher.configuration?.image = UIImage(systemName: switcherSymbol)
        switcher.accessibilityLabel = switcherLabel
        switcher.accessibilityValue = activeMeetingCount > 0 ? "\(activeMeetingCount)" : nil
        switcher.largeContentTitle = switcherLabel
        switcher.largeContentImage = UIImage(systemName: switcherSymbol)
        switcherBadge.text = "\(activeMeetingCount)"
        switcherBadge.isHidden = activeMeetingCount == 0

        if assistantAvailable && !disclosureOnly {
            availableActions.insert(ObjectIdentifier(assistant))
        } else {
            availableActions.remove(ObjectIdentifier(assistant))
        }
        if switcherAvailable && !disclosureOnly {
            availableActions.insert(ObjectIdentifier(switcher))
        } else {
            availableActions.remove(ObjectIdentifier(switcher))
        }
        setNeedsLayout()
    }

    func update(name: String, navigation: Bool, browsing: Bool, pinned: Bool,
                pinLabel: String?, participantsLabel: String?, chatValue: String?,
                chatCount: Int = 0, missedCount: Int = 0, status: String?, speaking: CallSpeaker? = nil, focusAvailable: Bool,
                privacySymbol: String? = nil, privacyDescription: String? = nil, disclosureOnly: Bool = false,
                chatAvailable: Bool = true, meetingName: String? = nil, participantCount: Int? = nil,
                presenterName: String? = nil) {
        callStatus = status
        identityTitle = meetingName ?? name
        fallbackSubtitle = status ?? presenterName.map { L("%@ is sharing", $0) }
        self.presenterName = presenterName
        self.privacySymbol = privacySymbol; self.privacyDescription = privacyDescription
        details.accessibilityLabel = [L("Jam details"), meetingName, name].compactMap { $0 }.joined(separator: ", ")
        setSpeaker(speaking)
        actions.filter { $0 !== layoutButton }.forEach { $0.isHidden = false }
        for button in [previous, automatic, nextStream] { button.isHidden = !navigation }
        previous.isEnabled = !pinned; nextStream.isEnabled = !pinned
        automatic.isEnabled = browsing || pinned
        pin.isHidden = pinLabel == nil
        pin.configuration?.image = UIImage(systemName: pinned ? "pin.fill" : "pin")
        pin.configuration?.baseForegroundColor = pinned ? .systemOrange : .label
        pin.accessibilityLabel = pinLabel
        pin.accessibilityHint = L("Changes only your view")
        participants.accessibilityLabel = participantsLabel
        participantsBadge.text = participantCount.map { $0 > 99 ? "99+" : String($0) }
        participantsBadge.isHidden = participantCount == nil
        conversation.configuration?.image = UIImage(systemName: chatValue == nil ? "bubble.left" : "bubble.left.fill")
        conversation.configuration?.baseForegroundColor = chatValue == nil ? .label : .white
        conversation.accessibilityValue = chatValue
        conversation.isHidden = !chatAvailable
        chatBadge.text = chatCount > 99 ? "99+" : String(chatCount)
        chatBadge.isHidden = chatCount == 0
        missed.isHidden = missedCount == 0
        missed.configuration?.baseForegroundColor = .systemOrange
        missed.accessibilityLabel = L("Catch up, %ld missed sections", missedCount)
        missedBadge.text = missedCount > 99 ? "99+" : String(missedCount)
        missedBadge.isHidden = missedCount == 0
        focus.isHidden = !focusAvailable
        assistant.isHidden = !assistantAvailable
        switcher.isHidden = !switcherAvailable
        self.disclosureOnly = disclosureOnly
        if disclosureOnly { actions.forEach { $0.isHidden = true } }
        availableActions = Set(actions.filter { $0 !== layoutButton && !$0.isHidden }.map(ObjectIdentifier.init))
        setNeedsLayout()
    }
    func setSpeaker(_ speaker: CallSpeaker?) {
        let visible = callStatus == nil ? speaker : nil
        let identity = Identity(title: identityTitle, subtitle: fallbackSubtitle, presenterName: presenterName, status: callStatus,
            speaker: visible, privacySymbol: privacySymbol, privacyDescription: privacyDescription)
        guard renderedIdentity != identity else { return }
        renderedIdentity = identity
        sourceLabel.text = identityTitle
        sourceLabel.textColor = .label
        sourceLabel.isHidden = false
        let showsPresenter = presenterName != nil && callStatus == nil
        speakerIndicator.setSpeaker(visible, showsSpeakingText: fallbackSubtitle != nil && !showsPresenter)
        secondaryLabel.text = fallbackSubtitle
        secondaryLabel.textColor = callStatus == nil ? .secondaryLabel : .systemOrange
        secondaryLabel.isHidden = fallbackSubtitle == nil || (visible != nil && !showsPresenter)
        details.configuration?.title = nil
        details.configuration?.image = nil
        let showsPrivacyBadge = privacySymbol != nil && privacySymbol != "info.circle"
        if showsPrivacyBadge, let privacySymbol {
            privacyIcon.image = UIImage(systemName: privacySymbol == "record.circle" ? "record.circle.fill" : privacySymbol)
            privacyIcon.tintColor = privacySymbol == "record.circle" ? .systemRed : .systemOrange
            privacyIcon.isHidden = false
        } else {
            privacyIcon.isHidden = true
        }
        details.configuration?.baseForegroundColor = callStatus == nil ? .label : .systemOrange
        let subtitle = showsPresenter ? [fallbackSubtitle, visible?.accessibilityLabel] : [visible?.accessibilityLabel ?? fallbackSubtitle]
        details.accessibilityValue = (subtitle + [privacyDescription]).compactMap { $0 }.joined(separator: ", ")
        setNeedsLayout()
    }
    override func layoutSubviews() {
        super.layoutSubviews()
        let showMinimize = minimizeAvailable && !disclosureOnly && bounds.width >= 156
        let splitAcrossFold = actionRowOffset > 0
        let portrait = bounds.height >= 80 && division == nil && !splitAcrossFold && !disclosureOnly
        let available = disclosureOnly ? [] : actions.filter {
            $0 === layoutButton ? layoutAvailable : availableActions.contains(ObjectIdentifier($0))
        }
        let minimizeHost = portrait ? identitySurface.contentView : minimizeSurface.contentView
        if minimize.superview !== minimizeHost {
            minimizeHost.addSubview(minimize)
            let actionHost = portrait ? identitySurface.contentView : actionsSurface.contentView
            for button in actions + [overflow] { actionHost.addSubview(button) }
            for badge in [assistantBadge, switcherBadge, participantsBadge, chatBadge] {
                badge.alpha = portrait ? 0 : 1
            }
            if !portrait {
                accessibilityElements = nil
                transcriptPill.isHidden = true
                hostedViewPill.isHidden = true
                hostedMorePill.isHidden = true
                transcript.boundedSymbolSide = 22
                for button in [assistant, switcher, participants, conversation] { button.clearPortraitMode() }
                if !portraitOverflowCache.isEmpty {
                    portraitOverflowCache = []
                    onPortraitOverflowChanged?([])
                }
            }
        }
        rowDivider.isHidden = !portrait
        chevronIcon.isHidden = !portrait
        minimize.isHidden = !showMinimize
        if portrait {
            layoutPortrait(available: available, showMinimize: showMinimize)
            return
        }
        let rtl = effectiveUserInterfaceLayoutDirection == .rightToLeft
        minimizeSurface.isHidden = !showMinimize
        if showMinimize {
            let minX: CGFloat = rtl ? bounds.width - 48 : 4
            minimizeSurface.frame = CGRect(x: minX, y: 0, width: 44, height: 44)
            minimizeSurface.layoutIfNeeded()
            minimize.frame = minimizeSurface.contentView.bounds
        }
        let identityStart: CGFloat = showMinimize ? 52 : 4
        let showsIdentity = bounds.width >= 104 || available.isEmpty
        let reserved: CGFloat = showsIdentity && !splitAcrossFold ?
            (showMinimize ? 164 : 128) : (showMinimize && !splitAcrossFold ? 56 : 8)
        let actionWidth = division.map { rtl ? $0.minX - 8 : bounds.maxX - $0.maxX - 8 } ?? (bounds.width - reserved)
        let capacity = max(1, Int(max(0, actionWidth) / 44))
        let needsOverflow = available.count > capacity || !showsIdentity || (minimizeAvailable && !disclosureOnly && !showMinimize)
        let priority: [UIButton] = [assistant, switcher, participants, conversation, transcript, focus, missed, layoutButton, pin, previous, automatic, nextStream]
        let availableIDs = Set(available.map(ObjectIdentifier.init))
        let direct = Set(priority.filter { availableIDs.contains(ObjectIdentifier($0)) }
            .prefix(needsOverflow ? max(0, capacity - 1) : capacity).map(ObjectIdentifier.init))
        var visible = available.filter { direct.contains(ObjectIdentifier($0)) }
        actions.forEach { $0.isHidden = !direct.contains(ObjectIdentifier($0)) }
        overflow.isHidden = !needsOverflow
        if needsOverflow {
            var hiddenItems: [UIButton] = []
            if minimizeAvailable && !disclosureOnly && !showMinimize {
                hiddenItems.append(minimize)
            }
            if !showsIdentity {
                hiddenItems.append(details)
            }
            hiddenItems.append(contentsOf: available.filter { !direct.contains(ObjectIdentifier($0)) })
            updateOverflow(hiddenItems)
            visible.append(overflow)
        }
        let surfaceWidth = CGFloat(visible.count) * 44 + 6
        let start = rtl ? CGFloat(4) : (bounds.maxX - CGFloat(visible.count) * 44 - 4)
        details.isHidden = !showsIdentity
        identitySurface.isHidden = !showsIdentity
        let identityWidth: CGFloat
        let identityX: CGFloat
        if rtl {
            let rightEdge = bounds.width - identityStart
            let leftEdge = splitAcrossFold ? CGFloat(2) : (division?.maxX ?? (start + surfaceWidth)) + 8
            identityWidth = max(0, rightEdge - leftEdge)
            let clamped = min(division != nil ? identityWidth : 440, identityWidth)
            identityX = rightEdge - clamped
            identitySurface.frame = CGRect(x: identityX, y: 0, width: clamped, height: 44)
        } else {
            let textEnd = splitAcrossFold ? bounds.maxX - 2 : (division?.minX ?? start) - 8
            identityWidth = max(0, textEnd - identityStart)
            identityX = identityStart
            identitySurface.frame = CGRect(x: identityX, y: 0,
                width: min(division != nil ? identityWidth : 440, identityWidth), height: 44)
        }
        identitySurface.layoutIfNeeded(); details.frame = identitySurface.contentView.bounds
        actionsSurface.isHidden = visible.isEmpty
        actionsSurface.frame = CGRect(x: rtl ? 2 : start - 2, y: actionRowOffset, width: surfaceWidth, height: 44)
        actionsSurface.layoutIfNeeded()
        layoutIdentity(
            textX: (privacyIcon.isHidden || rtl) ? 12 : 36,
            rightInset: (privacyIcon.isHidden || !rtl) ? 12 : 36,
            iconX: rtl ? max(14, details.bounds.width - 32) : 14,
            chevronX: nil
        )
        let orderedVisible = rtl ? Array(visible.reversed()) : visible
        for (index, button) in orderedVisible.enumerated() {
            button.frame = actionsSurface.contentView.convert(CGRect(x: start + CGFloat(index) * 44,
                y: actionRowOffset, width: 44, height: 44), from: self)
        }
        for badge in [assistantBadge, switcherBadge, participantsBadge, chatBadge, missedBadge] {
            let width = min(22, max(14, ceil(badge.intrinsicContentSize.width) + 6))
            badge.frame = CGRect(x: rtl ? 5 : 39 - width, y: 6, width: width, height: 14)
        }
    }

    private func layoutPortrait(available: [UIButton], showMinimize: Bool) {
        minimizeSurface.isHidden = true
        actionsSurface.isHidden = true
        identitySurface.isHidden = false
        identitySurface.frame = bounds
        identitySurface.layoutIfNeeded()

        let rtl = effectiveUserInterfaceLayoutDirection == .rightToLeft
        let topHeight: CGFloat = 44
        let leading: CGFloat = showMinimize ? 48 : 8
        let hasStandaloneOverflow = hostedMoreButton == nil
        let topTrailing: CGFloat = 8

        minimize.frame = CGRect(x: rtl ? bounds.width - 48 : 4, y: 1, width: 44, height: 42)
        details.isHidden = false
        details.frame = CGRect(x: rtl ? topTrailing : leading, y: 1,
            width: max(0, bounds.width - leading - topTrailing), height: 42)
        let trailingIconReserve: CGFloat = privacyIcon.isHidden ? 20 : 40
        layoutIdentity(
            textX: rtl ? trailingIconReserve : 4,
            rightInset: rtl ? 4 : trailingIconReserve,
            iconX: rtl ? 18 : max(4, details.bounds.width - 36),
            chevronX: rtl ? 4 : max(4, details.bounds.width - 14)
        )
        rowDivider.frame = CGRect(x: 12, y: topHeight, width: max(0, bounds.width - 24),
            height: 1 / max(1, traitCollection.displayScale))

        // Configure Deck 2 captionless pills.
        let astFill: UIColor? = assistantIsActive ? assistantColor.withAlphaComponent(0.22) : nil
        let astBorder: UIColor? = assistantIsActive ? assistantColor.withAlphaComponent(0.55) : nil
        assistant.setPortraitPill(value: assistantAlertCount > 0 ? assistantBadge.text : nil, fill: astFill, border: astBorder)

        let showSwitcher = available.contains(switcher) && activeMeetingCount > 1
        switcher.setPortraitPill(
            value: "\(activeMeetingCount)",
            fill: UIColor(red: 1, green: 0.60, blue: 0.33, alpha: 0.20),
            border: UIColor(red: 1, green: 0.60, blue: 0.33, alpha: 0.45)
        )
        switcher.configuration?.baseForegroundColor = UIColor(red: 1, green: 0.60, blue: 0.33, alpha: 1)

        participants.setPortraitPill(value: participantsBadge.isHidden ? nil : participantsBadge.text)
        conversation.setPortraitPill(
            value: chatBadge.isHidden ? nil : chatBadge.text,
            badgeStyle: !chatBadge.isHidden
        )

        transcript.boundedSymbolSide = 16
        transcriptPill.isHidden = !available.contains(transcript)

        // Mount hostedViewButton & hostedMoreButton into identitySurface.contentView when provided.
        if let hostedViewButton, hostedViewButton.superview !== identitySurface.contentView {
            identitySurface.contentView.addSubview(hostedViewButton)
        }
        if let hostedMoreButton, hostedMoreButton.superview !== identitySurface.contentView {
            identitySurface.contentView.addSubview(hostedMoreButton)
        }

        // Priority allocation for Deck 2: reserve More trailing-first so it never clips off-screen.
        let deckY = topHeight + 1
        let deckHeight = max(44, bounds.height - deckY - 1)
        let pillH: CGFloat = min(32, max(26, deckHeight - 10))
        let pillY = floor(deckY + (deckHeight - pillH) / 2)

        var candidates: [(button: UIButton, width: CGFloat, isTrailing: Bool, priority: Int)] = []

        if let hostedViewButton {
            hostedViewButton.configuration?.title = nil
            (hostedViewButton as? MeetingMenuButton)?.boundedSymbolSide = 17
            candidates.append((hostedViewButton, 44, true, 0))
        }
        if available.contains(transcript) {
            candidates.append((transcript, 38, false, 1))
        }
        if available.contains(conversation) {
            candidates.append((conversation, conversation.fittingPillWidth(), false, 2))
        }
        if available.contains(participants) {
            candidates.append((participants, participants.fittingPillWidth(), false, 3))
        }
        if available.contains(assistant) {
            candidates.append((assistant, assistant.fittingPillWidth(), false, 4))
        }
        if showSwitcher {
            candidates.append((switcher, max(46, switcher.fittingPillWidth()), false, 5))
        }

        let leadingCandidates = candidates.filter { !$0.isTrailing }
        let trailingCandidatesWidth = candidates.filter { $0.isTrailing }.reduce(CGFloat(0)) { $0 + $1.width }
        let moreWidth: CGFloat = 44
        let comfortableLeadingWidth = leadingCandidates.enumerated().reduce(CGFloat(0)) { sum, pair in
            sum + pair.element.width + (pair.offset > 0 ? 6 : 0)
        }
        let hasHostedMore = hostedMoreButton != nil
        let comfortableTrailingTotal = (hasHostedMore ? moreWidth : 0) + trailingCandidatesWidth
        let comfortableRequired = 10 + comfortableLeadingWidth +
            ((!leadingCandidates.isEmpty && comfortableTrailingTotal > 0) ? 6 : 0) +
            comfortableTrailingTotal + (hasHostedMore ? 7 : 10)
        let comfortable = comfortableRequired <= bounds.width
        let sideInset: CGFloat = comfortable ? 10 : 6
        let trailingButtonInset: CGFloat = comfortable ? 7 : 4
        let gap: CGFloat = comfortable ? 6 : 4
        let innerWidth = max(0, bounds.width - sideInset - trailingButtonInset)

        let totalCandidateWidth = leadingCandidates.enumerated().reduce(CGFloat(0)) { sum, pair in
            sum + pair.element.width + (pair.offset > 0 ? gap : 0)
        } + trailingCandidatesWidth + ((!leadingCandidates.isEmpty && trailingCandidatesWidth > 0) ? gap : 0)
        let needsStandaloneOverflow = hostedMoreButton == nil && hasStandaloneOverflow && totalCandidateWidth > innerWidth
        let trailingMore: UIButton? = hostedMoreButton ?? (needsStandaloneOverflow ? overflow : nil)
        if let hostedMoreButton {
            hostedMoreButton.isHidden = false
            hostedMoreButton.configuration?.title = nil
            (hostedMoreButton as? MeetingMenuButton)?.boundedSymbolSide = 17
        }
        overflow.isHidden = !needsStandaloneOverflow

        let hasTrailingMore = trailingMore != nil
        var remaining = max(0, innerWidth - (hasTrailingMore ? moreWidth : 0))
        var fitted = Set<ObjectIdentifier>()
        var fittedLeadingCount = 0
        var hasTrailingGroup = hasTrailingMore
        for entry in candidates.sorted(by: { $0.priority < $1.priority }) {
            let needed: CGFloat
            if entry.isTrailing {
                needed = entry.width
            } else if fittedLeadingCount == 0 {
                needed = entry.width + (hasTrailingGroup ? gap : 0)
            } else {
                needed = entry.width + gap
            }
            if needed <= remaining {
                fitted.insert(ObjectIdentifier(entry.button))
                remaining -= needed
                if entry.isTrailing { hasTrailingGroup = true } else { fittedLeadingCount += 1 }
            }
        }

        let leadingOrder: [UIButton] = [assistant, switcher, participants, conversation, transcript]
        let visibleLeading = leadingOrder.filter { fitted.contains(ObjectIdentifier($0)) }
        let showHostedView = hostedViewButton.map { fitted.contains(ObjectIdentifier($0)) } ?? false

        for button in actions {
            button.isHidden = !fitted.contains(ObjectIdentifier(button))
        }
        hostedViewButton?.isHidden = !showHostedView

        let overflowed = available.filter { button in
            if button === layoutButton || button === previous || button === automatic || button === nextStream || button === pin || button === focus || button === missed {
                return false
            }
            if button === switcher && !showSwitcher { return false }
            return button.isHidden
        }
        let overflowIDs = overflowed.map(ObjectIdentifier.init)
        if portraitOverflowCache != overflowIDs {
            portraitOverflowCache = overflowIDs
            onPortraitOverflowChanged?(overflowed)
        }
        if hostedMoreButton == nil {
            overflow.isHidden = overflowed.isEmpty
            if !overflowed.isEmpty { updateOverflow(overflowed) }
        }

        // Lay out leading pills from leading edge.
        var cursorX: CGFloat = rtl ? (bounds.width - sideInset) : sideInset
        for entry in visibleLeading {
            let w = candidates.first(where: { $0.button === entry })?.width ?? 38
            let x = rtl ? cursorX - w : cursorX
            entry.frame = CGRect(x: x, y: deckY, width: w, height: deckHeight)
            if entry === transcript {
                let pillFrame = CGRect(x: 0, y: floor((deckHeight - pillH) / 2), width: w, height: pillH)
                transcriptPill.frame = pillFrame
                transcriptPill.layer.cornerRadius = pillH / 2
                transcript.sendSubviewToBack(transcriptPill)
                transcriptDot.frame = CGRect(x: rtl ? 5 : w - 11, y: pillFrame.minY + 4, width: 6, height: 6)
            }
            cursorX = rtl ? (x - gap) : (x + w + gap)
        }

        // Lay out pinned trailing buttons ([hostedViewButton] + [hostedMoreButton]).
        // Each button has a full 44x44 touch target; their 38x32 visual pills sit centered inside,
        // yielding a crisp 6pt visual gap between View and More with zero frame overlap.
        if let trailingMore, !trailingMore.isHidden {
            let moreX = rtl ? trailingButtonInset : bounds.width - trailingButtonInset - moreWidth
            trailingMore.frame = CGRect(x: moreX, y: deckY, width: moreWidth, height: deckHeight)
            hostedMorePill.isHidden = hostedMoreButton == nil
            hostedMorePill.frame = CGRect(x: moreX + 3, y: pillY, width: moreWidth - 6, height: pillH)
            hostedMorePill.layer.cornerRadius = pillH / 2
            identitySurface.contentView.insertSubview(hostedMorePill, belowSubview: trailingMore)
        } else {
            hostedMorePill.isHidden = true
        }
        if let hostedViewButton, showHostedView {
            let viewW: CGFloat = 44
            let viewX = rtl ? (trailingButtonInset + moreWidth) : (bounds.width - trailingButtonInset - moreWidth - viewW)
            hostedViewButton.frame = CGRect(x: viewX, y: deckY, width: viewW, height: deckHeight)
            hostedViewPill.isHidden = false
            hostedViewPill.frame = CGRect(x: viewX + 3, y: pillY, width: viewW - 6, height: pillH)
            hostedViewPill.layer.cornerRadius = pillH / 2
            identitySurface.contentView.insertSubview(hostedViewPill, belowSubview: hostedViewButton)
        } else {
            hostedViewPill.isHidden = true
        }

        let extraTrailing: [UIView] = [hostedViewButton, trailingMore].compactMap { $0 }.filter { !$0.isHidden }
        accessibilityElements = ([minimize, details] + visibleLeading + extraTrailing).filter { !$0.isHidden }
    }

    private func layoutIdentity(textX: CGFloat, rightInset: CGFloat, iconX: CGFloat, chevronX: CGFloat?) {
        let textWidth = max(0, details.bounds.width - textX - rightInset)
        let twoLines = !speakerIndicator.isHidden || !secondaryLabel.isHidden
        sourceLabel.font = UIFontMetrics(forTextStyle: .callout).scaledFont(for: .systemFont(ofSize: 14, weight: .semibold), maximumPointSize: 19)
        sourceLabel.frame = CGRect(x: textX, y: twoLines ? 2 : 7, width: textWidth, height: twoLines ? 19 : 28)
        privacyIcon.frame = CGRect(x: iconX, y: chevronX == nil ? 13 : 12, width: 18, height: 18)
        if let chevronX {
            chevronIcon.frame = CGRect(x: chevronX, y: 14, width: 10, height: 14)
        }
        speakerIndicator.frame = CGRect(x: textX, y: 21, width: textWidth, height: 18)
        secondaryLabel.frame = speakerIndicator.frame
        if !secondaryLabel.isHidden && !speakerIndicator.isHidden {
            // Sharing identity persists while another person speaks. Both roles
            // share the existing subtitle row without changing the media canvas.
            let speakerWidth = min(speakerIndicator.intrinsicContentSize.width, textWidth * 0.42)
            let gap = min(8, textWidth)
            let presenterWidth = max(0, textWidth - speakerWidth - gap)
            let rtl = effectiveUserInterfaceLayoutDirection == .rightToLeft
            secondaryLabel.frame = CGRect(x: rtl ? textX + speakerWidth + gap : textX, y: 21,
                width: presenterWidth, height: 18)
            speakerIndicator.frame = CGRect(x: rtl ? textX : textX + presenterWidth + gap, y: 21,
                width: speakerWidth, height: 18)
        }
    }
    private func updateOverflow(_ buttons: [UIButton]) {
        let items = buttons.map { button in
            OverflowItem(button: ObjectIdentifier(button),
                title: [button.accessibilityLabel ?? button.configuration?.title, button.accessibilityValue]
                    .compactMap { $0 }.joined(separator: ", "),
                enabled: button.isEnabled, menu: button.menu.map(ObjectIdentifier.init))
        }
        guard overflowItems != items else { return }
        overflowItems = items
        overflow.menu = UIMenu(children: zip(buttons, items).map { button, item -> UIMenuElement in
            if let menu = button.menu, button.showsMenuAsPrimaryAction {
                return UIMenu(title: item.title, image: button.configuration?.image, children: menu.children)
            }
            return UIAction(title: item.title, image: button.configuration?.image,
                attributes: item.enabled ? [] : .disabled) { [weak button] _ in
                button?.sendActions(for: .touchUpInside)
            }
        })
    }
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        let hit = super.hitTest(point, with: event)
        return hit === self ? nil : hit
    }
}

/// Zoom tools are discoverable after an interaction, without covering content indefinitely.
@MainActor
final class TransientCallControls {
    private weak var view: UIView?
    private let delay: TimeInterval
    private var timer: Timer?
    private var observer: NSObjectProtocol?
    private var available = false
    private var suppressed = false
    private var interacting = false
    private var revealed = false
    init(view: UIView, delay: TimeInterval = 3) {
        self.view = view; self.delay = delay
        view.alpha = 0; view.isUserInteractionEnabled = false; view.accessibilityElementsHidden = true
        observer = NotificationCenter.default.addObserver(forName: UIAccessibility.voiceOverStatusDidChangeNotification,
            object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in self?.activity() }
            }
    }
    func setAvailable(_ value: Bool) {
        guard available != value else { return }
        available = value
        if value { activity() } else { invalidate(); revealed = false; render() }
    }
    func setSuppressed(_ value: Bool) {
        guard suppressed != value else { return }
        suppressed = value
        if value { invalidate(); render() } else { activity() }
    }
    func activity() {
        invalidate()
        guard available, !suppressed else { return }
        revealed = true; render()
        guard !interacting, !UIAccessibility.isVoiceOverRunning else { return }
        timer = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.revealed = false; self.render()
            }
        }
    }
    func beginInteraction() { interacting = true; activity() }
    func endInteraction() { interacting = false; activity() }
    private func render() {
        guard let view else { return }
        let visible = available && !suppressed && revealed
        view.isUserInteractionEnabled = visible
        view.accessibilityElementsHidden = !visible
        UIView.animate(withDuration: UIAccessibility.isReduceMotionEnabled ? 0 : 0.2,
                       delay: 0, options: [.beginFromCurrentState, .allowUserInteraction]) { view.alpha = visible ? 1 : 0 }
    }
    private func invalidate() { timer?.invalidate(); timer = nil }
    deinit { timer?.invalidate(); if let observer { NotificationCenter.default.removeObserver(observer) } }
}

/// Empty areas pass through to the SDK; visible media and controls own their touches.
final class CallChromeSurface: UIView {
    var onLayout: (() -> Void)?
    override func layoutSubviews() { super.layoutSubviews(); onLayout?() }
    override func safeAreaInsetsDidChange() { super.safeAreaInsetsDidChange(); setNeedsLayout() }
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        let hit = super.hitTest(point, with: event)
        return hit === self ? nil : hit
    }
}

/// Provider tiles use the same unobstructed stage as the controls above them.
@MainActor
enum CallStageLayout {
    final class Record: NSObject {
        let owner: UUID
        var rect: CGRect
        var hidden: Bool
        var toggleControls: () -> Void
        init(owner: UUID, rect: CGRect, hidden: Bool, toggle: @escaping () -> Void) {
            self.owner = owner; self.rect = rect; self.hidden = hidden; toggleControls = toggle
        }
    }
    private static let records = NSMapTable<UIWindow, Record>(keyOptions: .weakMemory, valueOptions: .strongMemory)
    private static let tiles = NSHashTable<StreamViewport>.weakObjects()
    static func register(_ tile: StreamViewport) { tiles.add(tile) }
    static func record(for window: UIWindow?) -> Record? { window.flatMap { records.object(forKey: $0) } }
    static func update(window: UIWindow, owner: UUID, rect: CGRect, hidden: Bool, toggle: @escaping () -> Void) {
        let previous = records.object(forKey: window)
        guard previous?.owner != owner || previous?.rect != rect || previous?.hidden != hidden else { return }
        records.setObject(Record(owner: owner, rect: rect, hidden: hidden, toggle: toggle), forKey: window)
        tiles.allObjects.filter { $0.window === window }.forEach { $0.setNeedsLayout() }
    }
    static func remove(window: UIWindow?, owner: UUID) {
        guard let window, records.object(forKey: window)?.owner == owner else { return }
        records.removeObject(forKey: window)
        tiles.allObjects.filter { $0.window === window }.forEach { $0.setNeedsLayout() }
    }
}
