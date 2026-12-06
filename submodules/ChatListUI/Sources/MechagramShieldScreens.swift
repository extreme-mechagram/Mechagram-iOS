import Foundation
import UIKit
import QuickLook
import Display
import SwiftSignalKit
import TelegramCore
import AccountContext
import TelegramPresentationData

// Mechagram Shield as native screens: the report form, the moderators' panel and one case.
// The hidden bot @MechaShield_bot only signs requests: the app fetches the bot app's signed
// launch data with messages.requestAppWebView (nothing is shown) and sends it as X-Init-Data.

private let shieldApiBase = "https://mechagram.dev/shield-PNgSAyAUNaQA1v/api/"
private let shieldBotUsername = "MechaShield_bot"
private let shieldMaxFiles = 6
private let shieldMaxFileBytes = 10 * 1024 * 1024

private let shieldCategories: [(String, String)] = [
    ("scam", "Мошенничество / скам"),
    ("spam", "Спам / реклама"),
    ("abuse", "Оскорбления / угрозы"),
    ("fake", "Выдаёт себя за другого"),
    ("adult", "18+ / шок-контент"),
    ("other", "Другое")
]

// MARK: - API

private final class ShieldOnce {
    var fired = false
}

private enum MechagramShieldAPI {
    private struct Cached {
        let data: String
        let date: Date
    }

    private static var cache: [EnginePeer.Id: Cached] = [:]
    private static var waiting: [EnginePeer.Id: [(String?, String?) -> Void]] = [:]

    static func initData(context: AccountContext, force: Bool, completion: @escaping (String?, String?) -> Void) {
        let accountId = context.account.peerId
        if !force, let cached = MechagramShieldAPI.cache[accountId], Date().timeIntervalSince(cached.date) < 3600.0 {
            completion(cached.data, nil)
            return
        }
        if MechagramShieldAPI.waiting[accountId] != nil {
            MechagramShieldAPI.waiting[accountId]?.append(completion)
            return
        }
        MechagramShieldAPI.waiting[accountId] = [completion]

        let once = ShieldOnce()
        let finish: (String?) -> Void = { data in
            if once.fired {
                return
            }
            once.fired = true
            if let data {
                MechagramShieldAPI.cache[accountId] = Cached(data: data, date: Date())
            }
            let list = MechagramShieldAPI.waiting[accountId] ?? []
            MechagramShieldAPI.waiting[accountId] = nil
            for f in list {
                f(data, data == nil ? "Сервис модерации недоступен" : nil)
            }
        }

        let signal = context.engine.peers.resolvePeerByName(name: shieldBotUsername, referrer: nil)
        |> mapToSignal { result -> Signal<EnginePeer?, NoError> in
            if case let .result(peer) = result {
                return .single(peer)
            }
            return .complete()
        }
        |> take(1)
        |> castError(RequestWebViewError.self)
        |> mapToSignal { peer -> Signal<RequestWebViewResult?, RequestWebViewError> in
            guard let peer else {
                return .single(nil)
            }
            return context.engine.messages.requestAppWebView(peerId: peer.id, appReference: .shortName(peerId: peer.id, shortName: "app"), payload: nil, themeParams: nil, compact: false, fullscreen: false, allowWrite: false)
            |> map { result -> RequestWebViewResult? in
                return result
            }
        }
        |> deliverOnMainQueue
        let _ = signal.startStandalone(next: { result in
            finish(result.flatMap { MechagramShieldAPI.extractInitData($0.url) })
        }, error: { _ in
            finish(nil)
        }, completed: {
            finish(nil)
        })
    }

    static func extractInitData(_ url: String) -> String? {
        guard let range = url.range(of: "tgWebAppData=") else {
            return nil
        }
        var value = url[range.upperBound...]
        if let end = value.firstIndex(where: { $0 == "&" || $0 == "#" }) {
            value = value[..<end]
        }
        return String(value).removingPercentEncoding
    }

    static func request(context: AccountContext, path: String, method: String = "GET", body: Data? = nil, contentType: String? = nil, retried: Bool = false, completion: @escaping (Data?, String?) -> Void) {
        MechagramShieldAPI.initData(context: context, force: retried, completion: { initData, authError in
            guard let initData, let url = URL(string: shieldApiBase + path) else {
                completion(nil, authError ?? "Сервис модерации недоступен")
                return
            }
            var urlRequest = URLRequest(url: url)
            urlRequest.httpMethod = method
            urlRequest.timeoutInterval = body == nil ? 30.0 : 120.0
            urlRequest.setValue(initData, forHTTPHeaderField: "X-Init-Data")
            if let contentType {
                urlRequest.setValue(contentType, forHTTPHeaderField: "Content-Type")
            }
            urlRequest.httpBody = body
            URLSession.shared.dataTask(with: urlRequest, completionHandler: { responseData, response, networkError in
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                DispatchQueue.main.async {
                    if status == 401 && !retried {
                        MechagramShieldAPI.request(context: context, path: path, method: method, body: body, contentType: contentType, retried: true, completion: completion)
                        return
                    }
                    if networkError != nil || status == 0 {
                        completion(nil, "Нет соединения с сервером")
                        return
                    }
                    if status >= 400 {
                        var message = "Ошибка \(status)"
                        if let responseData, let json = (try? JSONSerialization.jsonObject(with: responseData)) as? [String: Any], let text = json["error"] as? String, !text.isEmpty {
                            message = text
                        }
                        completion(nil, message)
                        return
                    }
                    completion(responseData ?? Data(), nil)
                }
            }).resume()
        })
    }

