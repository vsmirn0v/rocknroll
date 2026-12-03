import UIKit

/// A persistent content row, rather than a floating badge covering participants.
final class SharedScreenReturnButton: UIButton {
    private let screen = UIImageView(image: UIImage(systemName: "rectangle.on.rectangle"))
    private let name = UILabel()
    private let status = UILabel()
    private let action = UILabel()
    private let chevron = UIImageView(image: UIImage(systemName: "chevron.forward"))
    private let separator = UIView()

    override init(frame: CGRect) {
        super.init(frame: frame)
        accessibilityIdentifier = "call.shared-screen.return"
        accessibilityHint = L("View screen")
        screen.tintColor = .systemTeal
        chevron.tintColor = .systemTeal
        name.textColor = .label
        status.textColor = .secondaryLabel
        action.textColor = .systemTeal
        name.lineBreakMode = .byTruncatingTail
        action.text = L("View screen")
        separator.backgroundColor = .separator
        for item in [screen, name, status, action, chevron, separator] {
            item.isUserInteractionEnabled = false
            item.isAccessibilityElement = false
            addSubview(item)
        }
        updateFonts()
    }
    required init?(coder: NSCoder) { nil }

    func update(presenter: String?) {
        name.text = presenter
        accessibilityLabel = presenter.map { L("%@ is sharing · View", $0) }
        setNeedsLayout()
    }

    private var largeText: Bool { traitCollection.preferredContentSizeCategory.isAccessibilityCategory }

    private func updateFonts() {
        name.font = UIFontMetrics(forTextStyle: .subheadline).scaledFont(for: .systemFont(ofSize: 15), maximumPointSize: 32, compatibleWith: traitCollection)
        status.font = UIFontMetrics(forTextStyle: .caption1).scaledFont(for: .systemFont(ofSize: 12), maximumPointSize: 24, compatibleWith: traitCollection)
        action.font = name.font
        name.numberOfLines = largeText ? 2 : 1
        status.text = L(largeText ? "View screen" : "Sharing screen")
        action.isHidden = largeText
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        updateFonts()
        setNeedsLayout()
        superview?.setNeedsLayout()
    }

    override func sizeThatFits(_ size: CGSize) -> CGSize {
        CGSize(width: size.width, height: max(48,
            ceil(name.font.lineHeight * (largeText ? 2 : 1) + status.font.lineHeight + 18)))
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let rtl = effectiveUserInterfaceLayoutDirection == .rightToLeft
        let compactHeight = bounds.height < sizeThatFits(bounds.size).height - 1
        name.numberOfLines = largeText && !compactHeight ? 2 : 1
        status.isHidden = compactHeight
        func frame(_ rect: CGRect) -> CGRect {
            rtl ? CGRect(x: bounds.width - rect.maxX, y: rect.minY, width: rect.width, height: rect.height) : rect
        }
        let actionWidth = largeText ? 0 : min(ceil(action.intrinsicContentSize.width), bounds.width * 0.4)
        let textX: CGFloat = 38
        let textEnd = max(textX, bounds.width - 26 - (actionWidth > 0 ? actionWidth + 8 : 0))
        let textWidth = max(0, textEnd - textX - 8)
        let nameHeight = min(name.sizeThatFits(CGSize(width: textWidth, height: .greatestFiniteMagnitude)).height,
            name.font.lineHeight * CGFloat(name.numberOfLines))
        let statusHeight = compactHeight ? 0 : status.font.lineHeight
        let top = max(4, (bounds.height - nameHeight - statusHeight - 2) / 2)
        screen.frame = frame(CGRect(x: 8, y: bounds.midY - 11, width: 22, height: 22))
        screen.contentMode = .scaleAspectFit
        name.frame = frame(CGRect(x: textX, y: top, width: textWidth, height: nameHeight))
        status.frame = frame(CGRect(x: textX, y: top + nameHeight + 2, width: textWidth, height: statusHeight))
        name.textAlignment = rtl ? .right : .left
        status.textAlignment = name.textAlignment
        action.frame = frame(CGRect(x: bounds.width - 26 - actionWidth, y: 0, width: actionWidth, height: bounds.height))
        action.textAlignment = rtl ? .left : .right
        chevron.frame = frame(CGRect(x: bounds.width - 22, y: bounds.midY - 7, width: 12, height: 14))
        chevron.contentMode = .scaleAspectFit
        separator.frame = CGRect(x: 0, y: max(0, bounds.height - 0.5), width: bounds.width, height: 0.5)
    }
}
