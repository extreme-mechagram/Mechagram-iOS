import Foundation
import UIKit
import AccountContext
import SwiftSignalKit
import TelegramCore
import TelegramPresentationData
import Display
import AvatarNode

private func starsTransferConfigValue(_ context: AccountContext, _ key: String) -> Any? {
    return context.currentAppConfiguration.with { $0 }.data?[key]
}

public func isStarsTransferAvailable(context: AccountContext) -> Bool {
    return (starsTransferConfigValue(context, "stars_transfer_enabled") as? Bool) == true
}

/// Posted by Privacy and Security when the switch below changes.
public let ownStarsVisibilityChanged = Notification.Name("MechagramStarsVisibilityChanged")

/// Whether the own profile shows the own Stars balance: the switch in Privacy and Security (it writes the same key).
public func isOwnStarsBalanceShown(context: AccountContext) -> Bool {
    return isStarsTransferAvailable(context: context) && !UserDefaults.standard.bool(forKey: "mechagram.starsHidden.\(context.account.peerId.id._internalGetInt64Value())")
}

private func starsTransferNumber(_ context: AccountContext, _ key: String, _ fallback: Int64) -> Int64 {
    if let value = starsTransferConfigValue(context, key) as? Double {
        return Int64(value)
    }
    return fallback
}

private func starsTransferFormatted(_ value: Int64) -> String {
    return presentationStringsFormattedNumber(value, " ")
}

/// Sheet that sends Stars from the own balance to another user. The server checks every rule again.
public final class StarsTransferSheetController: UIViewController, UITextFieldDelegate {
    private let context: AccountContext
    private let peerId: EnginePeer.Id
    private let peerName: String
    private let theme: PresentationTheme

    private let feePercent: Int64
    private let reserve: Int64
    private let minimum: Int64

    private let amountField = UITextField()
    private let hintLabel = UILabel()
    private let balanceLabel = UILabel()
    private let sendButton = UIButton(type: .custom)
    private let avatarNode = AvatarNode(font: avatarPlaceholderFont(size: 32.0))
    private let activity = UIActivityIndicatorView(style: .medium)

    private var balance: Int64?
    private var isSending = false
    private var balanceDisposable: Disposable?
    private var peerDisposable: Disposable?
    private let paymentDisposable = MetaDisposable()