    static func json(context: AccountContext, path: String, method: String = "GET", body: Data? = nil, contentType: String? = nil, completion: @escaping ([String: Any]?, String?) -> Void) {
        MechagramShieldAPI.request(context: context, path: path, method: method, body: body, contentType: contentType, completion: { data, error in
            guard let data else {
                completion(nil, error)
                return
            }
            guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
                completion(nil, "Не удалось прочитать ответ")
                return
            }
            completion(object, nil)
        })
    }
}

// MARK: - Formatting

private func shieldInt(_ value: Any?) -> Int64 {
    return (value as? NSNumber)?.int64Value ?? 0
}

private func shieldString(_ value: Any?) -> String {
    return value as? String ?? ""
}

private func shieldCaseNo(_ id: Int64) -> String {
    return String(format: "Дело %04lld", id)
}

private func shieldStatusTitle(_ status: String) -> String {
    switch status {
    case "new":
        return "Новая"
    case "in_work":
        return "В работе"
    case "resolved":
        return "Решено"
    case "rejected":
        return "Отклонена"
    default:
        return status
    }
}

private func shieldDate(_ iso: Any?) -> String {
    guard let iso = iso as? String, iso.count >= 19 else {
        return ""
    }
    let parser = DateFormatter()
    parser.locale = Locale(identifier: "en_US_POSIX")
    parser.timeZone = TimeZone(identifier: "UTC")
    parser.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
    guard let date = parser.date(from: String(iso.prefix(19))) else {
        return ""
    }
    let ago = Date().timeIntervalSince(date)
    if ago < 60.0 {
        return "только что"
    }
    if ago < 3600.0 {
        return "\(Int(ago / 60.0)) мин назад"
    }
    let out = DateFormatter()
    out.locale = Locale(identifier: "ru_RU")
    out.dateFormat = ago < 86400.0 ? "HH:mm" : "d MMM, HH:mm"
    return out.string(from: date)
}

private func shieldUserLine(_ user: Any?) -> String {
    guard let user = user as? [String: Any] else {
        return ""
    }
    let name = shieldString(user["name"])
    let username = shieldString(user["username"])
    return username.isEmpty ? name : "\(name) · @\(username)"
}

private func shieldFilesCount(_ n: Int) -> String {
    let mod10 = n % 10
    let mod100 = n % 100
    if mod10 == 1 && mod100 != 11 {
        return "\(n) файл"
    }
    if mod10 >= 2 && mod10 <= 4 && (mod100 < 12 || mod100 > 14) {
        return "\(n) файла"
    }
    return "\(n) файлов"
}

// MARK: - Presenting

private func shieldNavigation(context: AccountContext, root: UIViewController) -> UINavigationController {
    let presentationData = context.sharedContext.currentPresentationData.with { $0 }
    let navigation = UINavigationController(rootViewController: root)
    navigation.overrideUserInterfaceStyle = presentationData.theme.overallDarkAppearance ? .dark : .light
    navigation.view.tintColor = presentationData.theme.list.itemAccentColor
    navigation.modalPresentationStyle = .pageSheet
    return navigation
}

private func shieldPresent(_ controller: UIViewController, navigationController: NavigationController?) {
    var top: UIViewController? = navigationController?.view.window?.rootViewController
    while let presented = top?.presentedViewController {
        top = presented
    }
    top?.present(controller, animated: true, completion: nil)
}

/// Opens Mechagram Shield natively: "mod" is the moderators' panel, "r<userId>" the report form for that user.
public func mechagramOpenShield(context: AccountContext, startParam: String, navigationController: NavigationController?) {
    if startParam.hasPrefix("r"), let id = Int64(startParam.dropFirst()) {
        let peerId = EnginePeer.Id(namespace: Namespaces.Peer.CloudUser, id: EnginePeer.Id.Id._internalFromInt64Value(id))
        let controller = MechagramShieldReportController(context: context, peerId: peerId)
        shieldPresent(shieldNavigation(context: context, root: controller), navigationController: navigationController)
    } else {
        let controller = MechagramShieldPanelController(context: context)
        shieldPresent(shieldNavigation(context: context, root: controller), navigationController: navigationController)
    }
}

/// Number of new reports for a moderator, for the counter on the shield; nil for others and on errors.
public func mechagramShieldNewReportsCount(context: AccountContext, completion: @escaping (Int?) -> Void) {
    MechagramShieldAPI.json(context: context, path: "me", completion: { json, _ in
        guard let json, shieldString(json["role"]) != "user", !shieldString(json["role"]).isEmpty else {
            completion(nil)
            return
        }
        let counts = json["counts"] as? [String: Any]
        completion(Int(shieldInt(counts?["new"])))
    })
}

// MARK: - Table model

private enum ShieldButtonKind {
    case primary
    case secondary
    case danger
    case quiet
}

private struct ShieldRow {
    enum Kind {
        case info
        case multiline
        case check(Bool)
        case button(ShieldButtonKind)
        case navigation
        case value(String)
        case media(UIImage?)
    }

