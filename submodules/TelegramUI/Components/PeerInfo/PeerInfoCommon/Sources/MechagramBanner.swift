import Foundation
import UIKit
import PhotosUI
import AccountContext
import SwiftSignalKit
import TelegramCore

private let bannerBotName = "musordrop_bot"
private let bannerPath = "musordrop-preview-wYpp6_w2z87hOPBuHjZ73DzniFBb222J/"
/// The relay first: some Russian providers stall pictures from the server itself. The server is the fallback.
private let bannerHosts = ["https://89-208-210-127.sslip.io/", "https://mechagram.dev/"]
/// Posted on the main thread with the banner's key when its picture came, changed or went.
public let mechagramBannerChanged = Notification.Name("MechagramBannerChanged")

/// The banner's name on the server: "u<id>" for a user, "c<id>" for a channel.
public func mechagramBannerKey(peerId: EnginePeer.Id?) -> String? {
    guard let peerId else {
        return nil
    }
    if peerId.namespace == Namespaces.Peer.CloudUser {
        return "u\(peerId.id._internalGetInt64Value())"
    } else if peerId.namespace == Namespaces.Peer.CloudChannel {
        return "c\(peerId.id._internalGetInt64Value())"
    }
    return nil
}

func bannerRequest(path: String, method: String, headers: [String: String], body: Data?, hostIndex: Int, completion: @escaping (Data?, Int) -> Void) {
    guard hostIndex < bannerHosts.count, let url = URL(string: bannerHosts[hostIndex] + bannerPath + path) else {
        DispatchQueue.main.async {
            completion(nil, 0)
        }
        return
    }
    var request = URLRequest(url: url, cachePolicy: .reloadRevalidatingCacheData, timeoutInterval: 20.0)
    request.httpMethod = method
    for (name, value) in headers {
        request.setValue(value, forHTTPHeaderField: name)
    }
    request.httpBody = body
    URLSession.shared.dataTask(with: request, completionHandler: { data, response, _ in
        if let response = response as? HTTPURLResponse, response.statusCode < 500 {
            DispatchQueue.main.async {
                completion(data, response.statusCode)
            }
        } else {
            bannerRequest(path: path, method: method, headers: headers, body: body, hostIndex: hostIndex + 1, completion: completion)
        }
    }).resume()
}

/// The data that signs a request to our services, the same a bot's web app gets; nil when it could not be had.
func mechagramSignIn(context: AccountContext) -> Signal<String?, NoError> {
    return context.engine.peers.resolvePeerByName(name: bannerBotName, referrer: nil)
    |> mapToSignal { result -> Signal<EnginePeer?, NoError> in
        if case let .result(peer) = result {
            return .single(peer)
        }
        return .complete()
    }
    |> take(1)
    |> mapToSignal { peer -> Signal<String?, NoError> in
        guard let peer else {
            return .single(nil)
        }
        return context.engine.messages.requestWebView(peerId: peer.id, botId: peer.id, url: "https://mechagram.dev/" + bannerPath, payload: nil, themeParams: nil, fromMenu: true, replyToMessageId: nil, threadId: nil)
        |> map { result -> String? in
            return mechagramSignedData(webViewUrl: result.url)
        }
        |> `catch` { _ -> Signal<String?, NoError> in
            return .single(nil)
        }
        |> take(1)
    }
    |> deliverOnMainQueue
}

/// A banner with its colours, dark enough for white text over them.
private final class BannerPicture {
    let image: UIImage
    let top: UIColor
    let bottom: UIColor
    let scrimAlpha: CGFloat

    init(_ image: UIImage) {
        self.image = image
        let colors = bannerColors(image)
        self.top = colors.top
        self.bottom = colors.bottom
        self.scrimAlpha = colors.scrimAlpha
    }
}

