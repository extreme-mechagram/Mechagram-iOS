import Foundation
import UIKit
import ImageIO
import AsyncDisplayKit
import Display
import SwiftSignalKit
import TelegramCore
import AppBundle
import AccountContext

private let plusPath = "musordrop-preview-wYpp6_w2z87hOPBuHjZ73DzniFBb222J/api/plus/"
/// The relay first: some Russian providers stall pictures from the server itself. The server is the fallback.
private let plusHosts = ["https://89-208-210-127.sslip.io/", "https://mechagram.dev/"]
private let plusCacheKey = "MechagramPlusPublic"

/// Posted on the main thread when somebody's decoration has changed.
public let mechagramPlusChanged = Notification.Name("MechagramPlusChanged")

/// An animated avatar frame: one picture with all its steps in a grid.
public struct MechagramPlusFrame: Decodable, Equatable {
    public let id: String
    public let title: String
    public let src: String
    public let small: String
    public let cols: Int
    public let rows: Int
    public let count: Int
    public let fps: Double
}

/// What a subscriber has chosen. The colours are the name's gradient, nil without one.
public struct MechagramPlusDecoration: Equatable {
    public let frameId: String?
    public let firstColor: UIColor?
    public let secondColor: UIColor?
}

private struct PlusUser: Decodable {
    let f: String?
    let c: [String]?
}

private struct PlusPublic: Decodable {
    let frames: [MechagramPlusFrame]
    let users: [String: PlusUser]
}

public func mechagramPlusColor(_ string: String) -> UIColor? {
    guard string.hasPrefix("#"), string.count == 7, let value = UInt32(string.dropFirst(), radix: 16) else {
        return nil
    }
    return UIColor(rgb: value)
}

/// The subscribers of Mechagram Premium and their decorations: one small public list, asked for once a minute.
public final class MechagramPlus {
    public static let shared = MechagramPlus()

    private struct State {
        var frames: [MechagramPlusFrame] = []
        var users: [Int64: MechagramPlusDecoration] = [:]
        var requestedAt: Double = 0.0
    }

    private let state = Atomic<State>(value: State())
    private let imageQueue = DispatchQueue(label: "MechagramPlus.images", qos: .userInitiated)
    private let images = NSCache<NSString, CGImage>()
    /// Main thread only.
    private var imageWaiters: [String: [(CGImage?) -> Void]] = [:]

    private init() {
        self.images.totalCostLimit = 96 * 1024 * 1024
        if let data = UserDefaults.standard.data(forKey: plusCacheKey) {
            self.apply(data, notify: false)
        }
    }

    public var frames: [MechagramPlusFrame] {
        self.refreshIfNeeded()
        return self.state.with { $0.frames }
    }

    /// Any thread. nil for everyone without the subscription.
    public func decoration(peerId: EnginePeer.Id?) -> MechagramPlusDecoration? {
        guard let peerId, peerId.namespace == Namespaces.Peer.CloudUser else {
            return nil
        }
        self.refreshIfNeeded()
        let id = peerId.id._internalGetInt64Value()
        return self.state.with { $0.users[id] }
    }

    private func refreshIfNeeded() {
        let now = CFAbsoluteTimeGetCurrent()
        var isDue = false
        let _ = self.state.modify { state in
            var state = state
            if now - state.requestedAt > 60.0 {
                state.requestedAt = now
                isDue = true
            }
            return state
        }
        if isDue {
            self.refresh()
        }
    }

    public func refresh() {
        self.download("public", cachePolicy: .reloadRevalidatingCacheData, hostIndex: 0, completion: { [weak self] data in
            if let self, let data, self.apply(data, notify: true) {
                UserDefaults.standard.set(data, forKey: plusCacheKey)
            }
        })
    }

    @discardableResult
    private func apply(_ data: Data, notify: Bool) -> Bool {
        guard let list = try? JSONDecoder().decode(PlusPublic.self, from: data) else {
            return false
        }
        var users: [Int64: MechagramPlusDecoration] = [:]
        for (key, user) in list.users {
            guard let id = Int64(key) else {
                continue
            }
            let colors = (user.c ?? []).compactMap(mechagramPlusColor)
            users[id] = MechagramPlusDecoration(frameId: user.f, firstColor: colors.count == 2 ? colors[0] : nil, secondColor: colors.count == 2 ? colors[1] : nil)
        }
        var isChanged = false
        let _ = self.state.modify { state in
            var state = state
            isChanged = state.users != users || state.frames != list.frames
            state.users = users
            state.frames = list.frames
            return state
        }
        if isChanged && notify {
            DispatchQueue.main.async {
                NotificationCenter.default.post(name: mechagramPlusChanged, object: nil)
            }
        }
        return isChanged
    }

