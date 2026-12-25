import Foundation
import UIKit
import CoreImage
import AccountContext
import SwiftSignalKit
import TelegramCore
import TelegramPresentationData
import Display
import AvatarNode
import LocalizedPeerData

/// Where the picked picture lies in the banner, in shares of the banner's width, and how much the whole is darkened.
struct MechagramBannerPlacement: Codable {
    var x: CGFloat
    var y: CGFloat
    var width: CGFloat
    var dim: CGFloat
}

/// The picture as it was picked, kept on this phone: the banner can be moved again without losing its edges.
enum MechagramBannerSource {
    private static func locations(_ key: String) -> (image: URL, placement: URL)? {
        guard let directory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?.appendingPathComponent("mechagram-banner-sources", isDirectory: true) else {
            return nil
        }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: nil)
        return (directory.appendingPathComponent(key + ".jpg"), directory.appendingPathComponent(key + ".json"))
    }

    /// Upright, opaque and at most 2048 on its long side.
    static func prepared(_ image: UIImage) -> UIImage? {
        let width = image.size.width * image.scale
        let height = image.size.height * image.scale
        guard width >= 1.0, height >= 1.0 else {
            return nil
        }
        let ratio = min(1.0, 2048.0 / max(width, height))
        let size = CGSize(width: max(1.0, floor(width * ratio)), height: max(1.0, floor(height * ratio)))
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1.0
        format.opaque = true
        return UIGraphicsImageRenderer(size: size, format: format).image { _ in
            image.draw(in: CGRect(origin: CGPoint(), size: size))
        }
    }

    static func load(key: String) -> (image: UIImage, placement: MechagramBannerPlacement?)? {
        guard let files = locations(key), let data = try? Data(contentsOf: files.image), let image = UIImage(data: data) else {
            return nil
        }
        let placement = (try? Data(contentsOf: files.placement)).flatMap { try? JSONDecoder().decode(MechagramBannerPlacement.self, from: $0) }
        return (image, placement)
    }

    static func save(image: UIImage, placement: MechagramBannerPlacement, key: String) {
        guard let files = locations(key) else {
            return
        }
        try? image.jpegData(compressionQuality: 0.92)?.write(to: files.image, options: .atomic)
        try? JSONEncoder().encode(placement).write(to: files.placement, options: .atomic)
    }

    static func remove(key: String) {
        guard let files = locations(key) else {
            return
        }
        try? FileManager.default.removeItem(at: files.image)
        try? FileManager.default.removeItem(at: files.placement)
    }
}

/// Moves, resizes and darkens the banner under a live avatar and name, at the place it takes in the profile.
final class MechagramBannerAdjustController: UIViewController, UIScrollViewDelegate {
    private let context: AccountContext
    private let peerId: EnginePeer.Id
    private let image: UIImage
    private let blurredImage: UIImage
    private var placement: MechagramBannerPlacement?
    private let completion: (Data, MechagramBannerPlacement) -> Void
    private let peerDisposable = MetaDisposable()

    private let cropView = UIView()
    private let blurredView = UIImageView()
    private let scrollView = UIScrollView()
    private let imageView = UIImageView()
    private let dimView = UIView()
    private let scrimView = MechagramBannerScrimView()
    private let avatarNode = AvatarNode(font: avatarPlaceholderFont(size: 40.0))
    private let nameLabel = UILabel()
    private let controls = UIStackView()
    private let sizeSlider = UISlider()
    private let dimSlider = UISlider()
    private var laidOutSize = CGSize()

    init(context: AccountContext, peerId: EnginePeer.Id, image: UIImage, placement: MechagramBannerPlacement?, completion: @escaping (Data, MechagramBannerPlacement) -> Void) {
        self.context = context
        self.peerId = peerId
        self.image = image
        self.blurredImage = MechagramBannerAdjustController.blurred(image)
        self.placement = placement
        self.completion = completion
        super.init(nibName: nil, bundle: nil)
        self.modalPresentationStyle = .fullScreen
        self.overrideUserInterfaceStyle = .dark
    }

    required init?(coder: NSCoder) {
        preconditionFailure()
    }

    deinit {
        self.peerDisposable.dispose()
    }

    override var preferredStatusBarStyle: UIStatusBarStyle {
        return .lightContent
    }

    override var supportedInterfaceOrientations: UIInterfaceOrientationMask {
        return UIDevice.current.userInterfaceIdiom == .pad ? .all : .portrait
    }

