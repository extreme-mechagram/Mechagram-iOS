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
private let bannerChanged = Notification.Name("MechagramBannerChanged")
private let bannerCache = NSCache<NSString, UIImage>()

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

private func bannerRequest(path: String, method: String, headers: [String: String], body: Data?, hostIndex: Int, completion: @escaping (Data?, Int) -> Void) {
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

/// The cover picture behind a profile's header; fades out towards its bottom so the name stays readable.
public final class MechagramBannerView: UIImageView {
    private var key: String?
    private let fadeLayer = CAGradientLayer()

    public override init(frame: CGRect) {
        super.init(frame: frame)
        self.contentMode = .scaleAspectFill
        self.clipsToBounds = true
        self.isUserInteractionEnabled = false
        self.fadeLayer.colors = [UIColor.black.cgColor, UIColor.black.cgColor, UIColor.clear.cgColor]
        self.fadeLayer.locations = [0.0, 0.55, 1.0]
        self.layer.mask = self.fadeLayer
        NotificationCenter.default.addObserver(self, selector: #selector(self.bannerDidChange(_:)), name: bannerChanged, object: nil)
    }

    public required init?(coder: NSCoder) {
        preconditionFailure()
    }

    public override func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        self.fadeLayer.frame = self.bounds
        CATransaction.commit()
    }

    @objc private func bannerDidChange(_ notification: Notification) {
        if let key = self.key, notification.object as? String == key {
            self.image = bannerCache.object(forKey: key as NSString)
        }
    }

    /// Cheap to call on every layout: the picture is asked for once per peer.
    public func setPeer(_ peerId: EnginePeer.Id?) {
        let key = mechagramBannerKey(peerId: peerId)
        if self.key == key {
            return
        }
        self.key = key
        guard let key else {
            self.image = nil
            return
        }
        self.image = bannerCache.object(forKey: key as NSString)
        bannerRequest(path: "api/banner/\(key).jpg", method: "GET", headers: [:], body: nil, hostIndex: 0, completion: { data, code in
            if code == 200, let data, let image = UIImage(data: data) {
                bannerCache.setObject(image, forKey: key as NSString)
            } else if code == 404 {
                bannerCache.removeObject(forKey: key as NSString)
            } else {
                return
            }
            NotificationCenter.default.post(name: bannerChanged, object: key)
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
        let alert = UIAlertController(title: "Баннер", message: "Картинка в шапке профиля. Видна тем, у кого новая версия приложения.", preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "Выбрать фото", style: .default, handler: { _ in
            var configuration = PHPickerConfiguration()
            configuration.filter = .images
            configuration.selectionLimit = 1
            let picker = PHPickerViewController(configuration: configuration)
            picker.delegate = editor
            context.sharedContext.applicationBindings.presentNativeController(picker)
        }))
        alert.addAction(UIAlertAction(title: "Удалить баннер", style: .destructive, handler: { _ in
            editor.send(picture: nil)
        }))
        alert.addAction(UIAlertAction(title: "Отмена", style: .cancel, handler: nil))
        context.sharedContext.applicationBindings.presentNativeController(alert)
    }

    fileprivate func finished(_ picker: PHPickerViewController, results: [PHPickerResult]) {
        picker.dismiss(animated: true, completion: nil)
        guard let provider = results.first?.itemProvider, provider.canLoadObject(ofClass: UIImage.self) else {
            return
        }
        provider.loadObject(ofClass: UIImage.self, completionHandler: { object, _ in
            DispatchQueue.main.async {
                guard let image = object as? UIImage, let data = MechagramBannerEditor.jpeg(image) else {
                    self.show("Не получилось открыть картинку.")
                    return
                }
                self.send(picture: data)
            }
        })
    }

    private static func jpeg(_ image: UIImage) -> Data? {
        let longSide = max(image.size.width, image.size.height) * image.scale
        guard longSide > 0.0 else {
            return nil
        }
        let ratio = min(1.0, 1280.0 / longSide)
        let size = CGSize(width: floor(image.size.width * image.scale * ratio), height: floor(image.size.height * image.scale * ratio))
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1.0
        format.opaque = true
        let resized = UIGraphicsImageRenderer(size: size, format: format).image { _ in
            image.draw(in: CGRect(origin: CGPoint(), size: size))
        }
        return resized.jpegData(compressionQuality: 0.85)
    }

    private func signedData() -> Signal<String?, NoError> {
        let context = self.context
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
                let prefix = "tgWebAppData="
                for part in (result.url.components(separatedBy: "#").last ?? "").components(separatedBy: "&") where part.hasPrefix(prefix) {
                    return String(part.dropFirst(prefix.count)).removingPercentEncoding
                }
                return nil
            }
            |> `catch` { _ -> Signal<String?, NoError> in
                return .single(nil)
            }
            |> take(1)
        }
        |> deliverOnMainQueue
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
                    if let picture, let image = UIImage(data: picture) {
                        bannerCache.setObject(image, forKey: key as NSString)
                    } else {
                        bannerCache.removeObject(forKey: key as NSString)
                    }
                    NotificationCenter.default.post(name: bannerChanged, object: key)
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
