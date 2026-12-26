import Foundation
import UIKit
import PhotosUI
import AccountContext
import SwiftSignalKit
import TelegramCore
import TelegramPresentationData
import Display
import AvatarNode
import LocalizedPeerData

private struct PlusState: Decodable {
    let active: Bool
    let expires: Double
    let frame: String
    let colors: [String]
    let price: Int
    let stars: Int
    let on_sale: Bool
    let buy: String
}

private struct PlusReply: Decodable {
    let message: String?
}

private let plusNamePresets: [(UInt32, UInt32)] = [
    (0xff5f6d, 0xffc371), (0xf857a6, 0xff5858), (0xff512f, 0xdd2476), (0xfc466b, 0x3f5efb),
    (0xb24592, 0xf15f79), (0x8a2be2, 0xff6ec7), (0x7f00ff, 0xe100ff), (0x654ea3, 0xeaafc8),
    (0x4776e6, 0x8e54e9), (0x2193b0, 0x6dd5ed), (0x00c6ff, 0x0072ff), (0x43cea2, 0x185a9d),
    (0x11998e, 0x38ef7d), (0xa8e063, 0x56ab2f), (0xf7971e, 0xffd200), (0xd4af37, 0xfff1a8)
]

/// A name in the subscription's running colours, or plain.
private final class PlusNameLabel: UIView {
    private let label = UILabel()
    private let shimmerLayer = MechagramPlusNameLayer()
    private var colors: (first: UIColor, second: UIColor)?

    init(font: UIFont, color: UIColor) {
        super.init(frame: CGRect())
        self.label.font = font
        self.label.textColor = color
        self.label.textAlignment = .center
        self.label.translatesAutoresizingMaskIntoConstraints = false
        self.addSubview(self.label)
        self.shimmerLayer.isHidden = true
        self.layer.addSublayer(self.shimmerLayer)
        NSLayoutConstraint.activate([
            self.label.topAnchor.constraint(equalTo: self.topAnchor),
            self.label.bottomAnchor.constraint(equalTo: self.bottomAnchor),
            self.label.leadingAnchor.constraint(equalTo: self.leadingAnchor),
            self.label.trailingAnchor.constraint(equalTo: self.trailingAnchor)
        ])
    }

    required init?(coder: NSCoder) {
        preconditionFailure()
    }

    func update(text: String, colors: (first: UIColor, second: UIColor)?) {
        self.label.text = text
        self.colors = colors
        self.setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let size = self.bounds.size
        guard let colors = self.colors, size.width > 0.0, size.height > 0.0 else {
            self.shimmerLayer.isHidden = true
            self.label.alpha = 1.0
            return
        }
        self.label.alpha = 1.0
        let image = UIGraphicsImageRenderer(size: size, format: .preferred()).image { context in
            self.label.layer.render(in: context.cgContext)
        }
        self.label.alpha = 0.0
        self.shimmerLayer.isHidden = false
        self.shimmerLayer.frame = self.bounds
        self.shimmerLayer.update(mask: image.cgImage, size: size, first: colors.first, second: colors.second)
    }
}

private final class PlusGradientButton: UIButton {
    override class var layerClass: AnyClass {
        return CAGradientLayer.self
    }

    func setColors(_ first: UIColor, _ second: UIColor) {
        guard let layer = self.layer as? CAGradientLayer else {
            return
        }
        layer.startPoint = CGPoint(x: 0.0, y: 0.0)
        layer.endPoint = CGPoint(x: 1.0, y: 1.0)
        layer.colors = [first.cgColor, second.cgColor]
    }
}

/// Blue, violet and pink running along the button, with a light passing over them now and then.
private final class PlusRunningButton: UIButton {
    private let colorsLayer = CAGradientLayer()
    private let lightLayer = CAGradientLayer()

    override init(frame: CGRect) {
        super.init(frame: frame)
        self.clipsToBounds = true
        let colors: [UInt32] = [0x4f8bff, 0x8878ff, 0xd96bd0, 0x8878ff, 0x4f8bff, 0x8878ff, 0xd96bd0, 0x8878ff, 0x4f8bff]
        self.colorsLayer.colors = colors.map { UIColor(rgb: $0).cgColor }
        self.colorsLayer.startPoint = CGPoint(x: 0.0, y: 0.5)
        self.colorsLayer.endPoint = CGPoint(x: 1.0, y: 0.5)
        self.layer.insertSublayer(self.colorsLayer, at: 0)
        self.lightLayer.colors = [UIColor(white: 1.0, alpha: 0.0).cgColor, UIColor(white: 1.0, alpha: 0.4).cgColor, UIColor(white: 1.0, alpha: 0.0).cgColor]
        self.lightLayer.startPoint = CGPoint(x: 0.0, y: 0.5)
        self.lightLayer.endPoint = CGPoint(x: 1.0, y: 0.5)
        self.layer.insertSublayer(self.lightLayer, above: self.colorsLayer)
        NotificationCenter.default.addObserver(self, selector: #selector(self.animate), name: UIApplication.willEnterForegroundNotification, object: nil)
    }

    required init?(coder: NSCoder) {
        preconditionFailure()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let size = self.bounds.size
        self.layer.cornerRadius = size.height / 2.0
        let frame = CGRect(x: 0.0, y: 0.0, width: size.width * 4.0, height: size.height)
        if self.colorsLayer.bounds.size != frame.size {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            self.colorsLayer.frame = frame
            self.lightLayer.frame = CGRect(x: -size.width * 0.4, y: 0.0, width: size.width * 0.4, height: size.height)
            CATransaction.commit()
            self.animate()
        }
        if let titleLabel = self.titleLabel {
            self.bringSubviewToFront(titleLabel)
        }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        self.animate()
    }

    @objc private func animate() {
        self.colorsLayer.removeAllAnimations()
        self.lightLayer.removeAllAnimations()
        let width = self.bounds.width
        guard self.window != nil, width > 0.0, !UIAccessibility.isReduceMotionEnabled else {
            return
        }
        let colors = CABasicAnimation(keyPath: "transform.translation.x")
        colors.fromValue = -width * 2.0
        colors.toValue = 0.0
        colors.duration = 8.0
        colors.repeatCount = .infinity
        self.colorsLayer.add(colors, forKey: "run")
        let light = CAKeyframeAnimation(keyPath: "transform.translation.x")
        light.values = [0.0, width * 1.8, width * 1.8]
        light.keyTimes = [0.0, 0.45, 1.0]
        light.duration = 3.5
        light.repeatCount = .infinity
        self.lightLayer.add(light, forKey: "run")
    }

    override var isHighlighted: Bool {
        didSet {
            UIView.animate(withDuration: 0.15, animations: {
                self.transform = self.isHighlighted ? CGAffineTransform(scaleX: 0.97, y: 0.97) : .identity
            })
        }
    }
}

/// The logo swaying among small stars that fly away from it.
private final class PlusHeroView: UIView {
    private let logoView = UIImageView(image: MechagramPlusBadge.hero)
    private let stars = CAEmitterLayer()