    /// Fills the room around a picture made smaller than the banner.
    private static func blurred(_ image: UIImage) -> UIImage {
        let scale = 96.0 / max(image.size.width, image.size.height)
        let size = CGSize(width: max(1.0, floor(image.size.width * scale)), height: max(1.0, floor(image.size.height * scale)))
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1.0
        format.opaque = true
        let small = UIGraphicsImageRenderer(size: size, format: format).image { _ in
            image.draw(in: CGRect(origin: CGPoint(), size: size))
        }
        guard let input = CIImage(image: small) else {
            return small
        }
        let output = input.clampedToExtent().applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: 6.0]).cropped(to: input.extent)
        guard let result = CIContext().createCGImage(output, from: input.extent) else {
            return small
        }
        return UIImage(cgImage: result)
    }

    private static func fillFrame(_ size: CGSize, in container: CGSize) -> CGRect {
        let scale = max(container.width / size.width, container.height / size.height)
        let result = CGSize(width: size.width * scale, height: size.height * scale)
        return CGRect(x: (container.width - result.width) / 2.0, y: (container.height - result.height) / 2.0, width: result.width, height: result.height)
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        self.view.backgroundColor = .black

        self.cropView.clipsToBounds = true
        self.view.addSubview(self.cropView)
        self.blurredView.image = self.blurredImage
        self.cropView.addSubview(self.blurredView)
        self.scrollView.delegate = self
        self.scrollView.contentInsetAdjustmentBehavior = .never
        self.scrollView.showsVerticalScrollIndicator = false
        self.scrollView.showsHorizontalScrollIndicator = false
        self.scrollView.alwaysBounceVertical = true
        self.scrollView.alwaysBounceHorizontal = true
        self.scrollView.scrollsToTop = false
        self.scrollView.decelerationRate = .fast
        self.cropView.addSubview(self.scrollView)
        self.imageView.image = self.image
        self.scrollView.addSubview(self.imageView)
        self.dimView.backgroundColor = .black
        self.dimView.isUserInteractionEnabled = false
        self.cropView.addSubview(self.dimView)
        self.scrimView.isUserInteractionEnabled = false
        self.scrimView.update(image: self.image)
        self.cropView.addSubview(self.scrimView)
        self.avatarNode.isUserInteractionEnabled = false
        self.cropView.addSubview(self.avatarNode.view)
        self.nameLabel.font = Font.bold(26.0)
        self.nameLabel.textColor = .white
        self.nameLabel.textAlignment = .center
        self.cropView.addSubview(self.nameLabel)

        let hint = UILabel()
        hint.text = "Двигайте картинку пальцем. В настройках шапка короче, поэтому низ картинки виден только в профиле."
        hint.font = Font.regular(13.0)
        hint.textColor = UIColor(white: 1.0, alpha: 0.6)
        hint.textAlignment = .center
        hint.numberOfLines = 0
        self.sizeSlider.addTarget(self, action: #selector(self.sizeChanged), for: .valueChanged)
        self.dimSlider.maximumValue = 0.7
        self.dimSlider.value = Float(self.placement?.dim ?? 0.0)
        self.dimSlider.addTarget(self, action: #selector(self.dimChanged), for: .valueChanged)
        self.dimChanged()

        let cancel = self.button("Отмена", isMain: false, action: { [weak self] in
            self?.dismiss(animated: true, completion: nil)
        })
        let done = self.button("Готово", isMain: true, action: { [weak self] in
            self?.finish()
        })
        let buttons = UIStackView(arrangedSubviews: [cancel, done])
        buttons.axis = .horizontal
        buttons.spacing = 12.0
        buttons.distribution = .fillEqually

        for view in [hint, self.row("Размер", self.sizeSlider), self.row("Затемнение", self.dimSlider), buttons] {
            self.controls.addArrangedSubview(view)
        }
        self.controls.axis = .vertical
        self.controls.spacing = 14.0
        self.view.addSubview(self.controls)

        self.peerDisposable.set((self.context.engine.data.get(TelegramEngine.EngineData.Item.Peer.Peer(id: self.peerId))
        |> deliverOnMainQueue).startStrict(next: { [weak self] peer in
            guard let self, let peer else {
                return
            }
            let presentationData = self.context.sharedContext.currentPresentationData.with({ $0 })
            self.avatarNode.setPeer(context: self.context, theme: presentationData.theme, peer: peer, displayDimensions: CGSize(width: 100.0, height: 100.0))
            self.nameLabel.text = peer.displayTitle(strings: presentationData.strings, displayOrder: presentationData.nameDisplayOrder)
        }))
    }

    private func row(_ title: String, _ slider: UISlider) -> UIView {
        let label = UILabel()
        label.text = title
        label.font = Font.regular(16.0)
        label.textColor = .white
        label.widthAnchor.constraint(equalToConstant: 104.0).isActive = true
        slider.accessibilityLabel = title
        let row = UIStackView(arrangedSubviews: [label, slider])
        row.axis = .horizontal
        row.alignment = .center
        row.spacing = 12.0
        return row
    }

    private func button(_ title: String, isMain: Bool, action: @escaping () -> Void) -> UIButton {
        let button = UIButton(type: .system)
        button.setTitle(title, for: .normal)
        button.titleLabel?.font = Font.semibold(17.0)
        button.setTitleColor(isMain ? .black : .white, for: .normal)
        button.backgroundColor = isMain ? .white : UIColor(white: 1.0, alpha: 0.15)
        button.layer.cornerRadius = 24.0
        button.heightAnchor.constraint(equalToConstant: 48.0).isActive = true
        button.addAction(UIAction(handler: { _ in
            action()
        }), for: .touchUpInside)
        return button
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let bounds = self.view.bounds
        let safe = self.view.safeAreaInsets
        guard bounds.width > 0.0, bounds.height > 0.0 else {
            return
        }
        let controlsWidth = min(bounds.width - 40.0, 480.0)
        let controlsHeight = self.controls.systemLayoutSizeFitting(CGSize(width: controlsWidth, height: UIView.layoutFittingCompressedSize.height), withHorizontalFittingPriority: .required, verticalFittingPriority: .fittingSizeLevel).height
        self.controls.frame = CGRect(x: floor((bounds.width - controlsWidth) / 2.0), y: bounds.height - max(16.0, safe.bottom) - controlsHeight, width: controlsWidth, height: controlsHeight)

        // The full width where it fits above the controls, as in the profile; else as large as fits.
        let width = floor(min(bounds.width, (self.controls.frame.minY - 14.0) / bannerAspect))
        let size = CGSize(width: width, height: floor(width * bannerAspect))
        guard size.width > 0.0, size != self.laidOutSize else {
            return
        }
        if self.laidOutSize.width > 0.0 {
            self.placement = self.currentPlacement()
        }
        self.laidOutSize = size
        self.cropView.frame = CGRect(x: floor((bounds.width - size.width) / 2.0), y: 0.0, width: size.width, height: size.height)
        self.blurredView.frame = MechagramBannerAdjustController.fillFrame(self.blurredImage.size, in: size)
        self.dimView.frame = self.cropView.bounds
        self.scrimView.frame = self.cropView.bounds
        let avatarSize: CGFloat = 100.0
        self.avatarNode.frame = CGRect(x: floor((size.width - avatarSize) / 2.0), y: safe.top + 22.0, width: avatarSize, height: avatarSize)
        self.nameLabel.frame = CGRect(x: 16.0, y: safe.top + 22.0 + avatarSize + 10.0, width: size.width - 32.0, height: 34.0)
        self.layoutPicture(size)
    }

    private func layoutPicture(_ size: CGSize) {
        self.scrollView.minimumZoomScale = 1.0
        self.scrollView.maximumZoomScale = 1.0
        self.scrollView.zoomScale = 1.0
        self.scrollView.frame = CGRect(origin: CGPoint(), size: size)
        self.imageView.transform = .identity
        self.imageView.frame = CGRect(origin: CGPoint(), size: self.image.size)
        self.scrollView.contentSize = self.image.size
        let fit = min(size.width / self.image.size.width, size.height / self.image.size.height)
        let fill = max(size.width / self.image.size.width, size.height / self.image.size.height)
        self.scrollView.minimumZoomScale = fit
        self.scrollView.maximumZoomScale = fill * 5.0

        var frame = MechagramBannerAdjustController.fillFrame(self.image.size, in: size)
        if let placement = self.placement {
            frame.origin = CGPoint(x: placement.x * size.width, y: placement.y * size.width)
            frame.size.width = placement.width * size.width
        }
        self.scrollView.zoomScale = min(self.scrollView.maximumZoomScale, max(fit, frame.width / self.image.size.width))
        self.updateInsets()
        self.setOffset(CGPoint(x: -frame.minX, y: -frame.minY))
        self.updateSizeSlider()
    }

    /// A picture smaller than the banner is centred.
    private func updateInsets() {
        let size = self.scrollView.bounds.size
        let content = self.scrollView.contentSize
        let x = max(0.0, (size.width - content.width) / 2.0)
        let y = max(0.0, (size.height - content.height) / 2.0)
        self.scrollView.contentInset = UIEdgeInsets(top: y, left: x, bottom: y, right: x)
    }

    private func setOffset(_ offset: CGPoint) {
        let size = self.scrollView.bounds.size
        let content = self.scrollView.contentSize
        let inset = self.scrollView.contentInset
        self.scrollView.contentOffset = CGPoint(
            x: max(-inset.left, min(content.width + inset.right - size.width, offset.x)),
            y: max(-inset.top, min(content.height + inset.bottom - size.height, offset.y))
        )
    }

    private func updateSizeSlider() {
        let range = log(self.scrollView.maximumZoomScale / self.scrollView.minimumZoomScale)
        if range > 0.0 {
            self.sizeSlider.value = Float(log(self.scrollView.zoomScale / self.scrollView.minimumZoomScale) / range)
        }
    }

    @objc private func sizeChanged() {
        let range = log(self.scrollView.maximumZoomScale / self.scrollView.minimumZoomScale)
        let previous = self.scrollView.zoomScale
        let zoom = self.scrollView.minimumZoomScale * exp(range * CGFloat(self.sizeSlider.value))
        let size = self.scrollView.bounds.size
        let center = CGPoint(x: (self.scrollView.contentOffset.x + size.width / 2.0) / previous, y: (self.scrollView.contentOffset.y + size.height / 2.0) / previous)
        self.scrollView.zoomScale = zoom
        self.updateInsets()
        self.setOffset(CGPoint(x: center.x * zoom - size.width / 2.0, y: center.y * zoom - size.height / 2.0))
    }

    @objc private func dimChanged() {
        self.dimView.alpha = CGFloat(self.dimSlider.value)
    }

    func viewForZooming(in scrollView: UIScrollView) -> UIView? {
        return self.imageView
    }

    func scrollViewDidZoom(_ scrollView: UIScrollView) {
        self.updateInsets()
        if !self.sizeSlider.isTracking {
            self.updateSizeSlider()
        }
    }

    private func currentPlacement() -> MechagramBannerPlacement {
        let width = max(1.0, self.scrollView.bounds.width)
        let offset = self.scrollView.contentOffset
        return MechagramBannerPlacement(x: -offset.x / width, y: -offset.y / width, width: self.image.size.width * self.scrollView.zoomScale / width, dim: CGFloat(self.dimSlider.value))
    }

    private func finish() {
        self.view.isUserInteractionEnabled = false
        // A picture still bouncing back is taken where it stops.
        self.scrollView.setContentOffset(self.scrollView.contentOffset, animated: false)
        if self.scrollView.zoomScale < self.scrollView.minimumZoomScale {
            self.scrollView.zoomScale = self.scrollView.minimumZoomScale
            self.updateInsets()
        }
        self.setOffset(self.scrollView.contentOffset)

        let placement = self.currentPlacement()
        let size = CGSize(width: 1080.0, height: floor(1080.0 * bannerAspect))
        let width = placement.width * size.width
        let frame = CGRect(x: placement.x * size.width, y: placement.y * size.width, width: width, height: width * self.image.size.height / self.image.size.width)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1.0
        format.opaque = true
        let result = UIGraphicsImageRenderer(size: size, format: format).image { context in
            context.cgContext.interpolationQuality = .high
            self.blurredImage.draw(in: MechagramBannerAdjustController.fillFrame(self.blurredImage.size, in: size))
            self.image.draw(in: frame)
            UIColor(white: 0.0, alpha: placement.dim).setFill()
            context.fill(CGRect(origin: CGPoint(), size: size), blendMode: .normal)
        }
        guard let data = result.jpegData(compressionQuality: 0.88) else {
            self.view.isUserInteractionEnabled = true
            return
        }
        let completion = self.completion
        self.dismiss(animated: true, completion: {
            completion(data, placement)
        })
    }
}