    private func download(_ path: String, cachePolicy: URLRequest.CachePolicy, hostIndex: Int, completion: @escaping (Data?) -> Void) {
        guard hostIndex < plusHosts.count, let url = URL(string: plusHosts[hostIndex] + plusPath + path) else {
            completion(nil)
            return
        }
        URLSession.shared.dataTask(with: URLRequest(url: url, cachePolicy: cachePolicy, timeoutInterval: 20.0), completionHandler: { [weak self] data, response, _ in
            if (response as? HTTPURLResponse)?.statusCode == 200, let data {
                completion(data)
            } else if let self {
                self.download(path, cachePolicy: cachePolicy, hostIndex: hostIndex + 1, completion: completion)
            } else {
                completion(nil)
            }
        }).resume()
    }

    /// Main thread; `completion` runs at once for a picture in memory.
    func image(_ name: String, completion: @escaping (CGImage?) -> Void) {
        if let image = self.images.object(forKey: name as NSString) {
            completion(image)
            return
        }
        if self.imageWaiters[name] != nil {
            self.imageWaiters[name]?.append(completion)
            return
        }
        self.imageWaiters[name] = [completion]
        let finish: (CGImage?) -> Void = { [weak self] image in
            DispatchQueue.main.async {
                guard let self else {
                    return
                }
                if let image {
                    self.images.setObject(image, forKey: name as NSString, cost: image.bytesPerRow * image.height)
                }
                let waiters = self.imageWaiters.removeValue(forKey: name) ?? []
                for waiter in waiters {
                    waiter(image)
                }
            }
        }
        self.imageQueue.async { [weak self] in
            let directory = NSTemporaryDirectory() + "mechagram-plus"
            let path = directory + "/" + name
            if let data = try? Data(contentsOf: URL(fileURLWithPath: path)), let image = MechagramPlus.decode(data) {
                finish(image)
                return
            }
            guard let self else {
                return
            }
            self.download("frames/" + name, cachePolicy: .reloadIgnoringLocalCacheData, hostIndex: 0, completion: { data in
                guard let data, let image = MechagramPlus.decode(data) else {
                    finish(nil)
                    return
                }
                try? FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true, attributes: nil)
                try? data.write(to: URL(fileURLWithPath: path), options: .atomic)
                finish(image)
            })
        }
    }

    private static func decode(_ data: Data) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else {
            return nil
        }
        return CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
    }
}

/// The frame around a round avatar, over it and a little wider.
public final class MechagramPlusFrameLayer: SimpleLayer {
    private static let scale: CGFloat = 1.3
    private static let minimumAvatarSide: CGFloat = 30.0
    private static let animationKey = "mechagramPlusFrame"

    private var fileName: String?
    private var spec: MechagramPlusFrame?

    override public init() {
        super.init()
        self.contentsGravity = .resize
        self.didEnterHierarchy = { [weak self] in
            self?.startAnimation()
        }
        self.didExitHierarchy = { [weak self] in
            self?.removeAnimation(forKey: MechagramPlusFrameLayer.animationKey)
        }
    }

    override public init(layer: Any) {
        super.init(layer: layer)
    }

    required public init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// Adds, updates or removes the frame of an avatar `size` large, right over its picture (`content`, whose superlayer
    /// it shares), under the online mark and the badges. Returns the layer to keep.
    public static func update(_ current: MechagramPlusFrameLayer?, above content: CALayer, frameId: String?, size: CGSize) -> MechagramPlusFrameLayer? {
        guard let frameId, let container = content.superlayer, size.width >= MechagramPlusFrameLayer.minimumAvatarSide, let spec = MechagramPlus.shared.frames.first(where: { $0.id == frameId }) else {
            current?.removeFromSuperlayer()
            return nil
        }
        let layer = current ?? MechagramPlusFrameLayer()
        if layer.superlayer !== container {
            container.insertSublayer(layer, above: content)
        }
        let side = size.width * MechagramPlusFrameLayer.scale
        layer.frame = CGRect(x: (size.width - side) / 2.0, y: (size.height - side) / 2.0, width: side, height: side)
        layer.show(spec, fileName: size.width > 64.0 ? spec.src : spec.small)
        return layer
    }

    private func show(_ spec: MechagramPlusFrame, fileName: String) {
        if self.fileName == fileName {
            return
        }
        self.fileName = fileName
        self.spec = spec
        self.contents = nil
        self.removeAnimation(forKey: MechagramPlusFrameLayer.animationKey)
        MechagramPlus.shared.image(fileName, completion: { [weak self] image in
            guard let self, self.fileName == fileName else {
                return
            }
            guard let image else {
                // Asked for again by the next layout.
                self.fileName = nil
                return
            }
            self.contentsRect = CGRect(x: 0.0, y: 0.0, width: 1.0 / CGFloat(max(1, spec.cols)), height: 1.0 / CGFloat(max(1, spec.rows)))
            self.contents = image
            self.startAnimation()
        })
    }