/// The average colours of the picture's halves, and how much its lower half is darkened under the name.
private func bannerColors(_ image: UIImage) -> (top: UIColor, bottom: UIColor, scrimAlpha: CGFloat) {
    let side = 16
    var bytes = [UInt8](repeating: 0, count: side * side * 4)
    bytes.withUnsafeMutableBytes { buffer in
        guard let cgImage = image.cgImage, let context = CGContext(data: buffer.baseAddress, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            return
        }
        context.interpolationQuality = .medium
        context.draw(cgImage, in: CGRect(x: 0.0, y: 0.0, width: CGFloat(side), height: CGFloat(side)))
    }
    func average(_ rows: Range<Int>) -> (r: CGFloat, g: CGFloat, b: CGFloat, luminance: CGFloat) {
        var sum: (Int, Int, Int) = (0, 0, 0)
        for index in (rows.lowerBound * side) ..< (rows.upperBound * side) {
            sum.0 += Int(bytes[index * 4])
            sum.1 += Int(bytes[index * 4 + 1])
            sum.2 += Int(bytes[index * 4 + 2])
        }
        let count = CGFloat(rows.count * side) * 255.0
        let r = CGFloat(sum.0) / count
        let g = CGFloat(sum.1) / count
        let b = CGFloat(sum.2) / count
        return (r, g, b, 0.299 * r + 0.587 * g + 0.114 * b)
    }
    func dark(_ color: (r: CGFloat, g: CGFloat, b: CGFloat, luminance: CGFloat)) -> UIColor {
        let k = min(1.0, 0.45 / max(0.01, color.luminance))
        return UIColor(red: color.r * k, green: color.g * k, blue: color.b * k, alpha: 1.0)
    }
    let top = average(0 ..< side / 2)
    let bottom = average(side / 2 ..< side)
    return (dark(top), dark(bottom), 0.1 + 0.4 * bottom.luminance)
}

private let bannerCache = NSCache<NSString, BannerPicture>()
/// Peers without a picture on the disk, asked once.
private var bannerMissing = Set<String>()

private func bannerFile(_ key: String) -> URL? {
    guard let directory = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?.appendingPathComponent("mechagram-banners", isDirectory: true) else {
        return nil
    }
    try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: nil)
    return directory.appendingPathComponent(key + ".jpg")
}

/// The picture known now, from the memory or the last visit's file: a page opens with its banner. Main thread only.
private func bannerPicture(_ key: String) -> BannerPicture? {
    if let picture = bannerCache.object(forKey: key as NSString) {
        return picture
    }
    if bannerMissing.contains(key) {
        return nil
    }
    guard let file = bannerFile(key), let data = try? Data(contentsOf: file), let image = UIImage(data: data) else {
        bannerMissing.insert(key)
        return nil
    }
    let picture = BannerPicture(image)
    bannerCache.setObject(picture, forKey: key as NSString)
    return picture
}

/// `data` nil: the peer has no banner.
private func storeBanner(_ data: Data?, key: String) {
    let file = bannerFile(key)
    if let data, let image = UIImage(data: data) {
        if let file {
            if bannerCache.object(forKey: key as NSString) != nil, (try? Data(contentsOf: file)) == data {
                return
            }
            try? data.write(to: file, options: .atomic)
        }
        bannerCache.setObject(BannerPicture(image), forKey: key as NSString)
        bannerMissing.remove(key)
    } else {
        if bannerPicture(key) == nil {
            return
        }
        if let file {
            try? FileManager.default.removeItem(at: file)
        }
        bannerCache.removeObject(forKey: key as NSString)
        bannerMissing.insert(key)
    }
    NotificationCenter.default.post(name: mechagramBannerChanged, object: key)
}

/// The colours a header with a banner takes in the place of the profile's or the gift's; nil without a banner.
public func mechagramBannerColors(peerId: EnginePeer.Id?) -> (top: UIColor, bottom: UIColor)? {
    guard let key = mechagramBannerKey(peerId: peerId), let picture = bannerPicture(key) else {
        return nil
    }
    return (picture.top, picture.bottom)
}

/// The height of a prepared banner for a width of 1: the tallest header. A shorter one shows its upper part.
let bannerAspect: CGFloat = 1.15

/// Darkens the lower half of a banner, where the white name lies.
final class MechagramBannerScrimView: UIView {
    override class var layerClass: AnyClass {
        return CAGradientLayer.self
    }

    func update(alpha: CGFloat) {
        guard let layer = self.layer as? CAGradientLayer else {
            return
        }
        layer.colors = [UIColor(white: 0.0, alpha: 0.0).cgColor, UIColor(white: 0.0, alpha: alpha).cgColor]
        layer.locations = [0.3, 0.75]
    }