    override init(frame: CGRect) {
        super.init(frame: frame)
        self.isUserInteractionEnabled = false
        self.stars.emitterShape = .circle
        self.stars.emitterMode = .outline
        self.stars.emitterCells = ([0x8a6bff, 0xc46bff, 0xff7ad0] as [UInt32]).map { color -> CAEmitterCell in
            let cell = CAEmitterCell()
            cell.contents = PlusHeroView.star(UIColor(rgb: color))?.cgImage
            cell.contentsScale = UIScreenScale
            cell.birthRate = 9.0
            cell.lifetime = 4.0
            cell.lifetimeRange = 1.0
            cell.velocity = 26.0
            cell.velocityRange = 16.0
            cell.emissionRange = .pi * 2.0
            cell.scale = 0.55
            cell.scaleRange = 0.4
            cell.scaleSpeed = -0.08
            cell.alphaSpeed = -0.24
            cell.spinRange = 0.6
            return cell
        }
        self.layer.addSublayer(self.stars)
        self.logoView.contentMode = .scaleAspectFit
        self.addSubview(self.logoView)
        NotificationCenter.default.addObserver(self, selector: #selector(self.animate), name: UIApplication.willEnterForegroundNotification, object: nil)
    }

    required init?(coder: NSCoder) {
        preconditionFailure()
    }

    private static func star(_ color: UIColor) -> UIImage? {
        let side: CGFloat = 14.0
        return UIGraphicsImageRenderer(size: CGSize(width: side, height: side), format: .preferred()).image { _ in
            let center = CGPoint(x: side / 2.0, y: side / 2.0)
            let path = UIBezierPath()
            path.move(to: CGPoint(x: center.x, y: 0.0))
            path.addQuadCurve(to: CGPoint(x: side, y: center.y), controlPoint: center)
            path.addQuadCurve(to: CGPoint(x: center.x, y: side), controlPoint: center)
            path.addQuadCurve(to: CGPoint(x: 0.0, y: center.y), controlPoint: center)
            path.addQuadCurve(to: CGPoint(x: center.x, y: 0.0), controlPoint: center)
            path.close()
            color.setFill()
            path.fill()
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let side: CGFloat = 128.0
        let center = CGPoint(x: self.bounds.midX, y: self.bounds.midY)
        self.logoView.bounds = CGRect(origin: CGPoint(), size: CGSize(width: side, height: side))
        self.logoView.center = center
        self.stars.frame = self.bounds
        self.stars.emitterPosition = center
        self.stars.emitterSize = CGSize(width: side * 0.7, height: side * 0.7)
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        self.animate()
    }

    @objc private func animate() {
        self.logoView.layer.removeAllAnimations()
        let moves = self.window != nil && !UIAccessibility.isReduceMotionEnabled
        self.stars.isHidden = !moves
        guard moves else {
            return
        }
        // Starts with the stars already around the logo.
        self.stars.beginTime = CACurrentMediaTime() - 4.0
        var perspective = CATransform3DIdentity
        perspective.m34 = -1.0 / 500.0
        self.layer.sublayerTransform = perspective
        func sway(_ keyPath: String, _ value: CGFloat, _ duration: Double) {
            let animation = CABasicAnimation(keyPath: keyPath)
            animation.fromValue = -value
            animation.toValue = value
            animation.duration = duration
            animation.autoreverses = true
            animation.repeatCount = .infinity
            animation.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            self.logoView.layer.add(animation, forKey: keyPath)
        }
        sway("transform.rotation.y", 0.42, 2.8)
        sway("transform.rotation.x", 0.12, 3.9)
        sway("transform.translation.y", 3.0, 2.0)
    }
}

/// Fades the list out under the button.
private final class PlusFadeView: UIView {
    override class var layerClass: AnyClass {
        return CAGradientLayer.self
    }

    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        return self.subviews.contains(where: { $0.frame.contains(point) })
    }

    func setColor(_ color: UIColor) {
        guard let layer = self.layer as? CAGradientLayer else {
            return
        }
        layer.colors = [color.withAlphaComponent(0.0).cgColor, color.withAlphaComponent(0.9).cgColor, color.cgColor]
        layer.locations = [0.0, 0.4, 1.0]
    }
}

private func loadPlusState(signedData: String, completion: @escaping (PlusState?) -> Void) {
    bannerRequest(path: "api/plus/me", method: "GET", headers: ["X-Telegram-Init-Data": signedData], body: nil, hostIndex: 0, completion: { data, code in
        completion(code == 200 ? data.flatMap { try? JSONDecoder().decode(PlusState.self, from: $0) } : nil)
    })
}

private func plusExpiration(_ state: PlusState) -> String {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "ru_RU")
    formatter.dateFormat = "d MMMM yyyy"
    return formatter.string(from: Date(timeIntervalSince1970: state.expires))
}

private final class PlusIconView: UIView {
    override class var layerClass: AnyClass {
        return CAGradientLayer.self
    }

