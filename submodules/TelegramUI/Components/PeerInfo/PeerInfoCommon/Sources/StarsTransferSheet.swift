import Foundation
import UIKit
import AccountContext
import SwiftSignalKit
import TelegramCore
import TelegramPresentationData

private func starsTransferConfigValue(_ context: AccountContext, _ key: String) -> Any? {
    return context.currentAppConfiguration.with { $0 }.data?[key]
}

public func isStarsTransferAvailable(context: AccountContext) -> Bool {
    return (starsTransferConfigValue(context, "stars_transfer_enabled") as? Bool) == true
}

private func starsTransferNumber(_ context: AccountContext, _ key: String, _ fallback: Int64) -> Int64 {
    if let value = starsTransferConfigValue(context, key) as? Double {
        return Int64(value)
    }
    return fallback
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
    private let sendButton = UIButton(type: .system)
    private let activity = UIActivityIndicatorView(style: .medium)

    private var balance: Int64?
    private var isSending = false
    private var balanceDisposable: Disposable?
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
        self.paymentDisposable.dispose()
    }

    override public func viewDidLoad() {
        super.viewDidLoad()

        let list = self.theme.list
        self.view.backgroundColor = list.blocksBackgroundColor

        let closeButton = UIButton(type: .system)
        closeButton.setTitle("Отмена", for: .normal)
        closeButton.titleLabel?.font = UIFont.systemFont(ofSize: 17.0)
        closeButton.setTitleColor(list.itemAccentColor, for: .normal)
        closeButton.addTarget(self, action: #selector(self.closePressed), for: .touchUpInside)

        let starLabel = UILabel()
        starLabel.text = "⭐️"
        starLabel.font = UIFont.systemFont(ofSize: 56.0)
        starLabel.textAlignment = .center

        let titleLabel = UILabel()
        titleLabel.text = "Перевести звёзды"
        titleLabel.font = UIFont.systemFont(ofSize: 22.0, weight: .bold)
        titleLabel.textColor = list.itemPrimaryTextColor
        titleLabel.textAlignment = .center

        let nameLabel = UILabel()
        nameLabel.text = "Получатель: " + self.peerName
        nameLabel.font = UIFont.systemFont(ofSize: 15.0)
        nameLabel.textColor = list.itemSecondaryTextColor
        nameLabel.textAlignment = .center
        nameLabel.numberOfLines = 2

        self.amountField.placeholder = "0"
        self.amountField.keyboardType = .numberPad
        self.amountField.textAlignment = .center
        self.amountField.font = UIFont.systemFont(ofSize: 40.0, weight: .bold)
        self.amountField.textColor = list.itemPrimaryTextColor
        self.amountField.backgroundColor = list.itemBlocksBackgroundColor
        self.amountField.layer.cornerRadius = 14.0
        self.amountField.delegate = self
        self.amountField.addTarget(self, action: #selector(self.amountChanged), for: .editingChanged)

        let chips = UIStackView()
        chips.axis = .horizontal
        chips.spacing = 8.0
        chips.distribution = .fillEqually
        for value in [50, 100, 500, 1000] {
            let chip = UIButton(type: .system)
            chip.setTitle("\(value)", for: .normal)
            chip.titleLabel?.font = UIFont.systemFont(ofSize: 16.0, weight: .semibold)
            chip.setTitleColor(list.itemAccentColor, for: .normal)
            chip.backgroundColor = list.itemBlocksBackgroundColor
            chip.layer.cornerRadius = 10.0
            chip.tag = value
            chip.addTarget(self, action: #selector(self.chipPressed(_:)), for: .touchUpInside)
            chips.addArrangedSubview(chip)
        }

        self.hintLabel.font = UIFont.systemFont(ofSize: 15.0)
        self.hintLabel.textColor = list.itemSecondaryTextColor
        self.hintLabel.textAlignment = .center
        self.hintLabel.numberOfLines = 0

        self.balanceLabel.font = UIFont.systemFont(ofSize: 13.0)
        self.balanceLabel.textColor = list.itemSecondaryTextColor
        self.balanceLabel.textAlignment = .center
        self.balanceLabel.numberOfLines = 0

        self.sendButton.titleLabel?.font = UIFont.systemFont(ofSize: 17.0, weight: .semibold)
        self.sendButton.setTitleColor(.white, for: .normal)
        self.sendButton.backgroundColor = list.itemAccentColor
        self.sendButton.layer.cornerRadius = 14.0
        self.sendButton.addTarget(self, action: #selector(self.sendPressed), for: .touchUpInside)

        self.activity.color = .white
        self.activity.hidesWhenStopped = true
        self.activity.translatesAutoresizingMaskIntoConstraints = false
        self.sendButton.addSubview(self.activity)

        let stack = UIStackView(arrangedSubviews: [starLabel, titleLabel, nameLabel, self.amountField, chips, self.hintLabel, self.sendButton, self.balanceLabel])
        stack.axis = .vertical
        stack.spacing = 14.0

        closeButton.translatesAutoresizingMaskIntoConstraints = false
        stack.translatesAutoresizingMaskIntoConstraints = false
        self.view.addSubview(closeButton)
        self.view.addSubview(stack)

        NSLayoutConstraint.activate([
            closeButton.topAnchor.constraint(equalTo: self.view.safeAreaLayoutGuide.topAnchor, constant: 12.0),
            closeButton.leadingAnchor.constraint(equalTo: self.view.leadingAnchor, constant: 16.0),
            stack.topAnchor.constraint(equalTo: closeButton.bottomAnchor, constant: 8.0),
            stack.leadingAnchor.constraint(equalTo: self.view.leadingAnchor, constant: 20.0),
            stack.trailingAnchor.constraint(equalTo: self.view.trailingAnchor, constant: -20.0),
            self.amountField.heightAnchor.constraint(equalToConstant: 68.0),
            chips.heightAnchor.constraint(equalToConstant: 38.0),
            self.sendButton.heightAnchor.constraint(equalToConstant: 52.0),
            self.activity.centerYAnchor.constraint(equalTo: self.sendButton.centerYAnchor),
            self.activity.trailingAnchor.constraint(equalTo: self.sendButton.trailingAnchor, constant: -16.0)
        ])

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
        let amount = self.amount
        let fee = (amount * self.feePercent + 99) / 100
        if amount >= self.minimum {
            self.hintLabel.text = "Получит \(amount - fee) ⭐️  ·  комиссия \(self.feePercent)% (\(fee) ⭐️)"
        } else {
            self.hintLabel.text = "Минимум \(self.minimum) ⭐️  ·  комиссия \(self.feePercent)%"
        }
        if let balance = self.balance {
            self.balanceLabel.text = "Ваш баланс: \(balance) ⭐️\nСтартовые звёзды переводить нельзя. Перевод доступен через 3 дня после регистрации."
        } else {
            self.balanceLabel.text = "Загружаю баланс…"
        }
        let title = amount > 0 ? "Перевести \(amount) ⭐️" : "Перевести"
        self.sendButton.setTitle(title, for: .normal)
        let enabled = !self.isSending && amount >= self.minimum && amount <= (self.balance ?? 0)
        self.sendButton.isEnabled = enabled
        self.sendButton.alpha = enabled ? 1.0 : 0.5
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

        let alert = UIAlertController(title: "Перевести \(amount) ⭐️?", message: "Получатель: \(self.peerName). Отменить перевод будет нельзя.", preferredStyle: .alert)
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
        let message = success ? "Вы перевели \(amount) ⭐️. Получатель: \(self.peerName)." : "Проверьте баланс. Стартовые звёзды переводить нельзя, а аккаунт должен быть старше 3 дней."
        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "Ок", style: .default, handler: { [weak self] _ in
            if success {
                self?.dismiss(animated: true, completion: nil)
            }
        }))
        self.present(alert, animated: true, completion: nil)
    }
}