    public init(context: AccountContext, peerId: EnginePeer.Id, peerName: String) {
        self.context = context
        self.peerId = peerId
        self.peerName = peerName
        self.theme = context.sharedContext.currentPresentationData.with { $0 }.theme
        self.feePercent = starsTransferNumber(context, "stars_transfer_fee_percent", 5)
        self.reserve = starsTransferNumber(context, "stars_transfer_reserve", 1000)
        self.minimum = starsTransferNumber(context, "stars_transfer_min", 10)

        super.init(nibName: nil, bundle: nil)

        self.modalPresentationStyle = .pageSheet
        if #available(iOS 15.0, *) {
            self.sheetPresentationController?.detents = [.large()]
            self.sheetPresentationController?.prefersGrabberVisible = true
        }
    }

    public required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        self.balanceDisposable?.dispose()
        self.peerDisposable?.dispose()
        self.paymentDisposable.dispose()
    }

    override public func viewDidLoad() {
        super.viewDidLoad()

        let list = self.theme.list
        self.overrideUserInterfaceStyle = self.theme.overallDarkAppearance ? .dark : .light
        self.view.backgroundColor = list.blocksBackgroundColor

        let closeButton = UIButton(type: .system)
        closeButton.setTitle("Отмена", for: .normal)
        closeButton.titleLabel?.font = Font.regular(17.0)
        closeButton.setTitleColor(list.itemAccentColor, for: .normal)
        closeButton.addTarget(self, action: #selector(self.closePressed), for: .touchUpInside)

        // The balance, top right, as on Telegram's own Stars screens.
        self.balanceLabel.numberOfLines = 2

        let avatarSide: CGFloat = 80.0
        let avatarContainer = UIView()
        self.avatarNode.frame = CGRect(x: 0.0, y: 0.0, width: avatarSide, height: avatarSide)
        avatarContainer.addSubview(self.avatarNode.view)
        let badge = UIView(frame: CGRect(x: avatarSide - 25.0, y: avatarSide - 25.0, width: 30.0, height: 30.0))
        badge.backgroundColor = list.blocksBackgroundColor
        badge.layer.cornerRadius = 15.0
        let badgeStar = UIImageView(image: mechagramStarIcon(side: 24.0))
        badgeStar.frame = CGRect(x: 3.0, y: 3.0, width: 24.0, height: 24.0)
        badge.addSubview(badgeStar)
        avatarContainer.addSubview(badge)

        let titleLabel = UILabel()
        titleLabel.text = "Перевести звёзды"
        titleLabel.font = Font.bold(24.0)
        titleLabel.textColor = list.itemPrimaryTextColor
        titleLabel.textAlignment = .center

        let nameLabel = UILabel()
        nameLabel.text = self.peerName
        nameLabel.font = Font.regular(16.0)
        nameLabel.textColor = list.itemSecondaryTextColor
        nameLabel.textAlignment = .center

        // The star stands right before the number and both are centred together.
        let amountStar = UIImageView(image: mechagramStarIcon(side: 36.0))
        amountStar.contentMode = .center
        amountStar.setContentHuggingPriority(.required, for: .horizontal)
        amountStar.setContentCompressionResistancePriority(.required, for: .horizontal)
        self.amountField.attributedPlaceholder = NSAttributedString(string: "0", attributes: [.font: Font.with(size: 44.0, design: .round, weight: .bold), .foregroundColor: list.itemPlaceholderTextColor])
        self.amountField.keyboardType = .numberPad
        self.amountField.font = Font.with(size: 44.0, design: .round, weight: .bold)
        self.amountField.textColor = list.itemPrimaryTextColor
        self.amountField.tintColor = list.itemAccentColor
        self.amountField.delegate = self
        self.amountField.addTarget(self, action: #selector(self.amountChanged), for: .editingChanged)
        let amountRow = UIStackView(arrangedSubviews: [amountStar, self.amountField])
        amountRow.axis = .horizontal
        amountRow.alignment = .center
        amountRow.spacing = 6.0
        let amountCard = UIView()
        amountCard.backgroundColor = list.itemBlocksBackgroundColor
        amountCard.layer.cornerRadius = 20.0
        amountCard.addSubview(amountRow)
        amountCard.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(self.amountCardPressed)))

        let chips = UIStackView()
        chips.axis = .horizontal
        chips.spacing = 8.0
        chips.distribution = .fillEqually
        for value in [50, 100, 500, 1000] {
            let chip = UIButton(type: .custom)
            chip.setAttributedTitle(mechagramStarsText("* \(value)", font: Font.semibold(15.0), color: list.itemPrimaryTextColor), for: .normal)
            chip.backgroundColor = list.itemBlocksBackgroundColor
            chip.layer.cornerRadius = 18.0
            chip.tag = value
            chip.addTarget(self, action: #selector(self.chipPressed(_:)), for: .touchUpInside)
            chips.addArrangedSubview(chip)
        }

        self.hintLabel.numberOfLines = 0

        let noteLabel = UILabel()
        noteLabel.text = "Стартовые звёзды переводить нельзя. Перевод доступен через 3 дня после регистрации."
        noteLabel.font = Font.regular(13.0)
        noteLabel.textColor = list.itemSecondaryTextColor
        noteLabel.textAlignment = .center
        noteLabel.numberOfLines = 0

        self.sendButton.backgroundColor = list.itemCheckColors.fillColor
        self.sendButton.layer.cornerRadius = 26.0
        self.sendButton.addTarget(self, action: #selector(self.sendPressed), for: .touchUpInside)

        self.activity.color = list.itemCheckColors.foregroundColor
        self.activity.hidesWhenStopped = true
        self.sendButton.addSubview(self.activity)

        let avatarRow = UIStackView(arrangedSubviews: [avatarContainer])
        avatarRow.axis = .vertical
        avatarRow.alignment = .center
        let stack = UIStackView(arrangedSubviews: [avatarRow, titleLabel, nameLabel, amountCard, chips, self.hintLabel, noteLabel])
        stack.axis = .vertical
        stack.spacing = 12.0
        stack.setCustomSpacing(16.0, after: avatarRow)
        stack.setCustomSpacing(2.0, after: titleLabel)
        stack.setCustomSpacing(20.0, after: nameLabel)

        let scrollView = UIScrollView()
        scrollView.alwaysBounceVertical = true
        scrollView.keyboardDismissMode = .interactive
        scrollView.addSubview(stack)

        for view in [closeButton, self.balanceLabel, scrollView, self.sendButton] as [UIView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            self.view.addSubview(view)
        }
        for view in [stack, avatarContainer, amountRow, self.activity] as [UIView] {
            view.translatesAutoresizingMaskIntoConstraints = false
        }

        // Above the keyboard while it is shown, above the home indicator otherwise.
        let buttonBottom: NSLayoutConstraint
        if #available(iOS 15.0, *) {
            buttonBottom = self.sendButton.bottomAnchor.constraint(equalTo: self.view.keyboardLayoutGuide.topAnchor, constant: -12.0)
        } else {
            buttonBottom = self.sendButton.bottomAnchor.constraint(equalTo: self.view.safeAreaLayoutGuide.bottomAnchor, constant: -12.0)
        }

        NSLayoutConstraint.activate([
            closeButton.topAnchor.constraint(equalTo: self.view.safeAreaLayoutGuide.topAnchor, constant: 14.0),
            closeButton.leadingAnchor.constraint(equalTo: self.view.leadingAnchor, constant: 16.0),
            self.balanceLabel.centerYAnchor.constraint(equalTo: closeButton.centerYAnchor),
            self.balanceLabel.trailingAnchor.constraint(equalTo: self.view.trailingAnchor, constant: -16.0),
            scrollView.topAnchor.constraint(equalTo: closeButton.bottomAnchor, constant: 8.0),
            scrollView.leadingAnchor.constraint(equalTo: self.view.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: self.view.trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: self.sendButton.topAnchor, constant: -10.0),
            stack.topAnchor.constraint(equalTo: scrollView.contentLayoutGuide.topAnchor, constant: 4.0),
            stack.bottomAnchor.constraint(equalTo: scrollView.contentLayoutGuide.bottomAnchor, constant: -8.0),
            stack.leadingAnchor.constraint(equalTo: scrollView.frameLayoutGuide.leadingAnchor, constant: 16.0),
            stack.trailingAnchor.constraint(equalTo: scrollView.frameLayoutGuide.trailingAnchor, constant: -16.0),
            avatarContainer.widthAnchor.constraint(equalToConstant: avatarSide),
            avatarContainer.heightAnchor.constraint(equalToConstant: avatarSide),
            amountCard.heightAnchor.constraint(equalToConstant: 76.0),
            amountRow.centerXAnchor.constraint(equalTo: amountCard.centerXAnchor),
            amountRow.centerYAnchor.constraint(equalTo: amountCard.centerYAnchor),
            amountRow.widthAnchor.constraint(lessThanOrEqualTo: amountCard.widthAnchor, constant: -24.0),
            self.amountField.widthAnchor.constraint(greaterThanOrEqualToConstant: 30.0),
            chips.heightAnchor.constraint(equalToConstant: 36.0),
            self.sendButton.leadingAnchor.constraint(equalTo: self.view.leadingAnchor, constant: 16.0),
            self.sendButton.trailingAnchor.constraint(equalTo: self.view.trailingAnchor, constant: -16.0),
            self.sendButton.heightAnchor.constraint(equalToConstant: 52.0),
            buttonBottom,
            self.activity.centerXAnchor.constraint(equalTo: self.sendButton.centerXAnchor),
            self.activity.centerYAnchor.constraint(equalTo: self.sendButton.centerYAnchor)
        ])

        self.peerDisposable = (self.context.engine.data.get(TelegramEngine.EngineData.Item.Peer.Peer(id: self.peerId))
        |> deliverOnMainQueue).start(next: { [weak self] peer in
            guard let self, let peer else {
                return
            }
            self.avatarNode.setPeer(context: self.context, theme: self.theme, peer: peer, displayDimensions: CGSize(width: avatarSide, height: avatarSide))
        })

        if let starsContext = self.context.starsContext {
            starsContext.load(force: true)
            self.balanceDisposable = (starsContext.state
            |> deliverOnMainQueue).start(next: { [weak self] state in
                guard let self, let state else {
                    return
                }
                self.balance = state.balance.value
                self.update()
            })
        }
        self.update()
    }

    private var amount: Int64 {
        return Int64(self.amountField.text ?? "") ?? 0
    }

    private func update() {
        let list = self.theme.list
        let amount = self.amount
        let fee = (amount * self.feePercent + 99) / 100
        let hint: String
        if amount > 0, let balance = self.balance, amount > balance {
            hint = "Не хватает * \(starsTransferFormatted(amount - balance))"
        } else if amount >= self.minimum {
            hint = "Получит * \(starsTransferFormatted(amount - fee))  ·  комиссия * \(starsTransferFormatted(fee))"
        } else {
            hint = "Минимум * \(starsTransferFormatted(self.minimum))  ·  комиссия \(self.feePercent)%"
        }
        self.hintLabel.attributedText = mechagramStarsText(hint, font: Font.regular(15.0), color: list.itemSecondaryTextColor, alignment: .center)

        let balanceText = NSMutableAttributedString(attributedString: mechagramStarsText("Баланс\n", font: Font.regular(13.0), color: list.itemSecondaryTextColor, alignment: .right))
        balanceText.append(mechagramStarsText(self.balance.flatMap { "* " + starsTransferFormatted($0) } ?? "…", font: Font.semibold(15.0), color: list.itemPrimaryTextColor, alignment: .right))
        self.balanceLabel.attributedText = balanceText

        let title = self.isSending ? "" : (amount > 0 ? "Перевести * \(starsTransferFormatted(amount))" : "Перевести")
        self.amountField.invalidateIntrinsicContentSize()
        self.sendButton.setAttributedTitle(mechagramStarsText(title, font: Font.semibold(17.0), color: list.itemCheckColors.foregroundColor, alignment: .center), for: .normal)
        let enabled = !self.isSending && amount >= self.minimum && amount <= (self.balance ?? 0)
        self.sendButton.isEnabled = enabled
        self.sendButton.alpha = enabled || self.isSending ? 1.0 : 0.5
    }

    @objc private func amountCardPressed() {
        self.amountField.becomeFirstResponder()
    }

    public func textField(_ textField: UITextField, shouldChangeCharactersIn range: NSRange, replacementString string: String) -> Bool {
        let updated = ((textField.text ?? "") as NSString).replacingCharacters(in: range, with: string)
        return updated.count <= 7 && updated.allSatisfy({ $0.isASCII && $0.isNumber })
    }

    @objc private func amountChanged() {
        self.update()
    }

    @objc private func chipPressed(_ sender: UIButton) {
        self.amountField.text = "\(sender.tag)"
        self.update()
    }

    @objc private func closePressed() {
        self.dismiss(animated: true, completion: nil)
    }

    @objc private func sendPressed() {
        let amount = self.amount
        if self.isSending || amount < self.minimum {
            return
        }
        self.view.endEditing(true)

        let alert = UIAlertController(title: "Перевести \(mechagramStarsCount(amount))?", message: "Получатель: \(self.peerName). Отменить перевод будет нельзя.", preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "Отмена", style: .cancel, handler: nil))
        alert.addAction(UIAlertAction(title: "Перевести", style: .default, handler: { [weak self] _ in
            self?.send(amount: amount)
        }))
        self.present(alert, animated: true, completion: nil)
    }

    private func send(amount: Int64) {
        self.isSending = true
        self.activity.startAnimating()
        self.update()

        let engine = self.context.engine
        let source: BotPaymentInvoiceSource = .starsGift(peerId: self.peerId, count: amount, currency: "XTR", amount: amount)
        let signal: Signal<Bool, NoError> = engine.payments.fetchBotPaymentForm(source: source, themeParams: nil)
        |> map(Optional.init)
        |> `catch` { _ -> Signal<BotPaymentForm?, NoError> in
            return .single(nil)
        }
        |> mapToSignal { form -> Signal<Bool, NoError> in
            guard let form else {
                return .single(false)
            }
            return engine.payments.sendStarsPaymentForm(formId: form.id, source: source)
            |> map { _ -> Bool in
                return true
            }
            |> `catch` { _ -> Signal<Bool, NoError> in
                return .single(false)
            }
        }
        self.paymentDisposable.set((signal
        |> deliverOnMainQueue).start(next: { [weak self] success in
            self?.finish(success: success, amount: amount)
        }))
    }

    private func finish(success: Bool, amount: Int64) {
        self.isSending = false
        self.activity.stopAnimating()
        self.context.starsContext?.load(force: true)
        self.update()

        let title = success ? "Готово" : "Не получилось"
        let message = success ? "Переведено: \(mechagramStarsCount(amount)). Получатель: \(self.peerName)." : "Проверьте баланс. Стартовые звёзды переводить нельзя, а аккаунт должен быть старше 3 дней."
        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "Ок", style: .default, handler: { [weak self] _ in
            if success {
                self?.dismiss(animated: true, completion: nil)
            }
        }))
        self.present(alert, animated: true, completion: nil)
    }
}