    func setColors(_ top: UIColor, _ bottom: UIColor) {
        (self.layer as? CAGradientLayer)?.colors = [top.cgColor, bottom.cgColor]
    }
}

/// One line of the subscription's list: a coloured icon, what it is and what it gives.
private final class PlusPerkRow: UIControl {
    init(theme: PresentationTheme, icon: UIImage?, colors: (UIColor, UIColor), title: String, text: String, isLast: Bool, action: (() -> Void)?) {
        super.init(frame: CGRect())
        let iconBackground = PlusIconView()
        iconBackground.setColors(colors.0, colors.1)
        iconBackground.layer.cornerRadius = 9.0
        iconBackground.layer.cornerCurve = .continuous
        let iconView = UIImageView(image: icon)
        iconView.contentMode = .scaleAspectFit
        iconView.tintColor = .white
        iconView.translatesAutoresizingMaskIntoConstraints = false
        iconBackground.addSubview(iconView)

        let titleLabel = UILabel()
        titleLabel.text = title
        titleLabel.font = Font.regular(17.0)
        titleLabel.textColor = theme.list.itemPrimaryTextColor
        titleLabel.numberOfLines = 0
        let textLabel = UILabel()
        textLabel.text = text
        textLabel.font = Font.regular(15.0)
        textLabel.textColor = theme.list.itemSecondaryTextColor
        textLabel.numberOfLines = 0
        let labels = UIStackView(arrangedSubviews: [titleLabel, textLabel])
        labels.axis = .vertical
        labels.spacing = 2.0

        let content = UIStackView(arrangedSubviews: [iconBackground, labels])
        content.axis = .horizontal
        content.alignment = .center
        content.spacing = 16.0
        content.isUserInteractionEnabled = false
        content.translatesAutoresizingMaskIntoConstraints = false
        self.addSubview(content)
        if action != nil {
            let arrow = UIImageView(image: UIImage(systemName: "chevron.right", withConfiguration: UIImage.SymbolConfiguration(pointSize: 13.0, weight: .semibold)))
            arrow.tintColor = theme.list.disclosureArrowColor
            arrow.setContentHuggingPriority(.required, for: .horizontal)
            arrow.setContentCompressionResistancePriority(.required, for: .horizontal)
            content.addArrangedSubview(arrow)
        }
        NSLayoutConstraint.activate([
            iconBackground.widthAnchor.constraint(equalToConstant: 34.0),
            iconBackground.heightAnchor.constraint(equalToConstant: 34.0),
            iconView.widthAnchor.constraint(equalToConstant: 22.0),
            iconView.heightAnchor.constraint(equalToConstant: 22.0),
            iconView.centerXAnchor.constraint(equalTo: iconBackground.centerXAnchor),
            iconView.centerYAnchor.constraint(equalTo: iconBackground.centerYAnchor),
            content.topAnchor.constraint(equalTo: self.topAnchor, constant: 11.0),
            content.bottomAnchor.constraint(equalTo: self.bottomAnchor, constant: -11.0),
            content.leadingAnchor.constraint(equalTo: self.leadingAnchor, constant: 16.0),
            content.trailingAnchor.constraint(equalTo: self.trailingAnchor, constant: -16.0)
        ])
        if !isLast {
            let separator = UIView()
            separator.backgroundColor = theme.list.itemBlocksSeparatorColor
            separator.isUserInteractionEnabled = false
            separator.translatesAutoresizingMaskIntoConstraints = false
            self.addSubview(separator)
            NSLayoutConstraint.activate([
                separator.leadingAnchor.constraint(equalTo: labels.leadingAnchor),
                separator.trailingAnchor.constraint(equalTo: self.trailingAnchor, constant: -16.0),
                separator.bottomAnchor.constraint(equalTo: self.bottomAnchor),
                separator.heightAnchor.constraint(equalToConstant: UIScreenPixel)
            ])
        }
        self.isAccessibilityElement = true
        self.accessibilityLabel = "\(title). \(text)"
        if let action {
            self.accessibilityTraits = .button
            self.addAction(UIAction(handler: { _ in
                action()
            }), for: .touchUpInside)
        } else {
            self.isUserInteractionEnabled = false
        }
    }

    required init?(coder: NSCoder) {
        preconditionFailure()
    }

    override var isHighlighted: Bool {
        didSet {
            self.alpha = self.isHighlighted ? 0.5 : 1.0
        }
    }
}

/// The subscription's menu, laid out as Telegram Premium's: what it gives, a line each, and the button under the list.
public final class MechagramPlusScreen: UIViewController, UIScrollViewDelegate {
    private let context: AccountContext
    private let theme: PresentationTheme
    private let signInDisposable = MetaDisposable()
    private var signedData: String?
    private var state: PlusState?

    private let stack = UIStackView()
    private let statusLabel = UILabel()
    private let headerLabel = UILabel()
    private let barLabel = UILabel()
    private let planTextLabel = UILabel()
    private let planPriceLabel = UILabel()
    private let buttonPanel = PlusFadeView()
    private let buyButton = PlusRunningButton(type: .custom)

    public static func present(context: AccountContext) {
        MechagramPlus.shared.refresh()
        let navigation = UINavigationController(rootViewController: MechagramPlusScreen(context: context))
        context.sharedContext.applicationBindings.presentNativeController(navigation)
    }

    fileprivate init(context: AccountContext) {
        self.context = context
        self.theme = context.sharedContext.currentPresentationData.with({ $0 }).theme
        super.init(nibName: nil, bundle: nil)
        // The name is in the header; the title is only for the way back.
        self.navigationItem.backButtonTitle = "Назад"
    }

    required init?(coder: NSCoder) {
        preconditionFailure()
    }

    deinit {
        self.signInDisposable.dispose()
    }

