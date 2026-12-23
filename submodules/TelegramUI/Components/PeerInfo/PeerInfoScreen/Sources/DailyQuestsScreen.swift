import Foundation
import UIKit
import AccountContext
import SwiftSignalKit
import TelegramCore
import TelegramPresentationData
import Display
import PeerInfoCommon

private let questsServiceBase = "https://mechagram.dev/musordrop-preview-wYpp6_w2z87hOPBuHjZ73DzniFBb222J/"
private let questsBotName = "musordrop_bot"

private struct DailyQuest: Decodable {
    let id: String
    let period: String
    let title: String
    let hint: String
    let goal: Int
    let have: Int
    let reward: Int
    let state: String
}

private struct DailyQuestsResponse: Decodable {
    let items: [DailyQuest]
    let young: Bool
}

private struct DailyQuestsReply: Decodable {
    let message: String?
}

/// Daily and weekly quests that pay Stars. The server counts the progress and pays; the request is
/// signed with the same data a bot's web app gets, so nothing has to be opened in a browser.
final class DailyQuestsViewController: UITableViewController {
    private let context: AccountContext
    private let theme: PresentationTheme
    private let disposable = MetaDisposable()

    private var signedData: String?
    private var daily: [DailyQuest] = []
    private var weekly: [DailyQuest] = []
    private var status: String? = "Загрузка…"
    private var isTooYoung = false
    private var claiming: String?

    init(context: AccountContext) {
        self.context = context
        self.theme = context.sharedContext.currentPresentationData.with({ $0 }).theme
        super.init(style: .insetGrouped)
        self.title = "Задания"
    }

    required init?(coder: NSCoder) {
        preconditionFailure()
    }

    deinit {
        self.disposable.dispose()
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        self.overrideUserInterfaceStyle = self.theme.overallDarkAppearance ? .dark : .light
        self.tableView.backgroundColor = self.theme.list.blocksBackgroundColor
        self.navigationItem.leftBarButtonItem = UIBarButtonItem(title: "Закрыть", style: .plain, target: self, action: #selector(self.closePressed))
        let refresh = UIRefreshControl()
        refresh.addTarget(self, action: #selector(self.refreshPulled), for: .valueChanged)
        self.refreshControl = refresh
        self.signIn()
    }

    @objc private func closePressed() {
        self.dismiss(animated: true, completion: nil)
    }

    @objc private func refreshPulled() {
        if self.signedData == nil {
            self.signIn()
        } else {
            self.load()
        }
    }

    private func signIn() {
        let context = self.context
        let signal: Signal<String?, NoError> = context.engine.peers.resolvePeerByName(name: questsBotName, referrer: nil)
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
            return context.engine.messages.requestWebView(peerId: peer.id, botId: peer.id, url: questsServiceBase, payload: nil, themeParams: nil, fromMenu: true, replyToMessageId: nil, threadId: nil)
            |> map { result -> String? in
                return result.url
            }
            |> `catch` { _ -> Signal<String?, NoError> in
                return .single(nil)
            }
            |> take(1)
        }
        |> deliverOnMainQueue

        self.disposable.set(signal.startStrict(next: { [weak self] url in
            guard let self else {
                return
            }
            guard let url, let data = mechagramSignedData(webViewUrl: url) else {
                self.show(status: "Не удалось войти. Потяните вниз, чтобы повторить.")
                return
            }
            self.signedData = data
            self.load()
        }))
    }

    private func request(path: String, body: [String: String]?, completion: @escaping (Data?, Int) -> Void) {
        guard let data = self.signedData, let url = URL(string: questsServiceBase + path) else {
            completion(nil, 0)
            return
        }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20.0)
        request.setValue(data, forHTTPHeaderField: "X-Telegram-Init-Data")
        if let body {
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try? JSONSerialization.data(withJSONObject: body, options: [])
        }
        URLSession.shared.dataTask(with: request, completionHandler: { data, response, _ in
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            DispatchQueue.main.async {
                completion(data, code)
            }
        }).resume()
    }

    private func load() {
        self.request(path: "api/beta/quests", body: nil, completion: { [weak self] data, code in
            guard let self else {
                return
            }
            guard code == 200, let data, let response = try? JSONDecoder().decode(DailyQuestsResponse.self, from: data) else {
                let message = data.flatMap { try? JSONDecoder().decode(DailyQuestsReply.self, from: $0) }?.message
                self.show(status: message ?? "Нет связи. Потяните вниз, чтобы повторить.")
                return
            }
            self.daily = response.items.filter { $0.period == "day" }
            self.weekly = response.items.filter { $0.period != "day" }
            self.isTooYoung = response.young
            self.show(status: nil)
        })
    }

    private func show(status: String?) {
        self.status = status
        self.refreshControl?.endRefreshing()
        self.tableView.reloadData()
    }