    var kind: Kind
    var text: String
    var secondary: String?
    var action: (() -> Void)?

    init(_ kind: Kind, _ text: String, secondary: String? = nil, action: (() -> Void)? = nil) {
        self.kind = kind
        self.text = text
        self.secondary = secondary
        self.action = action
    }
}

private struct ShieldSection {
    var header: String?
    var footer: String?
    var rows: [ShieldRow]
    var input: ShieldInput?

    init(header: String? = nil, footer: String? = nil, rows: [ShieldRow] = [], input: ShieldInput? = nil) {
        self.header = header
        self.footer = footer
        self.rows = rows
        self.input = input
    }
}

private enum ShieldInput {
    case description
    case note
}

private final class ShieldTextViewCell: UITableViewCell, UITextViewDelegate {
    let textView = UITextView()
    let placeholder = UILabel()
    var onChange: ((String) -> Void)?

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        self.selectionStyle = .none
        self.textView.font = UIFont.systemFont(ofSize: 17.0)
        self.textView.backgroundColor = .clear
        self.textView.isScrollEnabled = false
        self.textView.textContainerInset = UIEdgeInsets(top: 12.0, left: 12.0, bottom: 12.0, right: 12.0)
        self.textView.delegate = self
        self.textView.translatesAutoresizingMaskIntoConstraints = false
        self.contentView.addSubview(self.textView)
        self.placeholder.font = UIFont.systemFont(ofSize: 17.0)
        self.placeholder.textColor = .placeholderText
        self.placeholder.numberOfLines = 0
        self.placeholder.translatesAutoresizingMaskIntoConstraints = false
        self.contentView.addSubview(self.placeholder)
        NSLayoutConstraint.activate([
            self.textView.topAnchor.constraint(equalTo: self.contentView.topAnchor),
            self.textView.bottomAnchor.constraint(equalTo: self.contentView.bottomAnchor),
            self.textView.leadingAnchor.constraint(equalTo: self.contentView.leadingAnchor),
            self.textView.trailingAnchor.constraint(equalTo: self.contentView.trailingAnchor),
            self.textView.heightAnchor.constraint(greaterThanOrEqualToConstant: 120.0),
            self.placeholder.topAnchor.constraint(equalTo: self.contentView.topAnchor, constant: 12.0),
            self.placeholder.leadingAnchor.constraint(equalTo: self.contentView.leadingAnchor, constant: 17.0),
            self.placeholder.trailingAnchor.constraint(equalTo: self.contentView.trailingAnchor, constant: -17.0)
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func textViewDidChange(_ textView: UITextView) {
        self.placeholder.isHidden = !textView.text.isEmpty
        self.onChange?(textView.text)
        if let tableView = self.superview as? UITableView ?? self.superview?.superview as? UITableView {
            UIView.performWithoutAnimation {
                tableView.beginUpdates()
                tableView.endUpdates()
            }
        }
    }
}

private final class ShieldTextFieldCell: UITableViewCell, UITextFieldDelegate {
    let textField = UITextField()
    var onChange: ((String) -> Void)?

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        self.selectionStyle = .none
        self.textField.font = UIFont.systemFont(ofSize: 17.0)
        self.textField.clearButtonMode = .whileEditing
        self.textField.returnKeyType = .done
        self.textField.delegate = self
        self.textField.addTarget(self, action: #selector(self.changed), for: .editingChanged)
        self.textField.translatesAutoresizingMaskIntoConstraints = false
        self.contentView.addSubview(self.textField)
        NSLayoutConstraint.activate([
            self.textField.topAnchor.constraint(equalTo: self.contentView.topAnchor),
            self.textField.bottomAnchor.constraint(equalTo: self.contentView.bottomAnchor),
            self.textField.leadingAnchor.constraint(equalTo: self.contentView.leadingAnchor, constant: 16.0),
            self.textField.trailingAnchor.constraint(equalTo: self.contentView.trailingAnchor, constant: -16.0),
            self.textField.heightAnchor.constraint(equalToConstant: 48.0)
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    @objc private func changed() {
        self.onChange?(self.textField.text ?? "")
    }

    func textFieldShouldReturn(_ textField: UITextField) -> Bool {
        textField.resignFirstResponder()
        return true
    }
}

private class ShieldTableController: UITableViewController {
    let context: AccountContext
    var sections: [ShieldSection] = []
    var descriptionText = ""
    var noteText = ""
    var onDescriptionChange: (() -> Void)?

    init(context: AccountContext) {
        self.context = context
        super.init(style: .insetGrouped)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        self.tableView.keyboardDismissMode = .interactive
        self.tableView.register(UITableViewCell.self, forCellReuseIdentifier: "row")
        self.tableView.register(ShieldTextViewCell.self, forCellReuseIdentifier: "description")
        self.tableView.register(ShieldTextFieldCell.self, forCellReuseIdentifier: "note")
    }

    func setSections(_ sections: [ShieldSection]) {
        self.sections = sections
        self.tableView.reloadData()
    }

    func showError(_ text: String) {
        let alert = UIAlertController(title: nil, message: text, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "OK", style: .default, handler: nil))
        self.present(alert, animated: true, completion: nil)
    }

    @objc func closePressed() {
        self.dismiss(animated: true, completion: nil)
    }

    override func numberOfSections(in tableView: UITableView) -> Int {
        return self.sections.count
    }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        let item = self.sections[section]
        return item.input != nil ? 1 : item.rows.count
    }

    override func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? {
        return self.sections[section].header
    }

    override func tableView(_ tableView: UITableView, titleForFooterInSection section: Int) -> String? {
        return self.sections[section].footer
    }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let section = self.sections[indexPath.section]
        if let input = section.input {
            switch input {
            case .description:
                let cell = tableView.dequeueReusableCell(withIdentifier: "description", for: indexPath) as! ShieldTextViewCell
                cell.textView.text = self.descriptionText
                cell.placeholder.text = "Опишите, что произошло. Чем подробнее, тем быстрее разберёмся"
                cell.placeholder.isHidden = !self.descriptionText.isEmpty
                cell.onChange = { [weak self] text in
                    self?.descriptionText = text
                    self?.onDescriptionChange?()
                }
                return cell
            case .note:
                let cell = tableView.dequeueReusableCell(withIdentifier: "note", for: indexPath) as! ShieldTextFieldCell
                cell.textField.text = self.noteText
                cell.textField.placeholder = "Комментарий, необязательно"
                cell.onChange = { [weak self] text in
                    self?.noteText = text
                }
                return cell
            }
        }
        let row = section.rows[indexPath.row]
        let cell = tableView.dequeueReusableCell(withIdentifier: "row", for: indexPath)
        cell.accessoryType = .none
        cell.accessoryView = nil
        cell.selectionStyle = row.action != nil ? .default : .none
        var content = UIListContentConfiguration.subtitleCell()
        content.text = row.text
        content.secondaryText = row.secondary
        content.secondaryTextProperties.color = .secondaryLabel
        content.secondaryTextProperties.font = UIFont.systemFont(ofSize: 14.0)
        content.textToSecondaryTextVerticalPadding = 3.0
        switch row.kind {
        case .info:
            content.textProperties.font = UIFont.systemFont(ofSize: 17.0, weight: .semibold)
        case .multiline:
            content.textProperties.font = UIFont.systemFont(ofSize: 16.0)
            content.textProperties.numberOfLines = 0
        case let .check(on):
            cell.accessoryType = on ? .checkmark : .none
        case let .button(kind):
            content.textProperties.alignment = .center
            content.textProperties.font = UIFont.systemFont(ofSize: 17.0, weight: kind == .primary ? .semibold : .regular)
            switch kind {
            case .primary, .secondary:
                content.textProperties.color = tableView.tintColor
            case .danger:
                content.textProperties.color = .systemRed
            case .quiet:
                content.textProperties.color = .secondaryLabel
            }
        case .navigation:
            cell.accessoryType = .disclosureIndicator
            content.secondaryTextProperties.numberOfLines = 4
        case let .value(value):
            let label = UILabel()
            label.text = value
            label.textColor = .secondaryLabel
            label.font = UIFont.systemFont(ofSize: 17.0)
            label.sizeToFit()
            cell.accessoryView = label
        case let .media(image):
            content.image = image ?? UIImage(systemName: "photo")
            content.imageProperties.maximumSize = CGSize(width: 64.0, height: 64.0)
            content.imageProperties.cornerRadius = 8.0
            cell.accessoryType = .disclosureIndicator
        }
        cell.contentConfiguration = content
        return cell
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        let section = self.sections[indexPath.section]
        if section.input != nil || indexPath.row >= section.rows.count {
            return
        }
        section.rows[indexPath.row].action?()
    }
}

// MARK: - Report form

private struct ShieldPickedFile {
    let data: Data
    let mime: String
    let thumbnail: UIImage?
}

private final class MechagramShieldReportController: ShieldTableController, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
    private let peerId: EnginePeer.Id
    private var peer: EnginePeer?
    private var category: String?
    private var files: [ShieldPickedFile] = []
    private var sending = false

    init(context: AccountContext, peerId: EnginePeer.Id) {
        self.peerId = peerId
        super.init(context: context)
        self.title = "Жалоба"
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        self.navigationItem.leftBarButtonItem = UIBarButtonItem(title: "Отмена", style: .plain, target: self, action: #selector(self.closePressed))
        self.navigationItem.rightBarButtonItem = UIBarButtonItem(title: "Отправить", style: .done, target: self, action: #selector(self.sendPressed))
        self.onDescriptionChange = { [weak self] in
            self?.updateSendButton()
        }
        let _ = (self.context.engine.data.get(TelegramEngine.EngineData.Item.Peer.Peer(id: self.peerId))
        |> deliverOnMainQueue).startStandalone(next: { [weak self] peer in
            guard let self else {
                return
            }
            self.peer = peer
            self.rebuild()
        })
        self.rebuild()
    }

    private func rebuild() {
        var targetLine = "ID \(self.peerId.id._internalGetInt64Value())"
        if let addressName = self.peer?.addressName, !addressName.isEmpty {
            targetLine = "@\(addressName) · " + targetLine
        }
        var sections: [ShieldSection] = []
        sections.append(ShieldSection(header: "На кого", rows: [ShieldRow(.info, self.peer?.debugDisplayTitle ?? "Пользователь", secondary: targetLine)]))
        sections.append(ShieldSection(header: "Причина", rows: shieldCategories.map { item in
            return ShieldRow(.check(self.category == item.0), item.1, action: { [weak self] in
                self?.category = item.0
                self?.rebuild()
            })
        }))
        sections.append(ShieldSection(header: "Что случилось", input: .description))
        var evidence: [ShieldRow] = []
        for (index, file) in self.files.enumerated() {
            evidence.append(ShieldRow(.media(file.thumbnail), file.mime.hasPrefix("video/") ? "Видео" : "Фото", secondary: "Нажмите, чтобы убрать", action: { [weak self] in
                guard let self, index < self.files.count else {
                    return
                }
                self.files.remove(at: index)
                self.rebuild()
            }))
        }
        if self.files.count < shieldMaxFiles {
            evidence.append(ShieldRow(.button(.secondary), self.files.isEmpty ? "Добавить фото или видео" : "Добавить ещё", action: { [weak self] in
                self?.pickMedia()
            }))
        }
        sections.append(ShieldSection(header: "Доказательства", footer: "Скриншоты переписки помогают модераторам. До 6 файлов, каждый до 10 МБ", rows: evidence))
        sections.append(ShieldSection(rows: [ShieldRow(.button(.primary), self.sending ? "Отправляем…" : "Отправить жалобу", action: { [weak self] in
            self?.sendPressed()
        })]))
        self.setSections(sections)
        self.updateSendButton()
    }

    private func updateSendButton() {
        let ready = self.category != nil && self.descriptionText.trimmingCharacters(in: .whitespacesAndNewlines).count >= 10 && !self.sending
        self.navigationItem.rightBarButtonItem?.isEnabled = ready
    }

    private func pickMedia() {
        guard UIImagePickerController.isSourceTypeAvailable(.photoLibrary) else {
            return
        }
        let picker = UIImagePickerController()
        picker.sourceType = .photoLibrary
        picker.mediaTypes = ["public.image", "public.movie"]
        picker.videoExportPreset = "AVAssetExportPresetPassthrough"
        picker.delegate = self
        self.present(picker, animated: true, completion: nil)
    }

    func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
        picker.dismiss(animated: true, completion: nil)
    }

    func imagePickerController(_ picker: UIImagePickerController, didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
        picker.dismiss(animated: true, completion: nil)
        var picked: ShieldPickedFile?
        if let url = info[.mediaURL] as? URL, let data = try? Data(contentsOf: url) {
            let mime = url.pathExtension.lowercased() == "mov" ? "video/quicktime" : "video/mp4"
            picked = ShieldPickedFile(data: data, mime: mime, thumbnail: UIImage(systemName: "video"))
        } else if let image = info[.originalImage] as? UIImage, let data = image.jpegData(compressionQuality: 0.85) {
            picked = ShieldPickedFile(data: data, mime: "image/jpeg", thumbnail: image)
        }
        guard let picked else {
            return
        }
        if picked.data.count > shieldMaxFileBytes {
            self.showError("Файл больше 10 МБ, выберите другой")
            return
        }
        self.files.append(picked)
        self.rebuild()
    }

    @objc private func sendPressed() {
        if self.sending {
            return
        }
        guard let category = self.category else {
            self.showError("Выберите причину жалобы")
            return
        }
        let description = self.descriptionText.trimmingCharacters(in: .whitespacesAndNewlines)
        if description.count < 10 {
            self.showError("Опишите жалобу подробнее, хотя бы 10 символов")
            return
        }
        self.view.endEditing(true)
        self.sending = true
        self.rebuild()

        let boundary = "mechagram-\(UUID().uuidString)"
        var body = Data()
        func field(_ name: String, _ value: String) {
            body.append("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n".data(using: .utf8)!)
        }
        field("target_id", "\(self.peerId.id._internalGetInt64Value())")
        field("category", category)
        field("description", description)
        for (index, file) in self.files.enumerated() {
            body.append("--\(boundary)\r\nContent-Disposition: form-data; name=\"files\"; filename=\"file\(index)\"\r\nContent-Type: \(file.mime)\r\n\r\n".data(using: .utf8)!)
            body.append(file.data)
            body.append("\r\n".data(using: .utf8)!)
        }
        body.append("--\(boundary)--\r\n".data(using: .utf8)!)

        MechagramShieldAPI.json(context: self.context, path: "report", method: "POST", body: body, contentType: "multipart/form-data; boundary=\(boundary)", completion: { [weak self] _, error in
            guard let self else {
                return
            }
            self.sending = false
            if let error {
                self.rebuild()
                self.showError(error)
                return
            }
            let alert = UIAlertController(title: "Жалоба отправлена", message: "Модераторы рассмотрят её в ближайшее время", preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: "OK", style: .default, handler: { [weak self] _ in
                self?.dismiss(animated: true, completion: nil)
            }))
            self.present(alert, animated: true, completion: nil)
        })
    }
}

// MARK: - Moderators' panel

private final class MechagramShieldPanelController: ShieldTableController {
    private var currentTab = "new"
    private var role = "user"
    private var counts: [String: Any] = [:]
    private var loadToken = 0
    private let segmented = UISegmentedControl()