    override public func viewDidLoad() {
        super.viewDidLoad()
        self.overrideUserInterfaceStyle = self.theme.overallDarkAppearance ? .dark : .light
        self.view.backgroundColor = self.theme.list.blocksBackgroundColor
        self.navigationItem.leftBarButtonItem = UIBarButtonItem(barButtonSystemItem: .close, target: self, action: #selector(self.closePressed))
        // Comes into the bar once the big title has scrolled away.
        self.barLabel.text = "Mechagram Premium"
        self.barLabel.font = Font.semibold(17.0)
        self.barLabel.textColor = self.theme.list.itemPrimaryTextColor
        self.barLabel.alpha = 0.0
        self.navigationItem.titleView = self.barLabel

        let scrollView = UIScrollView()
        scrollView.alwaysBounceVertical = true
        scrollView.showsVerticalScrollIndicator = false
        scrollView.delegate = self
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        self.view.addSubview(scrollView)
        self.stack.axis = .vertical
        self.stack.spacing = 24.0
        self.stack.translatesAutoresizingMaskIntoConstraints = false
        scrollView.addSubview(self.stack)

        self.buttonPanel.setColor(self.theme.list.blocksBackgroundColor)
        self.buttonPanel.translatesAutoresizingMaskIntoConstraints = false
        self.view.addSubview(self.buttonPanel)
        self.buyButton.titleLabel?.font = Font.semibold(17.0)
        self.buyButton.setTitleColor(.white, for: .normal)
        self.buyButton.setTitle("Примерить украшения", for: .normal)
        self.buyButton.addTarget(self, action: #selector(self.buyPressed), for: .touchUpInside)
        self.buyButton.translatesAutoresizingMaskIntoConstraints = false
        self.buttonPanel.addSubview(self.buyButton)

        NSLayoutConstraint.activate([
            scrollView.topAnchor.constraint(equalTo: self.view.topAnchor),
            scrollView.bottomAnchor.constraint(equalTo: self.view.bottomAnchor),
            scrollView.leadingAnchor.constraint(equalTo: self.view.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: self.view.trailingAnchor),
            self.stack.topAnchor.constraint(equalTo: scrollView.contentLayoutGuide.topAnchor, constant: -16.0),
            self.stack.bottomAnchor.constraint(equalTo: scrollView.contentLayoutGuide.bottomAnchor, constant: -110.0),
            self.stack.leadingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.leadingAnchor, constant: 16.0),
            self.stack.trailingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.trailingAnchor, constant: -16.0),
            self.stack.widthAnchor.constraint(equalTo: scrollView.frameLayoutGuide.widthAnchor, constant: -32.0),
            self.buttonPanel.leadingAnchor.constraint(equalTo: self.view.leadingAnchor),
            self.buttonPanel.trailingAnchor.constraint(equalTo: self.view.trailingAnchor),
            self.buttonPanel.bottomAnchor.constraint(equalTo: self.view.bottomAnchor),
            self.buyButton.topAnchor.constraint(equalTo: self.buttonPanel.topAnchor, constant: 28.0),
            self.buyButton.leadingAnchor.constraint(equalTo: self.buttonPanel.leadingAnchor, constant: 28.0),
            self.buyButton.trailingAnchor.constraint(equalTo: self.buttonPanel.trailingAnchor, constant: -28.0),
            self.buyButton.heightAnchor.constraint(equalToConstant: 52.0),
            self.buyButton.bottomAnchor.constraint(equalTo: self.buttonPanel.safeAreaLayoutGuide.bottomAnchor, constant: -12.0)
        ])
        self.buildHeader()
        self.buildPlan()
        self.buildPerks()

        NotificationCenter.default.addObserver(self, selector: #selector(self.load), name: UIApplication.didBecomeActiveNotification, object: nil)
        self.signInDisposable.set(mechagramSignIn(context: self.context).startStrict(next: { [weak self] data in
            guard let self else {
                return
            }
            guard let data else {
                self.setStatus("Не удалось войти. Откройте экран ещё раз.")
                return
            }
            self.signedData = data
            self.load()
        }))
    }

    public func scrollViewDidScroll(_ scrollView: UIScrollView) {
        let hidden = self.headerLabel.convert(self.headerLabel.bounds, to: self.view).maxY - self.view.safeAreaInsets.top
        self.barLabel.alpha = max(0.0, min(1.0, 1.0 - hidden / 24.0))
    }

    private func buildHeader() {
        let heroView = PlusHeroView()
        heroView.heightAnchor.constraint(equalToConstant: 176.0).isActive = true
        self.headerLabel.text = "Mechagram Premium"
        self.headerLabel.font = Font.bold(28.0)
        self.headerLabel.textColor = self.theme.list.itemPrimaryTextColor
        self.headerLabel.textAlignment = .center
        self.headerLabel.adjustsFontSizeToFitWidth = true
        self.headerLabel.minimumScaleFactor = 0.7
        self.statusLabel.textColor = self.theme.list.itemPrimaryTextColor
        self.statusLabel.textAlignment = .center
        self.statusLabel.numberOfLines = 0
        self.setStatus("**Выделите свой профиль** и получайте **звёзды каждый день** с подпиской **Mechagram Premium**.")
        let header = UIStackView(arrangedSubviews: [heroView, self.headerLabel, self.statusLabel])
        header.axis = .vertical
        header.spacing = 10.0
        header.isLayoutMarginsRelativeArrangement = true
        header.directionalLayoutMargins = NSDirectionalEdgeInsets(top: 0.0, leading: 12.0, bottom: 0.0, trailing: 12.0)
        self.stack.addArrangedSubview(header)
    }

    /// Parts between two pairs of asterisks are bold.
    private func setStatus(_ text: String) {
        let result = NSMutableAttributedString()
        for (index, part) in text.components(separatedBy: "**").enumerated() {
            result.append(NSAttributedString(string: part, attributes: [.font: index % 2 == 1 ? Font.semibold(17.0) : Font.regular(17.0)]))
        }
        self.statusLabel.attributedText = result
    }

    private func buildPlan() {
        let checkView = UIImageView(image: UIImage(systemName: "checkmark.circle.fill", withConfiguration: UIImage.SymbolConfiguration(pointSize: 22.0, weight: .regular)))
        checkView.tintColor = UIColor(rgb: 0x3e8bff)
        checkView.setContentHuggingPriority(.required, for: .horizontal)
        checkView.setContentCompressionResistancePriority(.required, for: .horizontal)
        let titleLabel = UILabel()
        titleLabel.text = "На месяц"
        titleLabel.font = Font.regular(17.0)
        titleLabel.textColor = self.theme.list.itemPrimaryTextColor
        self.planTextLabel.font = Font.regular(14.0)
        self.planTextLabel.textColor = self.theme.list.itemSecondaryTextColor
        let labels = UIStackView(arrangedSubviews: [titleLabel, self.planTextLabel])
        labels.axis = .vertical
        labels.spacing = 1.0
        self.planPriceLabel.font = Font.regular(17.0)
        self.planPriceLabel.textColor = self.theme.list.itemSecondaryTextColor
        self.planPriceLabel.setContentHuggingPriority(.required, for: .horizontal)
        self.planPriceLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        self.updatePlan(price: 199)

        let plan = UIStackView(arrangedSubviews: [checkView, labels, self.planPriceLabel])
        plan.axis = .horizontal
        plan.alignment = .center
        plan.spacing = 18.0
        plan.isLayoutMarginsRelativeArrangement = true
        plan.directionalLayoutMargins = NSDirectionalEdgeInsets(top: 14.0, leading: 18.0, bottom: 14.0, trailing: 18.0)
        plan.backgroundColor = self.theme.list.itemBlocksBackgroundColor
        plan.layer.cornerRadius = 26.0
        plan.layer.cornerCurve = .continuous
        self.stack.addArrangedSubview(plan)
    }

    private func updatePlan(price: Int) {
        self.planTextLabel.text = "30 дней • \(price) ₽"
        self.planPriceLabel.text = "\(price) ₽/месяц"
    }

    private func buildPerks() {
        let symbols = UIImage.SymbolConfiguration(pointSize: 17.0, weight: .semibold)
        func symbol(_ name: String) -> UIImage? {
            return UIImage(systemName: name, withConfiguration: symbols)
        }
        let header = UILabel()
        header.text = "ПРЕИМУЩЕСТВА ПОДПИСКИ"
        header.font = Font.regular(13.0)
        header.textColor = self.theme.list.freeTextColor
        let headerBox = UIStackView(arrangedSubviews: [header])
        headerBox.isLayoutMarginsRelativeArrangement = true
        headerBox.directionalLayoutMargins = NSDirectionalEdgeInsets(top: 0.0, leading: 16.0, bottom: 0.0, trailing: 16.0)
        self.stack.addArrangedSubview(headerBox)
        self.stack.setCustomSpacing(8.0, after: headerBox)
        let rows = UIStackView()
        rows.axis = .vertical
        rows.backgroundColor = self.theme.list.itemBlocksBackgroundColor
        rows.layer.cornerRadius = 26.0
        rows.layer.cornerCurve = .continuous
        rows.clipsToBounds = true
        func add(_ icon: UIImage?, _ colors: (UInt32, UInt32), _ title: String, _ text: String, isLast: Bool = false, action: (() -> Void)?) {
            rows.addArrangedSubview(PlusPerkRow(theme: self.theme, icon: icon, colors: (UIColor(rgb: colors.0), UIColor(rgb: colors.1)), title: title, text: text, isLast: isLast, action: action))
        }
        add(symbol("person.crop.circle"), (0xff9a3d, 0xef6922), "Рамка аватарки", "Живые рамки вокруг фото: их видно в чатах и в профиле.", action: { [weak self] in
            self?.openStyle(.frames)
        })
        add(symbol("paintbrush.fill"), (0xff7a5c, 0xe54937), "Цвет ника", "Переливающийся ник: готовые цвета или свои.", action: { [weak self] in
            self?.openStyle(.colors)
        })
        add(symbol("play.circle.fill"), (0xf0628f, 0xdb374b), "Анимированная аватарка", "Поставьте на аватарку GIF или видео.", action: { [weak self] in
            self?.openStyle(.profile)
        })
        add(symbol("photo.fill"), (0xe070c8, 0xbc4395), "Баннер профиля", "Своя картинка в шапке профиля.", action: { [weak self] in
            self?.openStyle(.profile)
        })
        add(symbol("checkmark.seal.fill"), (0xbb7bff, 0x9b4fed), "Значок у ника", "Логотип Mechagram рядом с именем.", action: nil)
        add(symbol("gift.fill"), (0x8f93ff, 0x676bff), "50 звёзд каждый день", "Приходят на баланс сами, пока действует подписка.", action: nil)
        add(UIImage(bundleImageName: "Premium/PremiumStar")?.withRenderingMode(.alwaysTemplate), (0x4fb4ff, 0x0088ff), "Обычный Premium", "Все возможности Premium уже входят в подписку.", isLast: true, action: { [weak self] in
            self?.openPremium()
        })
        self.stack.addArrangedSubview(rows)

        let footer = UILabel()
        footer.text = "Украшения видны тем, у кого новая версия приложения."
        footer.font = Font.regular(13.0)
        footer.textColor = self.theme.list.freeTextColor
        footer.textAlignment = .center
        footer.numberOfLines = 0
        self.stack.addArrangedSubview(footer)
    }

    private func openStyle(_ section: MechagramStyleScreen.Section) {
        self.navigationController?.pushViewController(MechagramStyleScreen(context: self.context, isRoot: false, section: section), animated: true)
    }

    private func openPremium() {
        let context = self.context
        self.dismiss(animated: true, completion: {
            guard let navigationController = context.sharedContext.mainWindow?.viewController as? NavigationController else {
                return
            }
            navigationController.pushViewController(context.sharedContext.makePremiumIntroController(context: context, source: .settings, forceDark: false, dismissed: nil))
        })
    }

    @objc private func closePressed() {
        self.dismiss(animated: true, completion: nil)
    }

    @objc private func load() {
        guard let signedData = self.signedData else {
            return
        }
        loadPlusState(signedData: signedData, completion: { [weak self] state in
            guard let self else {
                return
            }
            if let state {
                self.state = state
                self.updateState(state)
            } else if self.state == nil {
                self.setStatus("Нет связи. Откройте экран ещё раз.")
            }
        })
    }

    private func updateState(_ state: PlusState) {
        self.updatePlan(price: state.price)
        if state.active {
            self.setStatus("Подписка действует до **\(plusExpiration(state))**.")
        } else if !state.on_sale {
            self.setStatus("**Подписка скоро появится в продаже.** Украшения уже можно примерить.")
        } else {
            self.setStatus("**Выделите свой профиль** и получайте **звёзды каждый день** с подпиской **Mechagram Premium**.")
        }
        let title: String
        if !state.on_sale {
            title = state.active ? "Настроить оформление" : "Примерить украшения"
        } else {
            title = state.active ? "Продлить за \(state.price) ₽" : "Подключить за \(state.price) ₽ в месяц"
        }
        self.buyButton.setTitle(title, for: .normal)
    }

    @objc private func buyPressed() {
        guard let state = self.state, state.on_sale else {
            self.openStyle(.frames)
            return
        }
        let context = self.context
        self.dismiss(animated: true, completion: {
            context.sharedContext.applicationBindings.openUrl(state.buy)
        })
    }
}

/// How the subscriber looks: the avatar's frame, the name's colours, the banner and an animated avatar.
public final class MechagramStyleScreen: UIViewController {
    enum Section {
        case frames
        case colors
        case profile
    }