    private func claim(_ quest: DailyQuest) {
        self.claiming = quest.id
        self.tableView.reloadData()
        self.request(path: "api/beta/quests/claim", body: ["id": quest.id], completion: { [weak self] data, code in
            guard let self else {
                return
            }
            self.claiming = nil
            let title: String
            let text: String
            if code == 200 {
                title = "Награда получена"
                text = "На баланс зачислено: \(mechagramStarsCount(Int64(quest.reward)))."
                self.context.starsContext?.load(force: true)
            } else {
                title = "Не получилось"
                text = data.flatMap { try? JSONDecoder().decode(DailyQuestsReply.self, from: $0) }?.message ?? "Попробуйте ещё раз."
            }
            let alert = UIAlertController(title: title, message: text, preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: "Ок", style: .default, handler: nil))
            self.present(alert, animated: true, completion: nil)
            self.load()
        })
    }

    private func quests(in section: Int) -> [DailyQuest] {
        return section == 0 ? self.daily : self.weekly
    }

    override func numberOfSections(in tableView: UITableView) -> Int {
        return self.status == nil ? 2 : 1
    }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        return self.status == nil ? self.quests(in: section).count : 1
    }

    override func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? {
        if self.status != nil {
            return nil
        }
        return section == 0 ? "Ежедневные" : "Недельные"
    }

    override func tableView(_ tableView: UITableView, titleForFooterInSection section: Int) -> String? {
        if self.status == nil && section == 1 && self.isTooYoung {
            return "Награды открываются через 7 дней после регистрации."
        }
        return nil
    }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = UITableViewCell(style: .default, reuseIdentifier: nil)
        cell.backgroundColor = self.theme.list.itemBlocksBackgroundColor
        cell.selectionStyle = .none
        var content = cell.defaultContentConfiguration()
        content.textProperties.color = self.theme.list.itemPrimaryTextColor
        content.secondaryTextProperties.color = self.theme.list.itemSecondaryTextColor
        if let status = self.status {
            content.text = status
            cell.contentConfiguration = content
            return cell
        }
        cell.contentView.addSubview(self.questView(self.quests(in: indexPath.section)[indexPath.row]))
        if let view = cell.contentView.subviews.last {
            NSLayoutConstraint.activate([
                view.topAnchor.constraint(equalTo: cell.contentView.topAnchor, constant: 12.0),
                view.bottomAnchor.constraint(equalTo: cell.contentView.bottomAnchor, constant: -12.0),
                view.leadingAnchor.constraint(equalTo: cell.contentView.leadingAnchor, constant: 16.0),
                view.trailingAnchor.constraint(equalTo: cell.contentView.trailingAnchor, constant: -16.0)
            ])
        }
        return cell
    }

    /// The title and the reward in a row, the hint, then the progress; a finished quest has the button instead.
    private func questView(_ quest: DailyQuest) -> UIView {
        let list = self.theme.list

        let titleLabel = UILabel()
        titleLabel.text = quest.title
        titleLabel.font = Font.semibold(16.0)
        titleLabel.textColor = list.itemPrimaryTextColor
        titleLabel.numberOfLines = 0

        let rewardLabel = UILabel()
        rewardLabel.attributedText = mechagramStarsText("* \(quest.reward)", font: Font.semibold(16.0), color: list.itemPrimaryTextColor)
        rewardLabel.setContentHuggingPriority(.required, for: .horizontal)
        rewardLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        let titleRow = UIStackView(arrangedSubviews: [titleLabel, rewardLabel])
        titleRow.axis = .horizontal
        titleRow.alignment = .top
        titleRow.spacing = 12.0

        let hintLabel = UILabel()
        hintLabel.text = quest.hint
        hintLabel.font = Font.regular(14.0)
        hintLabel.textColor = list.itemSecondaryTextColor
        hintLabel.numberOfLines = 0

        let stack = UIStackView(arrangedSubviews: [titleRow, hintLabel])
        stack.axis = .vertical
        stack.spacing = 4.0
        stack.setCustomSpacing(10.0, after: hintLabel)
        stack.translatesAutoresizingMaskIntoConstraints = false

        if quest.state == "ready" {
            let button = UIButton(type: .custom)
            let title = self.claiming == quest.id ? "Получаем…" : "Забрать * \(quest.reward)"
            button.setAttributedTitle(mechagramStarsText(title, font: Font.semibold(16.0), color: list.itemCheckColors.foregroundColor, alignment: .center), for: .normal)
            button.backgroundColor = list.itemCheckColors.fillColor
            button.layer.cornerRadius = 20.0
            button.isEnabled = self.claiming == nil
            button.alpha = self.claiming == nil ? 1.0 : 0.5
            button.addAction(UIAction(handler: { [weak self] _ in
                self?.claim(quest)
            }), for: .touchUpInside)
            button.heightAnchor.constraint(equalToConstant: 40.0).isActive = true
            stack.addArrangedSubview(button)
        } else if quest.state == "claimed" {
            let doneLabel = UILabel()
            doneLabel.text = "Награда получена"
            doneLabel.font = Font.medium(14.0)
            doneLabel.textColor = list.itemAccentColor
            stack.addArrangedSubview(doneLabel)
        } else {
            let progress = UIProgressView(progressViewStyle: .default)
            progress.progress = min(1.0, Float(quest.have) / Float(max(1, quest.goal)))
            progress.progressTintColor = list.itemAccentColor
            progress.trackTintColor = list.itemBlocksSeparatorColor
            let countLabel = UILabel()
            countLabel.text = "\(quest.have) из \(quest.goal)"
            countLabel.font = Font.regular(14.0)
            countLabel.textColor = list.itemSecondaryTextColor
            countLabel.setContentHuggingPriority(.required, for: .horizontal)
            countLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
            let progressRow = UIStackView(arrangedSubviews: [progress, countLabel])
            progressRow.axis = .horizontal
            progressRow.alignment = .center
            progressRow.spacing = 10.0
            stack.addArrangedSubview(progressRow)
        }
        return stack
    }
}
