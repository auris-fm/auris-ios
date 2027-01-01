import UIKit

class TopLevelSettingsCell: ThemeableCell {
    @IBOutlet var settingsImage: UIImageView!
    @IBOutlet var settingsLabel: ThemeableLabel! {
        didSet {
            settingsLabel.font = UIFont.font(ofSize: 16.0, scalingWith: .callout)
            settingsLabel.adjustsFontForContentSizeCategory = true
        }
    }
    @IBOutlet var plusIndicator: UIImageView!

    /// One line under the title, shown only on the disabled Voice Control row
    /// (voice-control-core.md): names why the row does not open. The row is self-sizing
    /// (`UITableView.automaticDimension`), so the height follows the text.
    private lazy var reasonLabel: ThemeableLabel = {
        let label = ThemeableLabel(frame: .zero)
        label.style = .primaryText02
        label.font = UIFont.font(ofSize: 13.0, scalingWith: .footnote)
        label.adjustsFontForContentSizeCategory = true
        label.numberOfLines = 0
        label.isHidden = true
        label.translatesAutoresizingMaskIntoConstraints = false
        return label
    }()

    /// The xib pins `settingsLabel` to the content view's top and bottom. While the reason
    /// line is shown both pins come off and the title→reason block is centred vertically
    /// in the row via `blockGuide`; on the plain row the pins are restored unless a
    /// reason line is shown.
    private var titleLabelBottomPin: NSLayoutConstraint?
    private var titleLabelTopPin: NSLayoutConstraint?
    private var titleToReasonConstraint: NSLayoutConstraint?
    private lazy var blockGuide: UILayoutGuide = {
        let guide = UILayoutGuide()
        return guide
    }()
    private var blockConstraints: [NSLayoutConstraint] = []

    var showsPlusIndicator = false {
        didSet {
            plusIndicator.isHidden = !showsPlusIndicator
            updateSize()
        }
    }

    private var disclosureImageView: TintableImageView?

    private let baseSettingsImageSize: CGFloat = 24
    private let baseDisclosureSize: CGFloat = 32

    var showsDisclosureIndicator = true {
        didSet {
            if showsDisclosureIndicator {
                setupDisclosureImageView()
            } else {
                disclosureImageView = nil
                accessoryView = nil
            }
        }
    }

    override func awakeFromNib() {
        super.awakeFromNib()

        contentView.addSubview(reasonLabel)
        // The disabled row's two-line block: a required 2 pt gap, the reason label does
        // not stretch, and the block (title + reason) is centred vertically in the row by
        // `blockGuide` (title top → reason bottom, midpoint at the content's centre).
        // Without that the 70 pt minimum would leave the slack between the labels
        // (title at the top edge, reason at the bottom edge) instead of around the block.
        contentView.addLayoutGuide(blockGuide)
        titleToReasonConstraint = settingsLabel.bottomAnchor.constraint(equalTo: reasonLabel.topAnchor, constant: -2)
        reasonLabel.setContentHuggingPriority(.required, for: .vertical)
        reasonLabel.setContentCompressionResistancePriority(.required, for: .vertical)
        for constraint in contentView.constraints where constraint.firstItem === settingsLabel {
            if constraint.firstAttribute == .bottom { titleLabelBottomPin = constraint }
            if constraint.firstAttribute == .top { titleLabelTopPin = constraint }
        }
        NSLayoutConstraint.activate([
            reasonLabel.leadingAnchor.constraint(equalTo: settingsLabel.leadingAnchor),
            reasonLabel.trailingAnchor.constraint(lessThanOrEqualTo: contentView.layoutMarginsGuide.trailingAnchor),
        ])
        // The centring constraints activate only while the reason line is shown; the
        // plain one-line row keeps the xib's title→top/bottom pins.
        blockConstraints = [
            blockGuide.topAnchor.constraint(equalTo: settingsLabel.topAnchor),
            blockGuide.bottomAnchor.constraint(equalTo: reasonLabel.bottomAnchor),
            blockGuide.centerYAnchor.constraint(equalTo: contentView.layoutMarginsGuide.centerYAnchor),
            blockGuide.topAnchor.constraint(greaterThanOrEqualTo: contentView.layoutMarginsGuide.topAnchor, constant: 4),
            blockGuide.bottomAnchor.constraint(lessThanOrEqualTo: contentView.layoutMarginsGuide.bottomAnchor, constant: -4),
        ]
        NSLayoutConstraint.activate(blockConstraints)
        blockConstraints.forEach { $0.isActive = false }

        registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { (view: TopLevelSettingsCell, _) in
            view.updateSize()
        }

        setupDisclosureImageView()
        settingsLabel.setContentCompressionResistancePriority(.defaultHigh, for: .vertical)
        updateColor()
        updateSize()
    }

    /// Disabled Voice Control row (voice-control-core.md): one localized line under the title
    /// naming why, no chevron, no selection, tap does nothing (the controller checks
    /// `rowState().isEnabled` too, so this is the row's appearance half).
    func configureVoiceControlDisabled(reason: String) {
        reasonLabel.text = reason
        reasonLabel.isHidden = false
        titleLabelBottomPin?.isActive = false
        titleLabelTopPin?.isActive = false
        titleToReasonConstraint?.isActive = true
        blockConstraints.forEach { $0.isActive = true }
        settingsLabel.style = .primaryText02
        settingsLabel.isEnabled = false
        // The cell is a container (not an accessibility element on its own), so the trait
        // lands on a combined element: VoiceOver reads title + reason as one dimmed row.
        isAccessibilityElement = true
        accessibilityLabel = [settingsLabel.text, reason].compactMap { $0 }.joined(separator: ", ")
        accessibilityTraits = .button.union(.notEnabled)
        showsDisclosureIndicator = false
        selectionStyle = .none
    }

    /// Restores the plain enabled row — cells are reused, so every setup must reverse the
    /// disabled appearance.
    func configureEnabled() {
        reasonLabel.isHidden = true
        reasonLabel.text = nil
        titleToReasonConstraint?.isActive = false
        blockConstraints.forEach { $0.isActive = false }
        titleLabelTopPin?.isActive = true
        titleLabelBottomPin?.isActive = true
        settingsLabel.style = .primaryText01
        settingsLabel.isEnabled = true
        isAccessibilityElement = false
        accessibilityLabel = nil
        accessibilityTraits = accessibilityTraits.subtracting(.notEnabled)
        if showsDisclosureIndicator == false {
            showsDisclosureIndicator = true
        }
        selectionStyle = .default
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        configureEnabled()
    }

    private func setupDisclosureImageView() {
        let imageView = TintableImageView(image: UIImage(named: "chevron"))
        disclosureImageView = imageView

        let metric = UIFontMetrics(forTextStyle: .body)
        let size = max(baseDisclosureSize, metric.scaledValue(for: baseDisclosureSize))
        imageView.frame = CGRect(x: 0, y: 0, width: size, height: size)

        accessoryView = imageView
    }

    private func updateSize() {
        let metric = UIFontMetrics(forTextStyle: .largeTitle)

        let iconSize = max(baseSettingsImageSize, metric.scaledValue(for: baseSettingsImageSize))
        settingsImage.updateSizeConstraints(to: iconSize)

        plusIndicator.updateSizeConstraints(to: plusIndicator.isHidden ? 0 : iconSize)

        let disclosureSize = max(baseDisclosureSize, metric.scaledValue(for: baseDisclosureSize))
        disclosureImageView?.frame.size = CGSize(width: disclosureSize, height: disclosureSize)
    }

    override func handleThemeDidChange() {
        settingsImage.tintColor = ThemeColor.primaryIcon01()
    }
}