    private let isRoot: Bool
    /// The part to show first; nil once shown.
    private var initialSection: Section?
    private var sectionViews: [Section: UIView] = [:]
    private let scrollView = UIScrollView()
    private let context: AccountContext
    private let theme: PresentationTheme
    private let signInDisposable = MetaDisposable()
    private let peerDisposable = MetaDisposable()

    private var peer: EnginePeer?
    private var signedData: String?
    private var state: PlusState?
    private var frameId = ""
    private var colors: (first: UIColor, second: UIColor)?

    private let stack = UIStackView()
    private let avatarNode = AvatarNode(font: avatarPlaceholderFont(size: 42.0))
    private let nameLabel: PlusNameLabel
    private let statusLabel = UILabel()
    private let buyButton = PlusGradientButton(type: .custom)
    private var frameCells: [(id: String, node: AvatarNode, view: UIView)] = []
    private var colorCells: [(colors: (UInt32, UInt32)?, view: UIView)] = []
    private let startWell = UIColorWell()
    private let endWell = UIColorWell()

    public static func present(context: AccountContext) {
        MechagramPlus.shared.refresh()
        let navigation = UINavigationController(rootViewController: MechagramStyleScreen(context: context, isRoot: true, section: nil))
        context.sharedContext.applicationBindings.presentNativeController(navigation)
    }

    init(context: AccountContext, isRoot: Bool, section: Section?) {
        self.context = context
        self.isRoot = isRoot
        self.initialSection = section
        self.theme = context.sharedContext.currentPresentationData.with({ $0 }).theme
        self.nameLabel = PlusNameLabel(font: Font.bold(26.0), color: self.theme.list.itemPrimaryTextColor)
        super.init(nibName: nil, bundle: nil)
        self.title = "Оформление"
    }

    required init?(coder: NSCoder) {
        preconditionFailure()
    }

    deinit {
        self.signInDisposable.dispose()
        self.peerDisposable.dispose()
    }

