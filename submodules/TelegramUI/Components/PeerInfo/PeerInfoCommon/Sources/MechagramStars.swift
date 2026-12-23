import Foundation
import UIKit
import Display
import AppBundle
import TelegramPresentationData

/// The Stars icon of the app (not the emoji), `side` points wide.
public func mechagramStarIcon(side: CGFloat) -> UIImage? {
    // The 24 pt icon blurs when drawn larger.
    guard let image = UIImage(bundleImageName: side > 24.0 ? "Premium/Stars/BalanceStar" : "Premium/Stars/StarLarge") else {
        return nil
    }
    return generateImage(CGSize(width: side, height: side), rotatedContext: { size, context in
        context.clear(CGRect(origin: CGPoint(), size: size))
        UIGraphicsPushContext(context)
        image.draw(in: CGRect(origin: CGPoint(), size: size))
        UIGraphicsPopContext()
    })
}

/// `text` with every "*" drawn as the Stars icon, sized to the font.
public func mechagramStarsText(_ text: String, font: UIFont, color: UIColor, alignment: NSTextAlignment = .natural) -> NSAttributedString {
    let paragraph = NSMutableParagraphStyle()
    paragraph.alignment = alignment
    let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color, .paragraphStyle: paragraph]
    let result = NSMutableAttributedString()
    let side = ceil(font.pointSize * 1.1)
    let icon = mechagramStarIcon(side: side)
    for (index, part) in text.components(separatedBy: "*").enumerated() {
        if index != 0, let icon {
            let attachment = NSTextAttachment()
            attachment.image = icon
            // Centred on the capital letters, as the digits next to it.
            attachment.bounds = CGRect(x: 0.0, y: (font.capHeight - side) / 2.0, width: side, height: side)
            let star = NSMutableAttributedString(attachment: attachment)
            star.addAttributes(attributes, range: NSRange(location: 0, length: star.length))
            result.append(star)
        }
        result.append(NSAttributedString(string: part, attributes: attributes))
    }
    return result
}

/// "1 звезда", "3 звезды", "20 звёзд": for system alerts, which draw no icons.
public func mechagramStarsCount(_ count: Int64) -> String {
    let word: String
    let lastTwo = count % 100
    if lastTwo >= 11 && lastTwo <= 14 {
        word = "звёзд"
    } else if count % 10 == 1 {
        word = "звезда"
    } else if count % 10 >= 2 && count % 10 <= 4 {
        word = "звезды"
    } else {
        word = "звёзд"
    }
    return "\(presentationStringsFormattedNumber(count, " ")) \(word)"
}

/// The signed sign-in data of a web view URL. Our server puts it in the query, Telegram's in the fragment.
public func mechagramSignedData(webViewUrl: String) -> String? {
    let prefix = "tgWebAppData="
    for part in webViewUrl.components(separatedBy: CharacterSet(charactersIn: "?#&")) where part.hasPrefix(prefix) {
        return String(part.dropFirst(prefix.count)).removingPercentEncoding
    }
    return nil
}
