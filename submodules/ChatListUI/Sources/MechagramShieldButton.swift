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

/// Opens the Mechagram Shield Mini App: "mod" is the moderators' panel, "r<userId>" the report form.
public func mechagramOpenShield(context: AccountContext, startParam: String, navigationController: NavigationController?) {
    let presentationData = context.sharedContext.currentPresentationData.with { $0 }
    context.sharedContext.openExternalUrl(context: context, urlContext: .generic, url: "https://t.me/MechaShield_bot/app?startapp=\(startParam)", forceExternal: false, presentationData: presentationData, navigationController: navigationController, dismissInput: {})
}

/// The chat list header's shield button for moderators (left of the story and compose buttons), or nil.
public func mechagramShieldHeaderButton(context: AccountContext, navigationController: @escaping () -> NavigationController?) -> NavigationBarComponent.Button? {
    if !mechagramIsShieldModerator(context: context) {
        return nil
    }
    return NavigationBarComponent.Button(id: "mechagram_shield",
        content: .icon(imageName: "Chat/Context Menu/AntiSpam"),
        action: { _ in
            mechagramOpenShield(context: context, startParam: "mod", navigationController: navigationController())
        },
        accessibilityLabel: "Модерация"
    )
}