    override public func viewDidLoad() {
        super.viewDidLoad()
        self.overrideUserInterfaceStyle = self.theme.overallDarkAppearance ? .dark : .light
        self.view.backgroundColor = self.theme.list.blocksBackgroundColor
        if self.isRoot {
            self.navigationItem.leftBarButtonItem = UIBarButtonItem(title: "Закрыть", style: .plain, target: self, action: #selector(self.closePressed))
        }

        let scrollView = self.scrollView
        scrollView.alwaysBounceVertical = true
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        self.view.addSubview(scrollView)
        self.stack.axis = .vertical
        self.stack.spacing = 12.0
        self.stack.translatesAutoresizingMaskIntoConstraints = false
        scrollView.addSubview(self.stack)
        NSLayoutConstraint.activate([
            scrollView.topAnchor.constraint(equalTo: self.view.topAnchor),
            scrollView.bottomAnchor.constraint(equalTo: self.view.bottomAnchor),
            scrollView.leadingAnchor.constraint(equalTo: self.view.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: self.view.trailingAnchor),
            self.stack.topAnchor.constraint(equalTo: scrollView.contentLayoutGuide.topAnchor, constant: 24.0),
            self.stack.bottomAnchor.constraint(equalTo: scrollView.contentLayoutGuide.bottomAnchor, constant: -32.0),
            self.stack.leadingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.leadingAnchor, constant: 16.0),
            self.stack.trailingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.trailingAnchor, constant: -16.0),
            self.stack.widthAnchor.constraint(equalTo: scrollView.frameLayoutGuide.widthAnchor, constant: -32.0)
        ])

        self.buyButton.setColors(UIColor(rgb: 0x7b2ff7), UIColor(rgb: 0xf107a3))
        self.buyButton.layer.cornerRadius = 25.0
        self.buyButton.titleLabel?.font = Font.semibold(17.0)
        self.buyButton.setTitleColor(.white, for: .normal)
        self.buyButton.setTitle("О Mechagram Premium", for: .normal)
        self.buyButton.isHidden = true
        self.buyButton.heightAnchor.constraint(equalToConstant: 50.0).isActive = true
        self.buyButton.addTarget(self, action: #selector(self.buyPressed), for: .touchUpInside)

        let own = MechagramPlus.shared.decoration(peerId: self.context.account.peerId)
        self.frameId = own?.frameId ?? ""
        if let first = own?.firstColor, let second = own?.secondColor {
            self.colors = (first, second)
        }
        self.buildHeader()
        self.buildFrames()
        self.buildColors()
        self.buildMore()
        self.updateSelection()
        NotificationCenter.default.addObserver(self, selector: #selector(self.listDidChange), name: mechagramPlusChanged, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(self.load), name: UIApplication.didBecomeActiveNotification, object: nil)

        self.peerDisposable.set((self.context.engine.data.get(TelegramEngine.EngineData.Item.Peer.Peer(id: self.context.account.peerId))
        |> deliverOnMainQueue).startStrict(next: { [weak self] peer in
            guard let self, let peer else {
                return
            }
            self.peer = peer
            self.updatePeer()
            self.updateSelection()
        }))
        self.signIn()
    }

    override public func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        // Under the bar, whose height is known only in the window.
        guard let section = self.initialSection, self.view.window != nil, self.view.safeAreaInsets.top > 0.0 else {
            return
        }
        self.initialSection = nil
        self.scrollView.layoutIfNeeded()
        if let target = self.sectionViews[section] {
            let inset = self.scrollView.adjustedContentInset
            let offset = target.convert(target.bounds, to: self.scrollView).minY - inset.top - 16.0
            let maxOffset = self.scrollView.contentSize.height + inset.bottom - self.scrollView.bounds.height
            self.scrollView.contentOffset = CGPoint(x: 0.0, y: max(-inset.top, min(offset, maxOffset)))
        }
    }

    @objc private func closePressed() {
        self.dismiss(animated: true, completion: nil)
    }

    @objc private func listDidChange() {
        // The first open may come before the list of frames.
        if self.frameCells.count <= 1 && !MechagramPlus.shared.frames.isEmpty {
            for view in self.stack.arrangedSubviews {
                view.removeFromSuperview()
            }
            self.frameCells = []
            self.colorCells = []
            self.buildHeader()
            self.buildFrames()
            self.buildColors()
            self.buildMore()
            self.updatePeer()
            self.updateSelection()
        }
    }

    // MARK: - Views

    private func card() -> UIView {
        let view = UIView()
        view.backgroundColor = self.theme.list.itemBlocksBackgroundColor
        view.layer.cornerRadius = 22.0
        view.layer.cornerCurve = .continuous
        return view
    }