    override init(context: AccountContext) {
        super.init(context: context)
        self.title = "Модерация"
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        self.navigationItem.leftBarButtonItem = UIBarButtonItem(title: "Закрыть", style: .plain, target: self, action: #selector(self.closePressed))
        self.segmented.addTarget(self, action: #selector(self.tabChanged), for: .valueChanged)
        self.navigationItem.titleView = self.segmented
        self.refreshControl = UIRefreshControl()
        self.refreshControl?.addTarget(self, action: #selector(self.pulled), for: .valueChanged)
        self.updateTabs()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        self.reload()
    }

    private var tabKeys: [String] {
        return self.role == "owner" ? ["new", "work", "closed", "logs"] : ["new", "work", "closed"]
    }

    private func updateTabs() {
        let titles: [String: String] = ["new": "Новые", "work": "В работе", "closed": "Закрытые", "logs": "Логи"]
        self.segmented.removeAllSegments()
        for (index, key) in self.tabKeys.enumerated() {
            var title = titles[key] ?? key
            let n = key == "new" ? shieldInt(self.counts["new"]) : key == "work" ? shieldInt(self.counts["in_work"]) : 0
            if n > 0 {
                title += " \(n)"
            }
            self.segmented.insertSegment(withTitle: title, at: index, animated: false)
        }
        self.segmented.selectedSegmentIndex = self.tabKeys.firstIndex(of: self.currentTab) ?? 0
        self.segmented.sizeToFit()
    }

    @objc private func tabChanged() {
        let keys = self.tabKeys
        if self.segmented.selectedSegmentIndex >= 0 && self.segmented.selectedSegmentIndex < keys.count {
            self.currentTab = keys[self.segmented.selectedSegmentIndex]
            self.setSections([])
            self.reload()
        }
    }

    @objc private func pulled() {
        self.reload()
    }

    private func reload() {
        self.loadToken += 1
        let token = self.loadToken
        MechagramShieldAPI.json(context: self.context, path: "me", completion: { [weak self] me, error in
            guard let self, token == self.loadToken else {
                return
            }
            if let me {
                self.role = shieldString(me["role"])
                self.counts = me["counts"] as? [String: Any] ?? [:]
                if !self.tabKeys.contains(self.currentTab) {
                    self.currentTab = "new"
                }
                self.updateTabs()
            }
            if let error {
                self.finish(error: error)
                return
            }
            if self.role == "user" || self.role.isEmpty {
                self.finish(error: "Панель доступна только модераторам")
                return
            }
            let path = self.currentTab == "logs" ? "logs" : "reports?status=\(self.currentTab)"
            MechagramShieldAPI.json(context: self.context, path: path, completion: { [weak self] json, error in
                guard let self, token == self.loadToken else {
                    return
                }
                if let error {
                    self.finish(error: error)
                } else if let json {
                    self.refreshControl?.endRefreshing()
                    if self.currentTab == "logs" {
                        self.showLogs(json)
                    } else {
                        self.showReports(json["reports"] as? [[String: Any]] ?? [])
                    }
                }
            })
        })
    }

    private func finish(error: String) {
        self.refreshControl?.endRefreshing()
        self.setSections([ShieldSection(footer: error)])
    }

    private func showReports(_ reports: [[String: Any]]) {
        if reports.isEmpty {
            let empty = self.currentTab == "new" ? "Новых жалоб нет" : self.currentTab == "work" ? "В работе ничего нет" : "Закрытых жалоб пока нет"
            self.setSections([ShieldSection(footer: empty)])
            return
        }
        var rows: [ShieldRow] = []
        for r in reports {
            let id = shieldInt(r["id"])
            var lines: [String] = []
            lines.append("\(shieldCaseNo(id)) · \(shieldStatusTitle(shieldString(r["status"]))) · \(shieldDate(r["created_at"]))")
            lines.append("На: \(shieldUserLine(r["target"]))")
            lines.append(shieldString(r["description"]).replacingOccurrences(of: "\n", with: " "))
            var meta = "от \(shieldString((r["reporter"] as? [String: Any])?["name"]))"
            let media = Int(shieldInt(r["media_count"]))
            if media > 0 {
                meta += " · \(shieldFilesCount(media))"
            }
            if let assignee = r["assignee"] as? [String: Any] {
                meta += " · ведёт \(shieldString(assignee["name"]))"
            }
            lines.append(meta)
            rows.append(ShieldRow(.navigation, shieldString(r["category_title"]), secondary: lines.joined(separator: "\n"), action: { [weak self] in
                guard let self else {
                    return
                }
                self.navigationController?.pushViewController(MechagramShieldCaseController(context: self.context, reportId: id), animated: true)
            }))
        }
        self.setSections([ShieldSection(rows: rows)])
    }

    private func showLogs(_ json: [String: Any]) {
        var sections: [ShieldSection] = []
        let mods = json["mods"] as? [[String: Any]] ?? []
        if !mods.isEmpty {
            sections.append(ShieldSection(header: "Модераторы", rows: mods.map { m in
                return ShieldRow(.value("\(shieldInt(m["count"]))"), shieldUserLine(m["user"]))
            }))
        }
        let logs = json["logs"] as? [[String: Any]] ?? []
        if !logs.isEmpty {
            sections.append(ShieldSection(header: "Действия", rows: logs.map { l in
                let actor = shieldString((l["actor"] as? [String: Any])?["name"])
                var text = "\(actor) \(shieldString(l["action_title"]))"
                if let target = l["target"] as? [String: Any] {
                    text += " · \(shieldString(target["name"]))"
                }
                var meta = shieldDate(l["created_at"])
                let reportId = shieldInt(l["report_id"])
                if reportId > 0 {
                    meta += " · \(shieldCaseNo(reportId))"
                }
                let details = shieldString(l["details"])
                if !details.isEmpty {
                    meta += " · \(details)"
                }
                if reportId <= 0 {
                    return ShieldRow(.multiline, text, secondary: meta)
                }
                return ShieldRow(.navigation, text, secondary: meta, action: { [weak self] in
                    guard let self else {
                        return
                    }
                    self.navigationController?.pushViewController(MechagramShieldCaseController(context: self.context, reportId: reportId), animated: true)
                })
            }))
        }
        if sections.isEmpty {
            sections.append(ShieldSection(footer: "Действий пока не было"))
        }
        self.setSections(sections)
    }
}

// MARK: - One case

private final class ShieldPreviewSource: NSObject, QLPreviewControllerDataSource {
    let url: URL

    init(url: URL) {
        self.url = url
    }

    func numberOfPreviewItems(in controller: QLPreviewController) -> Int {
        return 1
    }

    func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> QLPreviewItem {
        return self.url as NSURL
    }
}

private final class MechagramShieldCaseController: ShieldTableController {
    private let reportId: Int64
    private var report: [String: Any]?
    private var images: [Int64: UIImage] = [:]
    private var requestedImages = Set<Int64>()
    private var busy = false
    private var previewSource: ShieldPreviewSource?

    init(context: AccountContext, reportId: Int64) {
        self.reportId = reportId
        super.init(context: context)
        self.title = shieldCaseNo(reportId)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        self.load()
    }

    private func load() {
        MechagramShieldAPI.json(context: self.context, path: "reports/\(self.reportId)", completion: { [weak self] json, error in
            guard let self else {
                return
            }
            if let error {
                self.setSections([ShieldSection(footer: error)])
                return
            }
            self.report = json
            self.rebuild()
        })
    }

    private func userRow(_ user: Any?, flags: Bool) -> ShieldRow {
        let u = user as? [String: Any] ?? [:]
        var meta = ""
        let username = shieldString(u["username"])
        if !username.isEmpty {
            meta += "@\(username) · "
        }
        meta += "ID \(shieldInt(u["id"]))"
        if flags {
            if (u["scam"] as? Bool) == true {
                meta += " · SCAM"
            }
            if (u["fake"] as? Bool) == true {
                meta += " · FAKE"
            }
            if (u["deleted"] as? Bool) == true {
                meta += " · удалён"
            }
        }
        return ShieldRow(.info, shieldString(u["name"]), secondary: meta)
    }

    private func rebuild() {
        guard let r = self.report else {
            return
        }
        let status = shieldString(r["status"])
        let open = status == "new" || status == "in_work"
        var sections: [ShieldSection] = []

        var headSecondary = "\(shieldStatusTitle(status)) · \(shieldDate(r["created_at"]))"
        if let assignee = r["assignee"] as? [String: Any] {
            headSecondary += " · ведёт \(shieldString(assignee["name"]))"
        }
        sections.append(ShieldSection(rows: [ShieldRow(.info, shieldString(r["category_title"]), secondary: headSecondary)]))

        let targetReports = shieldInt(r["target_reports"])
        sections.append(ShieldSection(header: targetReports > 1 ? "Нарушитель · жалоб на него: \(targetReports)" : "Нарушитель", rows: [self.userRow(r["target"], flags: true)]))

        var what: [ShieldRow] = [ShieldRow(.multiline, shieldString(r["description"]))]
        let media = r["media"] as? [[String: Any]] ?? []
        for (index, m) in media.enumerated() {
            let id = shieldInt(m["id"])
            let mime = shieldString(m["mime"])
            let video = mime.hasPrefix("video/")
            if !video {
                self.loadImage(id)
            }
            what.append(ShieldRow(.media(video ? UIImage(systemName: "video") : self.images[id]), video ? "Видео \(index + 1)" : "Фото \(index + 1)", secondary: "Открыть", action: { [weak self] in
                self?.openMedia(id: id, mime: mime)
            }))
        }
        sections.append(ShieldSection(header: "Что случилось", rows: what))
        sections.append(ShieldSection(header: "Отправитель", rows: [self.userRow(r["reporter"], flags: false)]))

        if open {
            sections.append(ShieldSection(header: "Решение", input: .note))
            var actions: [ShieldRow] = []
            if status == "new" {
                actions.append(self.actionRow("Взять в работу", .primary, "take"))
            } else {
                actions.append(self.actionRow("Решено", .primary, "resolve"))
            }
            actions.append(self.actionRow("Метка SCAM", .secondary, "scam"))
            actions.append(self.actionRow("Сбросить сессии", .secondary, "sessions"))
            if status == "new" {
                actions.append(self.actionRow("Решено", .secondary, "resolve"))
            }
            actions.append(ShieldRow(.button(.danger), "Снос аккаунта", action: { [weak self] in
                self?.askFreeze()
            }))
            actions.append(self.actionRow("Отклонить жалобу", .quiet, "reject"))
            sections.append(ShieldSection(rows: actions))
        } else {
            let resolution = shieldString(r["resolution"])
            var meta = ""
            if let by = r["resolved_by"] as? [String: Any] {
                meta = "\(shieldString(by["name"])) · "
            }
            meta += shieldDate(r["resolved_at"])
            sections.append(ShieldSection(header: "Итог", rows: [
                ShieldRow(.multiline, resolution.isEmpty ? "Без комментария" : resolution, secondary: meta),
                self.actionRow("Снять SCAM", .secondary, "unscam"),
                self.actionRow("Разморозить", .secondary, "unfreeze")
            ]))
        }

        let history = r["history"] as? [[String: Any]] ?? []
        if !history.isEmpty {
            sections.append(ShieldSection(header: "Протокол", rows: history.map { h in
                let actor = shieldString((h["actor"] as? [String: Any])?["name"])
                var meta = shieldDate(h["created_at"])
                let details = shieldString(h["details"])
                if !details.isEmpty {
                    meta += " · \(details)"
                }
                return ShieldRow(.multiline, "\(actor) \(shieldString(h["action_title"]))", secondary: meta)
            }))
        }
        self.setSections(sections)
    }

    private func actionRow(_ title: String, _ kind: ShieldButtonKind, _ action: String) -> ShieldRow {
        return ShieldRow(.button(kind), title, action: { [weak self] in
            self?.confirm(action: action, days: 0)
        })
    }

    private func question(_ action: String) -> String? {
        switch action {
        case "scam":
            return "Выдать метку SCAM этому пользователю?"
        case "sessions":
            return "Сбросить все сессии пользователя? Его выкинет со всех устройств."
        case "reject":
            return "Отклонить жалобу?"
        case "unscam":
            return "Снять метку SCAM?"
        case "unfreeze":
            return "Разморозить аккаунт?"
        default:
            return nil
        }
    }

    private func confirm(action: String, days: Int) {
        guard let question = self.question(action) else {
            self.act(action: action, days: days)
            return
        }
        let alert = UIAlertController(title: shieldCaseNo(self.reportId), message: question, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "Отмена", style: .cancel, handler: nil))
        alert.addAction(UIAlertAction(title: "Да", style: action == "sessions" ? .destructive : .default, handler: { [weak self] _ in
            self?.act(action: action, days: days)
        }))
        self.present(alert, animated: true, completion: nil)
    }

    private func askFreeze() {
        let sheet = UIAlertController(title: "Снос аккаунта", message: "На сколько заморозить аккаунт?", preferredStyle: .actionSheet)
        for (title, days) in [("1 день", 1), ("7 дней", 7), ("30 дней", 30)] {
            sheet.addAction(UIAlertAction(title: title, style: .default, handler: { [weak self] _ in
                self?.act(action: "freeze", days: days)
            }))
        }
        sheet.addAction(UIAlertAction(title: "Навсегда", style: .destructive, handler: { [weak self] _ in
            self?.act(action: "freeze", days: 0)
        }))
        sheet.addAction(UIAlertAction(title: "Отмена", style: .cancel, handler: nil))
        sheet.popoverPresentationController?.sourceView = self.view
        sheet.popoverPresentationController?.sourceRect = CGRect(x: self.view.bounds.midX, y: self.view.bounds.midY, width: 1.0, height: 1.0)
        self.present(sheet, animated: true, completion: nil)
    }

    private func act(action: String, days: Int) {
        if self.busy {
            return
        }
        self.busy = true
        self.view.endEditing(true)
        let payload: [String: Any] = ["action": action, "note": self.noteText.trimmingCharacters(in: .whitespacesAndNewlines), "days": days]
        let body = try? JSONSerialization.data(withJSONObject: payload)
        MechagramShieldAPI.json(context: self.context, path: "reports/\(self.reportId)/action", method: "POST", body: body, contentType: "application/json", completion: { [weak self] _, error in
            guard let self else {
                return
            }
            self.busy = false
            if let error {
                self.showError(error)
                return
            }
            self.noteText = ""
            self.load()
        })
    }

    private func loadImage(_ id: Int64) {
        if self.requestedImages.contains(id) {
            return
        }
        self.requestedImages.insert(id)
        MechagramShieldAPI.request(context: self.context, path: "media/\(id)", completion: { [weak self] data, _ in
            guard let self, let data, let image = UIImage(data: data) else {
                return
            }
            self.images[id] = image
            self.rebuild()
        })
    }

    private func openMedia(id: Int64, mime: String) {
        MechagramShieldAPI.request(context: self.context, path: "media/\(id)", completion: { [weak self] data, error in
            guard let self else {
                return
            }
            guard let data else {
                self.showError(error ?? "Не удалось загрузить")
                return
            }
            let ext = mime.hasPrefix("video/") ? (mime.contains("quicktime") ? "mov" : "mp4") : (mime.contains("png") ? "png" : "jpg")
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("shield_media_\(id).\(ext)")
            do {
                try data.write(to: url, options: .atomic)
            } catch {
                self.showError("Не удалось открыть файл")
                return
            }
            let source = ShieldPreviewSource(url: url)
            self.previewSource = source
            let preview = QLPreviewController()
            preview.dataSource = source
            self.present(preview, animated: true, completion: nil)
        })
    }
}