    private func startAnimation() {
        guard let spec = self.spec, self.contents != nil, self.isInHierarchy, spec.count > 1, spec.cols > 0, spec.rows > 0, spec.fps > 0.0, !UIAccessibility.isReduceMotionEnabled, self.animation(forKey: MechagramPlusFrameLayer.animationKey) == nil else {
            return
        }
        let width = 1.0 / CGFloat(spec.cols)
        let height = 1.0 / CGFloat(spec.rows)
        let animation = CAKeyframeAnimation(keyPath: "contentsRect")
        animation.values = (0 ..< spec.count).map { index -> NSValue in
            return NSValue(cgRect: CGRect(x: CGFloat(index % spec.cols) * width, y: CGFloat(index / spec.cols) * height, width: width, height: height))
        }
        animation.calculationMode = .discrete
        animation.duration = Double(spec.count) / spec.fps
        animation.repeatCount = .infinity
        animation.isRemovedOnCompletion = false
        self.add(animation, forKey: MechagramPlusFrameLayer.animationKey)
    }
}

/// The shimmering colours of a subscriber's name: a gradient running through the shape of the text, over the text.
public final class MechagramPlusNameLayer: SimpleLayer {
    private static let animationKey = "mechagramPlusName"

    private let gradientLayer = SimpleGradientLayer()
    private let glintLayer = SimpleGradientLayer()
    private let textMaskLayer = SimpleLayer()
    private weak var textLayout: TextNodeLayout?
    private var textSize = CGSize()

    override public init() {
        super.init()
        self.zPosition = 1.0
        self.gradientLayer.startPoint = CGPoint(x: 0.0, y: 0.5)
        self.gradientLayer.endPoint = CGPoint(x: 1.0, y: 0.5)
        self.glintLayer.startPoint = CGPoint(x: 0.0, y: 0.35)
        self.glintLayer.endPoint = CGPoint(x: 1.0, y: 0.65)
        self.glintLayer.colors = [UIColor(white: 1.0, alpha: 0.0).cgColor, UIColor(white: 1.0, alpha: 0.75).cgColor, UIColor(white: 1.0, alpha: 0.0).cgColor]
        self.addSublayer(self.gradientLayer)
        self.addSublayer(self.glintLayer)
        self.mask = self.textMaskLayer
        self.didEnterHierarchy = { [weak self] in
            self?.startAnimations()
        }
    }

    override public init(layer: Any) {
        super.init(layer: layer)
    }

    required public init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// Adds, updates or removes the shimmer over `textNode`'s text (not over its emoji). Main thread, after its layout.
    public static func update(textNode: TextNode, decoration: MechagramPlusDecoration?) {
        let current = textNode.isNodeLoaded ? textNode.layer.sublayers?.first(where: { $0 is MechagramPlusNameLayer }) as? MechagramPlusNameLayer : nil
        guard let first = decoration?.firstColor, let second = decoration?.secondColor, let layout = textNode.cachedLayout, layout.size.width > 0.0, layout.size.height > 0.0 else {
            current?.removeFromSuperlayer()
            return
        }
        let layer = current ?? MechagramPlusNameLayer()
        if current == nil {
            textNode.layer.addSublayer(layer)
        }
        layer.frame = CGRect(origin: CGPoint(), size: layout.size)
        layer.update(layout: layout, size: layout.size, first: first, second: second)
    }

    /// `layout` drawn `size` large is the shape the colours show through.
    public func update(layout: TextNodeLayout, size: CGSize, first: UIColor, second: UIColor) {
        if self.textLayout !== layout || self.textSize != size {
            self.textLayout = layout
            let image = UIGraphicsImageRenderer(size: size, format: .preferred()).image { _ in
                TextNode.draw(CGRect(origin: CGPoint(), size: size), withParameters: TextNode.DrawingParameters(cachedLayout: layout, renderContentTypes: .text), isCancelled: { false }, isRasterizing: false)
            }
            self.update(mask: image.cgImage, size: size, first: first, second: second)
        } else {
            self.setColors(first: first, second: second)
        }
    }

    public func update(mask: CGImage?, size: CGSize, first: UIColor, second: UIColor) {
        self.textMaskLayer.contents = mask
        self.setColors(first: first, second: second)
        if self.textSize != size {
            self.textSize = size
            self.textMaskLayer.frame = CGRect(origin: CGPoint(), size: size)
            // Two periods of the gradient, of which one runs past.
            self.gradientLayer.frame = CGRect(x: 0.0, y: 0.0, width: size.width * 2.0, height: size.height)
            self.glintLayer.frame = CGRect(x: -40.0, y: 0.0, width: 40.0, height: size.height)
            self.gradientLayer.removeAnimation(forKey: MechagramPlusNameLayer.animationKey)
            self.glintLayer.removeAnimation(forKey: MechagramPlusNameLayer.animationKey)
            self.startAnimations()
        }
    }