    func update(image: UIImage) {
        self.update(alpha: bannerColors(image).scrimAlpha)
    }
}

/// The cover picture behind a profile's whole header.
public final class MechagramBannerView: UIView {
    private(set) public var key: String?
    /// The height at the bottom over which the picture dissolves into the page.
    public var bottomFade: CGFloat = 0.0 {
        didSet {
            if self.bottomFade != oldValue {
                self.setNeedsLayout()
            }
        }
    }
    private let imageView = UIImageView()
    private let scrimView = MechagramBannerScrimView()
    private let fadeLayer = CAGradientLayer()

    public override init(frame: CGRect) {
        super.init(frame: frame)
        self.clipsToBounds = true
        self.isUserInteractionEnabled = false
        self.isHidden = true
        self.addSubview(self.imageView)
        self.addSubview(self.scrimView)
        self.fadeLayer.colors = [UIColor.black.cgColor, UIColor.black.cgColor, UIColor.clear.cgColor]
        NotificationCenter.default.addObserver(self, selector: #selector(self.bannerDidChange(_:)), name: mechagramBannerChanged, object: nil)
    }

    public required init?(coder: NSCoder) {
        preconditionFailure()
    }

    public override func layoutSubviews() {
        super.layoutSubviews()
        let size = self.bounds.size
        guard size.width > 0.0, size.height > 0.0 else {
            return
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if let image = self.imageView.image, image.size.width > 0.0, image.size.height > 0.0 {
            let scale = max(size.width / image.size.width, size.height / image.size.height)
            let imageSize = CGSize(width: image.size.width * scale, height: image.size.height * scale)
            // A prepared picture keeps its top; one sent by an older version is centred, as it was.
            let isPrepared = abs(image.size.height / image.size.width - bannerAspect) < 0.02
            self.imageView.frame = CGRect(x: (size.width - imageSize.width) / 2.0, y: isPrepared ? 0.0 : (size.height - imageSize.height) / 2.0, width: imageSize.width, height: imageSize.height)
        }
        self.scrimView.frame = self.bounds
        if self.bottomFade > 0.0 {
            self.fadeLayer.frame = self.bounds
            self.fadeLayer.locations = [0.0, NSNumber(value: Double(max(0.0, 1.0 - self.bottomFade / size.height))), 1.0]
            self.layer.mask = self.fadeLayer
        } else {
            self.layer.mask = nil
        }
        CATransaction.commit()
    }

    private func show(_ picture: BannerPicture?) {
        self.imageView.image = picture?.image
        self.scrimView.update(alpha: picture?.scrimAlpha ?? 0.0)
        self.isHidden = picture == nil
        self.setNeedsLayout()
    }

    @objc private func bannerDidChange(_ notification: Notification) {
        if let key = self.key, notification.object as? String == key {
            self.show(bannerPicture(key))
        }
    }

    /// Cheap to call on every layout: the picture is asked for once per peer.
    public func setPeer(_ peerId: EnginePeer.Id?) {
        let key = mechagramBannerKey(peerId: peerId)
        if self.key == key {
            return
        }
        self.key = key
        self.show(key.flatMap(bannerPicture))
        guard let key else {
            return
        }
        bannerRequest(path: "api/banner/\(key).jpg", method: "GET", headers: [:], body: nil, hostIndex: 0, completion: { data, code in
            if code == 200, let data {
                storeBanner(data, key: key)
            } else if code == 404 {
                storeBanner(nil, key: key)
            }
        })
    }
}

/// "Change banner": pick a photo or remove it. The request is signed with the same data a bot's web app gets.
/// `channelId` is nil for the account's own banner.
public final class MechagramBannerEditor: NSObject {
    private static var current: MechagramBannerEditor?

    private let context: AccountContext
    private let channelId: EnginePeer.Id?
    private let disposable = MetaDisposable()

    private init(context: AccountContext, channelId: EnginePeer.Id?) {
        self.context = context
        self.channelId = channelId
        super.init()
    }

    public static func present(context: AccountContext, channelId: EnginePeer.Id?) {
        let editor = MechagramBannerEditor(context: context, channelId: channelId)
        MechagramBannerEditor.current = editor
        let alert = UIAlertController(title: "Баннер", message: "Картинка на всю шапку профиля. Видна тем, у кого новая версия приложения.", preferredStyle: .alert)
        let key = mechagramBannerKey(peerId: channelId ?? context.account.peerId)
        if let key, let shown = bannerPicture(key) {
            alert.addAction(UIAlertAction(title: "Настроить вид", style: .default, handler: { _ in
                // The picture as it was picked, when it was picked on this phone; else the one on the server.
                if let source = MechagramBannerSource.load(key: key) {
                    editor.edit(image: source.image, placement: source.placement)
                } else {
                    editor.edit(image: shown.image, placement: nil)
                }
            }))
        }
        alert.addAction(UIAlertAction(title: "Выбрать фото", style: .default, handler: { _ in
            var configuration = PHPickerConfiguration()
            configuration.filter = .images
            configuration.selectionLimit = 1
            let picker = PHPickerViewController(configuration: configuration)
            picker.delegate = editor
            context.sharedContext.applicationBindings.presentNativeController(picker)
        }))
        alert.addAction(UIAlertAction(title: "Удалить баннер", style: .destructive, handler: { _ in
            if let key {
                MechagramBannerSource.remove(key: key)
            }
            editor.send(picture: nil)
        }))
        alert.addAction(UIAlertAction(title: "Отмена", style: .cancel, handler: nil))
        context.sharedContext.applicationBindings.presentNativeController(alert)
    }

    fileprivate func finished(_ picker: PHPickerViewController, results: [PHPickerResult]) {
        picker.dismiss(animated: true, completion: {
            guard let provider = results.first?.itemProvider, provider.canLoadObject(ofClass: UIImage.self) else {
                return
            }
            provider.loadObject(ofClass: UIImage.self, completionHandler: { object, _ in
                let image = (object as? UIImage).flatMap(MechagramBannerSource.prepared)
                DispatchQueue.main.async {
                    guard let image else {
                        self.show("Не получилось открыть картинку.")
                        return
                    }
                    self.edit(image: image, placement: nil)
                }
            })
        })
    }

    private func edit(image: UIImage, placement: MechagramBannerPlacement?) {
        let peerId = self.channelId ?? self.context.account.peerId
        let controller = MechagramBannerAdjustController(context: self.context, peerId: peerId, image: image, placement: placement, completion: { data, placement in
            if let key = mechagramBannerKey(peerId: peerId) {
                MechagramBannerSource.save(image: image, placement: placement, key: key)
            }
            self.send(picture: data)
        })
        self.context.sharedContext.applicationBindings.presentNativeController(controller)
    }

    private func signedData() -> Signal<String?, NoError> {
        return mechagramSignIn(context: self.context)
    }

    /// `picture` nil removes the banner.
    private func send(picture: Data?) {
        self.disposable.set(self.signedData().startStrict(next: { signed in
            guard let signed else {
                self.show("Не удалось войти. Попробуйте ещё раз.")
                return
            }
            var path = picture == nil ? "api/beta/banner/delete" : "api/beta/banner"
            if let channelId = self.channelId {
                path += "?channel=\(channelId.id._internalGetInt64Value())"
            }
            bannerRequest(path: path, method: "POST", headers: ["X-Telegram-Init-Data": signed, "Content-Type": "image/jpeg"], body: picture ?? Data(), hostIndex: 0, completion: { data, code in
                guard code == 200 else {
                    let reply = data.flatMap { try? JSONSerialization.jsonObject(with: $0, options: []) } as? [String: Any]
                    self.show(reply?["message"] as? String ?? "Нет связи. Попробуйте ещё раз.")
                    return
                }
                if let key = mechagramBannerKey(peerId: self.channelId ?? self.context.account.peerId) {
                    storeBanner(picture, key: key)
                }
                self.show(picture == nil ? "Баннер удалён." : "Баннер установлен.")
            })
        }))
    }

    private func show(_ text: String) {
        let alert = UIAlertController(title: nil, message: text, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "Ок", style: .default, handler: nil))
        self.context.sharedContext.applicationBindings.presentNativeController(alert)
    }
}

extension MechagramBannerEditor: PHPickerViewControllerDelegate {
    public func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
        self.finished(picker, results: results)
    }
}