    private func addSection(_ section: Section, _ title: String, _ content: UIView, inset: CGFloat = 16.0) {
        let label = UILabel()
        label.text = title
        label.font = Font.semibold(17.0)
        label.textColor = self.theme.list.itemPrimaryTextColor
        self.stack.addArrangedSubview(label)
        self.sectionViews[section] = label
        if let previous = self.stack.arrangedSubviews.dropLast().last {
            self.stack.setCustomSpacing(26.0, after: previous)
        }
        let card = self.card()
        content.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(content)
        NSLayoutConstraint.activate([
            content.topAnchor.constraint(equalTo: card.topAnchor, constant: inset),
            content.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -inset),
            content.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: inset),
            content.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -inset)
        ])
        self.stack.addArrangedSubview(card)
    }

    private func buildHeader() {
        let avatarView = UIView()
        self.avatarNode.frame = CGRect(x: 18.0, y: 18.0, width: 100.0, height: 100.0)
        avatarView.addSubview(self.avatarNode.view)
        NSLayoutConstraint.activate([
            avatarView.widthAnchor.constraint(equalToConstant: 136.0),
            avatarView.heightAnchor.constraint(equalToConstant: 136.0)
        ])

        let badgeView = UIImageView(image: MechagramPlusBadge.profile)
        badgeView.setContentHuggingPriority(.required, for: .horizontal)
        badgeView.setContentCompressionResistancePriority(.required, for: .horizontal)
        let nameRow = UIStackView(arrangedSubviews: [self.nameLabel, badgeView])
        nameRow.axis = .horizontal
        nameRow.alignment = .center
        nameRow.spacing = 6.0

        self.statusLabel.font = Font.regular(15.0)
        self.statusLabel.textColor = self.theme.list.itemSecondaryTextColor
        self.statusLabel.textAlignment = .center
        self.statusLabel.numberOfLines = 0
        self.statusLabel.text = "Загрузка…"

        let header = UIStackView(arrangedSubviews: [avatarView, nameRow, self.statusLabel])
        header.axis = .vertical
        header.alignment = .center
        header.spacing = 6.0
        self.stack.addArrangedSubview(header)

        self.stack.addArrangedSubview(self.buyButton)
        self.updateState()
    }

    private func grid(_ views: [UIView], columns: Int, spacing: CGFloat) -> UIStackView {
        let result = UIStackView()
        result.axis = .vertical
        result.spacing = spacing
        var index = 0
        while index < views.count {
            var row = Array(views[index ..< min(index + columns, views.count)])
            while row.count < columns {
                row.append(UIView())
            }
            let rowView = UIStackView(arrangedSubviews: row)
            rowView.axis = .horizontal
            rowView.distribution = .fillEqually
            rowView.alignment = .top
            result.addArrangedSubview(rowView)
            index += columns
        }
        return result
    }

    private func buildFrames() {
        var views: [UIView] = []
        for (id, title) in [("", "Без рамки")] + MechagramPlus.shared.frames.map({ ($0.id, $0.title) }) {
            let cell = UIControl()
            cell.accessibilityLabel = title
            cell.isAccessibilityElement = true
            cell.accessibilityTraits = .button
            let selection = UIView()
            selection.isUserInteractionEnabled = false
            selection.layer.cornerRadius = 18.0
            selection.layer.borderColor = self.theme.list.itemAccentColor.cgColor
            selection.translatesAutoresizingMaskIntoConstraints = false
            let node = AvatarNode(font: avatarPlaceholderFont(size: 21.0))
            node.isUserInteractionEnabled = false
            node.frame = CGRect(x: 12.0, y: 12.0, width: 50.0, height: 50.0)
            node.plusFrameOverride = id
            selection.addSubview(node.view)
            let label = UILabel()
            label.text = title
            label.font = Font.regular(11.0)
            label.textColor = self.theme.list.itemSecondaryTextColor
            label.textAlignment = .center
            label.adjustsFontSizeToFitWidth = true
            label.minimumScaleFactor = 0.8
            label.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(selection)
            cell.addSubview(label)
            NSLayoutConstraint.activate([
                selection.widthAnchor.constraint(equalToConstant: 74.0),
                selection.heightAnchor.constraint(equalToConstant: 74.0),
                selection.topAnchor.constraint(equalTo: cell.topAnchor),
                selection.centerXAnchor.constraint(equalTo: cell.centerXAnchor),
                label.topAnchor.constraint(equalTo: selection.bottomAnchor, constant: 3.0),
                label.leadingAnchor.constraint(equalTo: cell.leadingAnchor),
                label.trailingAnchor.constraint(equalTo: cell.trailingAnchor),
                label.bottomAnchor.constraint(equalTo: cell.bottomAnchor)
            ])
            cell.addAction(UIAction(handler: { [weak self] _ in
                self?.choose(frameId: id)
            }), for: .touchUpInside)
            self.frameCells.append((id, node, selection))
            views.append(cell)
        }
        self.addSection(.frames, "Рамка аватарки", self.grid(views, columns: 4, spacing: 10.0), inset: 10.0)
    }

    private func buildColors() {
        var views: [UIView] = []
        for preset in plusNamePresets {
            let button = PlusGradientButton(type: .custom)
            button.setColors(UIColor(rgb: preset.0), UIColor(rgb: preset.1))
            button.layer.cornerRadius = 16.0
            button.addAction(UIAction(handler: { [weak self] _ in
                self?.choose(colors: (UIColor(rgb: preset.0), UIColor(rgb: preset.1)))
            }), for: .touchUpInside)
            let cell = UIView()
            button.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(button)
            NSLayoutConstraint.activate([
                button.widthAnchor.constraint(equalToConstant: 32.0),
                button.heightAnchor.constraint(equalToConstant: 32.0),
                button.centerXAnchor.constraint(equalTo: cell.centerXAnchor),
                button.topAnchor.constraint(equalTo: cell.topAnchor),
                button.bottomAnchor.constraint(equalTo: cell.bottomAnchor)
            ])
            button.layer.borderColor = self.theme.list.itemPrimaryTextColor.cgColor
            self.colorCells.append((preset, button))
            views.append(cell)
        }

        let customTitle = UILabel()
        customTitle.text = "Свои цвета"
        customTitle.font = Font.regular(16.0)
        customTitle.textColor = self.theme.list.itemPrimaryTextColor
        customTitle.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let arrow = UILabel()
        arrow.text = "→"
        arrow.font = Font.regular(16.0)
        arrow.textColor = self.theme.list.itemSecondaryTextColor
        self.startWell.title = "Начало"
        self.endWell.title = "Конец"
        self.startWell.supportsAlpha = false
        self.endWell.supportsAlpha = false
        self.startWell.selectedColor = self.colors?.first ?? UIColor(rgb: 0x8a2be2)
        self.endWell.selectedColor = self.colors?.second ?? UIColor(rgb: 0xff6ec7)
        let apply = self.textButton("Применить", action: { [weak self] in
            guard let self, let first = self.startWell.selectedColor, let second = self.endWell.selectedColor else {
                return
            }
            self.choose(colors: (first, second))
        })
        let customRow = UIStackView(arrangedSubviews: [customTitle, self.startWell, arrow, self.endWell, apply])
        customRow.axis = .horizontal
        customRow.alignment = .center
        customRow.spacing = 8.0

        let reset = self.textButton("Обычный цвет ника", action: { [weak self] in
            self?.choose(colors: nil)
        })
        reset.contentHorizontalAlignment = .leading

        let content = UIStackView(arrangedSubviews: [self.grid(views, columns: 8, spacing: 12.0), customRow, reset])
        content.axis = .vertical
        content.spacing = 14.0
        self.addSection(.colors, "Цвет ника", content)
    }

    private func textButton(_ title: String, action: @escaping () -> Void) -> UIButton {
        let button = UIButton(type: .system)
        button.setTitle(title, for: .normal)
        button.titleLabel?.font = Font.medium(16.0)
        button.setTitleColor(self.theme.list.itemAccentColor, for: .normal)
        button.setContentHuggingPriority(.required, for: .horizontal)
        button.setContentCompressionResistancePriority(.required, for: .horizontal)
        button.addAction(UIAction(handler: { _ in
            action()
        }), for: .touchUpInside)
        return button
    }

    private func buildMore() {
        let avatarButton = self.textButton("Анимированная аватарка из GIF или видео", action: { [weak self] in
            self?.pickAvatar()
        })
        let bannerButton = self.textButton("Баннер в шапке профиля", action: { [weak self] in
            guard let self, self.checkSubscription() else {
                return
            }
            let context = self.context
            self.dismiss(animated: true, completion: {
                MechagramBannerEditor.present(context: context, channelId: nil)
            })
        })
        for button in [avatarButton, bannerButton] {
            button.contentHorizontalAlignment = .leading
            button.titleLabel?.numberOfLines = 0
        }
        let content = UIStackView(arrangedSubviews: [avatarButton, bannerButton])
        content.axis = .vertical
        content.spacing = 12.0
        self.addSection(.profile, "Аватарка и баннер", content)

        let footer = UILabel()
        footer.font = Font.regular(13.0)
        footer.textColor = self.theme.list.freeTextColor
        footer.text = "Украшения видны тем, у кого новая версия приложения."
        footer.numberOfLines = 0
        self.stack.addArrangedSubview(footer)
    }

    // MARK: - State

    private func updatePeer() {
        guard let peer = self.peer else {
            return
        }
        self.avatarNode.setPeer(context: self.context, theme: self.theme, peer: peer, displayDimensions: CGSize(width: 100.0, height: 100.0))
        for cell in self.frameCells {
            cell.node.setPeer(context: self.context, theme: self.theme, peer: peer, displayDimensions: CGSize(width: 50.0, height: 50.0))
        }
    }

    private func updateSelection() {
        self.avatarNode.plusFrameOverride = self.frameId
        for cell in self.frameCells {
            cell.view.layer.borderWidth = cell.id == self.frameId ? 2.0 : 0.0
        }
        for cell in self.colorCells {
            var isSelected = false
            if let colors = self.colors, let preset = cell.colors {
                isSelected = colors.first.rgb == preset.0 && colors.second.rgb == preset.1
            }
            cell.view.layer.borderWidth = isSelected ? 3.0 : 0.0
        }
        let presentationData = self.context.sharedContext.currentPresentationData.with({ $0 })
        self.nameLabel.update(text: self.peer?.displayTitle(strings: presentationData.strings, displayOrder: presentationData.nameDisplayOrder) ?? " ", colors: self.colors)
    }

    private func updateState() {
        guard let state = self.state else {
            return
        }
        if state.active {
            self.statusLabel.text = "Подписка действует до \(plusExpiration(state))"
        } else {
            self.statusLabel.text = "Это примерка. Чтобы украшения увидели все, нужна подписка."
        }
        self.buyButton.isHidden = state.active
    }

    private func signIn() {
        self.signInDisposable.set(mechagramSignIn(context: self.context).startStrict(next: { [weak self] data in
            guard let self else {
                return
            }
            guard let data else {
                self.statusLabel.text = "Не удалось войти. Откройте экран ещё раз."
                return
            }
            self.signedData = data
            self.load()
        }))
    }

    @objc private func load() {
        guard let signedData = self.signedData else {
            return
        }
        loadPlusState(signedData: signedData, completion: { [weak self] state in
            guard let self else {
                return
            }
            guard let state else {
                if self.state == nil {
                    self.statusLabel.text = "Нет связи. Откройте экран ещё раз."
                }
                return
            }
            let isFirst = self.state == nil
            self.state = state
            if isFirst && state.active {
                self.show(chosen: state)
            }
            self.updateState()
        })
    }

    private func show(chosen state: PlusState) {
        self.frameId = state.frame
        let colors = state.colors.compactMap(mechagramPlusColor)
        self.colors = colors.count == 2 ? (colors[0], colors[1]) : nil
        self.updateSelection()
    }

    private func choose(frameId: String) {
        self.frameId = frameId
        self.updateSelection()
        self.save(["frame": frameId])
    }

    private func choose(colors: (UIColor, UIColor)?) {
        self.colors = colors.map { (first: $0.0, second: $0.1) }
        self.updateSelection()
        var values: [String] = []
        if let colors {
            values = [MechagramStyleScreen.hex(colors.0), MechagramStyleScreen.hex(colors.1)]
        }
        self.save(["colors": values])
    }

    private static func hex(_ color: UIColor) -> String {
        return String(format: "#%06x", color.rgb & 0xffffff)
    }

    /// Without the subscription a choice is only tried on.
    private func save(_ body: [String: Any]) {
        guard let state = self.state, state.active, let signedData = self.signedData, let data = try? JSONSerialization.data(withJSONObject: body, options: []) else {
            return
        }
        bannerRequest(path: "api/plus/set", method: "POST", headers: ["X-Telegram-Init-Data": signedData, "Content-Type": "application/json"], body: data, hostIndex: 0, completion: { [weak self] data, code in
            if code == 200 {
                MechagramPlus.shared.refresh()
            } else if let self {
                let reply = data.flatMap { try? JSONDecoder().decode(PlusReply.self, from: $0) }
                self.show(text: reply?.message ?? "Не сохранилось: нет связи. Попробуйте ещё раз.")
            }
        })
    }

    private func checkSubscription() -> Bool {
        if self.state?.active == true {
            return true
        }
        self.show(text: self.state == nil ? "Подождите, данные ещё загружаются." : "Это доступно с подпиской Mechagram Premium.")
        return false
    }

    @objc private func buyPressed() {
        if self.isRoot {
            self.navigationController?.setViewControllers([MechagramPlusScreen(context: self.context)], animated: true)
        } else {
            self.navigationController?.popViewController(animated: true)
        }
    }

    private func show(text: String) {
        let alert = UIAlertController(title: nil, message: text, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "Ок", style: .default, handler: nil))
        if self.presentedViewController == nil {
            self.present(alert, animated: true, completion: nil)
        }
    }

    // MARK: - Animated avatar

    private func pickAvatar() {
        guard self.checkSubscription() else {
            return
        }
        var configuration = PHPickerConfiguration()
        configuration.filter = .any(of: [.images, .videos])
        configuration.selectionLimit = 1
        configuration.preferredAssetRepresentationMode = .current
        let picker = PHPickerViewController(configuration: configuration)
        picker.delegate = self
        self.present(picker, animated: true, completion: nil)
    }

    private func setAvatar(from provider: NSItemProvider) {
        let gifType = "com.compuserve.gif"
        let isGif = provider.hasItemConformingToTypeIdentifier(gifType)
        guard isGif || provider.hasItemConformingToTypeIdentifier("public.movie") else {
            self.show(text: "Выберите GIF или видео: обычное фото двигаться не будет.")
            return
        }
        self.statusLabel.text = "Готовим аватарку…"
        let context = self.context
        provider.loadFileRepresentation(forTypeIdentifier: isGif ? gifType : "public.movie", completionHandler: { [weak self] url, _ in
            // The given file lives only until this closure returns.
            var copied: URL?
            if let url {
                let target = URL(fileURLWithPath: NSTemporaryDirectory() + "mechagram-pick-\(UInt32.random(in: 0 ... UInt32.max))." + url.pathExtension)
                if (try? FileManager.default.copyItem(at: url, to: target)) != nil {
                    copied = target
                }
            }
            let copy = copied
            DispatchQueue.main.async {
                guard let copy else {
                    self?.avatarFinished(isDone: false)
                    return
                }
                MechagramPlusAvatar.make(from: copy, isGif: isGif, completion: { result in
                    try? FileManager.default.removeItem(at: copy)
                    guard let result else {
                        self?.avatarFinished(isDone: false)
                        return
                    }
                    self?.statusLabel.text = "Загружаем аватарку…"
                    MechagramPlusAvatar.upload(context: context, video: result.video, photo: result.photo, completion: { isDone in
                        self?.avatarFinished(isDone: isDone)
                    })
                })
            }
        })
    }

    private func avatarFinished(isDone: Bool) {
        self.updateState()
        self.show(text: isDone ? "Анимированная аватарка установлена." : "Не получилось поставить аватарку. Попробуйте другой файл.")
    }
}

extension MechagramStyleScreen: PHPickerViewControllerDelegate {
    public func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
        picker.dismiss(animated: true, completion: { [weak self] in
            if let provider = results.first?.itemProvider {
                self?.setAvatar(from: provider)
            }
        })
    }
}
