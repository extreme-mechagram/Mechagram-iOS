import Foundation
import UIKit
import Display
import SwiftSignalKit
import TelegramCore
import AccountContext
import NavigationBarComponent

/// Mechagram Shield: whether the server marked this account as a moderator (appConfig
/// `mechagram_shield_moderator`, set per user by the server).
public func mechagramIsShieldModerator(context: AccountContext) -> Bool {
    guard let data = context.currentAppConfiguration.with({ $0 }).data else {
        return false
    }
    if let value = data["mechagram_shield_moderator"] as? Bool {
        return value
    }
    if let value = data["mechagram_shield_moderator"] as? Double {
        return value != 0.0
    }
    return false
}

private struct ShieldCounterState {
    var count = 0
    var loadedAt: Double = 0.0
}

private var shieldCounters: [EnginePeer.Id: ShieldCounterState] = [:]
private var shieldImageCache: (key: String, image: UIImage)?

/// The shield icon in the navigation bar's button color, with a red counter of new reports when there are any.
private func shieldHeaderImage(context: AccountContext, count: Int) -> UIImage? {
    let presentationData = context.sharedContext.currentPresentationData.with { $0 }
    let color = presentationData.theme.rootController.navigationBar.buttonColor
    // The same image while the count and color stay, so the header does not see a changed button.
    let key = "\(count) \(color.argb)"
    if let cached = shieldImageCache, cached.key == key {
        return cached.image
    }
    guard let icon = generateTintedImage(image: UIImage(bundleImageName: "Chat/Context Menu/AntiSpam"), color: color) else {
        return nil
    }
    let text = count > 99 ? "99+" : "\(count)"
    let font = UIFont.systemFont(ofSize: 11.0, weight: .semibold)
    let textSize = (text as NSString).size(withAttributes: [.font: font])
    let badgeHeight: CGFloat = 16.0
    let badgeWidth = max(badgeHeight, ceil(textSize.width) + 8.0)
    let size = CGSize(width: icon.size.width + badgeWidth / 2.0, height: icon.size.height + badgeHeight / 2.0)
    let renderer = UIGraphicsImageRenderer(size: size)
    let image = renderer.image { _ in
        icon.draw(at: CGPoint(x: 0.0, y: badgeHeight / 2.0))
        let badgeRect = CGRect(x: size.width - badgeWidth, y: 0.0, width: badgeWidth, height: badgeHeight)
        UIColor.systemRed.setFill()
        UIBezierPath(roundedRect: badgeRect, cornerRadius: badgeHeight / 2.0).fill()
        (text as NSString).draw(at: CGPoint(x: badgeRect.midX - textSize.width / 2.0, y: badgeRect.midY - textSize.height / 2.0), withAttributes: [.font: font, .foregroundColor: UIColor.white])
    }
    shieldImageCache = (key, image)
    return image
}

/// The chat list header's shield button for moderators (left of the story and compose buttons), or nil.
/// New reports show as a counter on it: the hidden bot writes to nobody. The count is refreshed at most
/// every 30 seconds when the header is rebuilt.
public func mechagramShieldHeaderButton(context: AccountContext, navigationController: @escaping () -> NavigationController?) -> NavigationBarComponent.Button? {
    if !mechagramIsShieldModerator(context: context) {
        return nil
    }
    let accountId = context.account.peerId
    let state = shieldCounters[accountId] ?? ShieldCounterState()
    let now = CFAbsoluteTimeGetCurrent()
    if now - state.loadedAt > 30.0 {
        var updated = state
        updated.loadedAt = now
        shieldCounters[accountId] = updated
        mechagramShieldNewReportsCount(context: context, completion: { count in
            if let count {
                shieldCounters[accountId]?.count = count
            }
        })
    }
    let content: NavigationBarComponent.Button.Content
    if state.count > 0, let image = shieldHeaderImage(context: context, count: state.count) {
        content = .image(image)
    } else {
        content = .icon(imageName: "Chat/Context Menu/AntiSpam")
    }
    return NavigationBarComponent.Button(id: "mechagram_shield",
        content: content,
        action: { _ in
            shieldCounters[accountId]?.loadedAt = 0.0
            mechagramOpenShield(context: context, startParam: "mod", navigationController: navigationController())
        },
        accessibilityLabel: state.count > 0 ? "Модерация, новых жалоб: \(state.count)" : "Модерация"
    )
}
