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

/// The paid subscription: its state, the avatar's frame, the name's colours, the banner and an animated avatar.
public final class MechagramPlusScreen: UIViewController {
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
        let navigation = UINavigationController(rootViewController: MechagramPlusScreen(context: context))
        context.sharedContext.applicationBindings.presentNativeController(navigation)
    }

    private init(context: AccountContext) {
        self.context = context
        self.theme = context.sharedContext.currentPresentationData.with({ $0 }).theme
        self.nameLabel = PlusNameLabel(font: Font.bold(26.0), color: self.theme.list.itemPrimaryTextColor)
        super.init(nibName: nil, bundle: nil)
        self.title = "Mechagram Premium"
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
        self.navigationItem.leftBarButtonItem = UIBarButtonItem(title: "Закрыть", style: .plain, target: self, action: #selector(self.closePressed))

        let scrollView = UIScrollView()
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

    private func addSection(_ title: String, _ content: UIView, inset: CGFloat = 16.0) {
        let label = UILabel()
        label.text = title
        label.font = Font.semibold(17.0)
        label.textColor = self.theme.list.itemPrimaryTextColor
        self.stack.addArrangedSubview(label)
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
        self.addSection("Рамка аватарки", self.grid(views, columns: 4, spacing: 10.0), inset: 10.0)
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
        self.addSection("Цвет ника", content)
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
        self.addSection("Профиль", content)

        let footer = UILabel()
        footer.attributedText = mechagramStarsText("В подписку входят обычный Premium, значок рядом с ником и * 50 каждый день. Украшения видны тем, у кого новая версия приложения.", font: Font.regular(13.0), color: self.theme.list.itemSecondaryTextColor)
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
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "ru_RU")
            formatter.dateFormat = "d MMMM yyyy"
            self.statusLabel.text = "Подписка действует до \(formatter.string(from: Date(timeIntervalSince1970: state.expires)))"
            self.buyButton.setTitle("Продлить на 30 дней за \(state.price) ₽", for: .normal)
        } else if state.on_sale {
            self.statusLabel.text = "Примерьте украшения и подключите подписку, чтобы их увидели все."
            self.buyButton.setTitle("Подключить за \(state.price) ₽ в месяц", for: .normal)
        } else {
            self.statusLabel.text = "Примерьте украшения. Подписка скоро появится в продаже."
        }
        self.buyButton.isHidden = !state.on_sale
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
        bannerRequest(path: "api/plus/me", method: "GET", headers: ["X-Telegram-Init-Data": signedData], body: nil, hostIndex: 0, completion: { [weak self] data, code in
            guard let self else {
                return
            }
            guard code == 200, let data, let state = try? JSONDecoder().decode(PlusState.self, from: data) else {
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
            values = [MechagramPlusScreen.hex(colors.0), MechagramPlusScreen.hex(colors.1)]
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
        guard let state = self.state else {
            return
        }
        let context = self.context
        self.dismiss(animated: true, completion: {
            context.sharedContext.applicationBindings.openUrl(state.buy)
        })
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

extension MechagramPlusScreen: PHPickerViewControllerDelegate {
    public func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
        picker.dismiss(animated: true, completion: { [weak self] in
            if let provider = results.first?.itemProvider {
                self?.setAvatar(from: provider)
            }
        })
    }
}