    private func setColors(first: UIColor, second: UIColor) {
        self.gradientLayer.colors = [first.cgColor, second.cgColor, first.cgColor, second.cgColor, first.cgColor]
    }

    private func startAnimations() {
        guard self.isInHierarchy, self.textSize.width > 0.0, !UIAccessibility.isReduceMotionEnabled else {
            return
        }
        if self.gradientLayer.animation(forKey: MechagramPlusNameLayer.animationKey) == nil {
            let animation = CABasicAnimation(keyPath: "transform.translation.x")
            animation.fromValue = -self.textSize.width
            animation.toValue = 0.0
            animation.duration = 3.0
            animation.repeatCount = .infinity
            animation.isRemovedOnCompletion = false
            self.gradientLayer.add(animation, forKey: MechagramPlusNameLayer.animationKey)
        }
        if self.glintLayer.animation(forKey: MechagramPlusNameLayer.animationKey) == nil {
            let distance = self.textSize.width + 80.0
            let animation = CAKeyframeAnimation(keyPath: "transform.translation.x")
            animation.values = [0.0, distance, distance]
            animation.keyTimes = [0.0, 0.35, 1.0]
            animation.duration = 4.0
            animation.repeatCount = .infinity
            animation.isRemovedOnCompletion = false
            self.glintLayer.add(animation, forKey: MechagramPlusNameLayer.animationKey)
        }
    }
}

/// The subscriber's mark: the Mechagram logo.
public enum MechagramPlusBadge {
    private static func render(side: CGFloat, inset: CGFloat) -> UIImage? {
        guard let image = UIImage(bundleImageName: "Premium/MechagramPlus") else {
            return nil
        }
        return generateImage(CGSize(width: side, height: side), rotatedContext: { size, context in
            context.clear(CGRect(origin: CGPoint(), size: size))
            context.interpolationQuality = .high
            UIGraphicsPushContext(context)
            image.draw(in: CGRect(origin: CGPoint(), size: size).insetBy(dx: inset, dy: inset))
            UIGraphicsPopContext()
        })
    }

    /// In the place of the Premium star beside a name (20 pt with its margins).
    public static let status: UIImage? = render(side: 20.0, inset: 1.5)
    /// In a line of text.
    static let inline: UIImage? = render(side: 16.0, inset: 0.0)?.withRenderingMode(.alwaysOriginal)
    public static let profile: UIImage? = render(side: 24.0, inset: 0.0)
    public static let large: UIImage? = render(side: 64.0, inset: 0.0)
    /// On top of the subscription's screen.
    public static let hero: UIImage? = render(side: 128.0, inset: 0.0)
    public static let settings: UIImage? = generateImage(CGSize(width: 30.0, height: 30.0), rotatedContext: { size, context in
        let bounds = CGRect(origin: CGPoint(), size: size)
        context.clear(bounds)
        UIGraphicsPushContext(context)
        UIColor(rgb: 0xf3ebff).setFill()
        UIBezierPath(roundedRect: bounds, cornerRadius: 8.0).fill()
        UIImage(bundleImageName: "Premium/MechagramPlus")?.draw(in: bounds.insetBy(dx: 4.0, dy: 4.0))
        UIGraphicsPopContext()
    })

    /// `text` with the mark at its end, where the mark's own place is taken by another one.
    public static func appended(to text: NSAttributedString, font: UIFont) -> NSAttributedString {
        guard let image = MechagramPlusBadge.inline else {
            return text
        }
        let result = NSMutableAttributedString(attributedString: text)
        result.append(NSAttributedString(string: "\u{00a0}", attributes: [.font: font]))
        // `TextNode` draws the picture in the place of the letter, which only gives it its width.
        result.append(NSAttributedString(string: "W", attributes: [.font: font, .foregroundColor: UIColor.white, .attachment: image]))
        return result
    }
}

/// What a tap on the mark says. `more` opens the subscription's screen.
public func presentMechagramPlusInfo(context: AccountContext, name: String?, more: (() -> Void)? = nil) {
    let text: String
    if let name, !name.isEmpty {
        text = "\(name) — подписчик Mechagram Premium."
    } else {
        text = "Подписчик Mechagram Premium."
    }
    let alert = UIAlertController(title: "Mechagram Premium", message: text, preferredStyle: .alert)
    if let more {
        alert.addAction(UIAlertAction(title: "Подробнее", style: .default, handler: { _ in
            more()
        }))
    }
    alert.addAction(UIAlertAction(title: "Ок", style: .cancel, handler: nil))
    context.sharedContext.applicationBindings.presentNativeController(alert)
}
