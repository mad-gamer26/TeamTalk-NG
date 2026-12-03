/*
 * A screen of settings, described as a list of rows. Every field is
 * labelled for VoiceOver, numbers are typed, and a slider is spoken once.
 */

import UIKit

enum FormRow {
    case info(String, String)
    /// Text that wraps, such as an explanation or a command.
    case note(String)
    case text(String, get: () -> String, set: (String) -> Void, keyboard: UIKeyboardType = .default, secure: Bool = false)
    case number(String, range: ClosedRange<Int>, get: () -> Int, set: (Int) -> Void)
    case toggle(String, get: () -> Bool, set: (Bool) -> Void)
    case slider(String, range: ClosedRange<Float>, get: () -> Float, set: (Float) -> Void, value: (Float) -> String)
    case choice(String, [String], get: () -> Int, set: (Int) -> Void)
    case button(String, destructive: Bool = false, action: (UIView?) -> Void)
    case link(String, detail: String = "", open: () -> UIViewController)

    static func percent(_ v: Float) -> String { "\(Int((v * 100).rounded()))%" }
}

struct FormSection {
    var header: String?
    var footer: String?
    var rows: [FormRow]

    init(_ header: String? = nil, footer: String? = nil, _ rows: [FormRow]) {
        self.header = header
        self.footer = footer
        self.rows = rows
    }
}

class FormViewController: UITableViewController, UITextFieldDelegate {
    private let make: (FormViewController) -> [FormSection]
    private var sections = [FormSection]()
    /// Run when the screen goes away for good.
    var onClose: (() -> Void)?

    /// `sections` describes the screen as it is now; `refresh` asks again.
    init(title: String, sections make: @escaping (FormViewController) -> [FormSection]) {
        self.make = make
        super.init(style: .insetGrouped)
        self.title = title
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        CompactUI.apply(to: self, title: title ?? "")
        CompactUI.apply(to: tableView)
        tableView.keyboardDismissMode = .onDrag
        sections = make(self)
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        refresh()
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if isMovingFromParent || navigationController?.isBeingDismissed == true { onClose?() }
    }

    func refresh() {
        guard isViewLoaded else { return }
        sections = make(self)
        tableView.reloadData()
    }

    func showError(_ error: Error) {
        showMessage(error.localizedDescription)
    }

    func showMessage(_ text: String) {
        let alert = UIAlertController(title: nil, message: text, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: NSLocalizedString("OK", comment: "alert"), style: .default))
        present(alert, animated: true)
    }

    /// Asks before doing something that can't be taken back.
    func confirm(_ title: String, _ message: String?, _ button: String, from view: UIView?, then: @escaping () -> Void) {
        let sheet = UIAlertController(title: title, message: message, preferredStyle: .actionSheet)
        sheet.addAction(UIAlertAction(title: button, style: .destructive) { _ in then() })
        sheet.addAction(UIAlertAction(title: NSLocalizedString("Cancel", comment: "alert"), style: .cancel))
        sheet.popoverPresentationController?.sourceView = view ?? self.view
        present(sheet, animated: true)
    }

    // MARK: Table

    override func numberOfSections(in tableView: UITableView) -> Int { sections.count }
    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int { sections[section].rows.count }
    override func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? { sections[section].header }
    override func tableView(_ tableView: UITableView, titleForFooterInSection section: Int) -> String? { sections[section].footer }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = UITableViewCell(style: .value1, reuseIdentifier: nil)
        cell.textLabel?.numberOfLines = 0
        cell.detailTextLabel?.textColor = CompactUI.secondaryTextColor
        cell.selectionStyle = .none
        switch sections[indexPath.section].rows[indexPath.row] {
        case .info(let label, let value):
            cell.textLabel?.text = label
            cell.detailTextLabel?.text = value
            cell.detailTextLabel?.numberOfLines = 0
        case .note(let text):
            cell.textLabel?.text = text
        case .text(let label, let get, let set, let keyboard, let secure):
            let field = field(label, get(), in: cell) { set($0) }
            field.keyboardType = keyboard
            field.isSecureTextEntry = secure
            if secure || keyboard != .default {
                field.autocapitalizationType = .none
                field.autocorrectionType = .no
            }
        case .number(let label, let range, let get, let set):
            let field = field(label, String(get()), in: cell) { text in
                if let n = Int(text) { set(min(max(n, range.lowerBound), range.upperBound)) }
            }
            field.keyboardType = range.lowerBound < 0 ? .numbersAndPunctuation : .numberPad
            // What was kept, when leaving the field.
            field.addAction(UIAction { ($0.sender as? UITextField)?.text = String(get()) }, for: .editingDidEnd)
        case .toggle(let label, let get, let set):
            let toggle = newTableCellSwitch(cell, label: label, initial: get())
            toggle.accessibilityLabel = label
            toggle.addAction(UIAction { [weak self] in
                set(($0.sender as! UISwitch).isOn)
                self?.refreshOthers(than: indexPath)
            }, for: .valueChanged)
        case .slider(let label, let range, let get, let set, let value):
            let slider = newTableCellSlider(cell, label: label, min: range.lowerBound, max: range.upperBound, initial: get())
            slider.accessibilityValue = value(get())
            slider.addAction(UIAction {
                let s = $0.sender as! UISlider
                set(s.value)
                s.accessibilityValue = value(s.value)
            }, for: .valueChanged)
        case .choice(let label, let options, let get, _):
            cell.textLabel?.text = label
            let i = get()
            cell.detailTextLabel?.text = options.indices.contains(i) ? options[i] : ""
            cell.accessoryType = .disclosureIndicator
            cell.selectionStyle = .default
            cell.accessibilityTraits = .button
        case .button(let label, let destructive, _):
            cell.textLabel?.text = label
            cell.textLabel?.textColor = destructive ? .systemRed : CompactUI.accentColor
            cell.selectionStyle = .default
            cell.accessibilityTraits = .button
        case .link(let label, let detail, _):
            cell.textLabel?.text = label
            cell.detailTextLabel?.text = detail
            cell.accessoryType = .disclosureIndicator
            cell.selectionStyle = .default
            cell.accessibilityTraits = .button
        }
        return cell
    }

    /// The row changed may show or hide others; its own control stays as it
    /// is, so VoiceOver stays on it.
    private func refreshOthers(than indexPath: IndexPath) {
        let before = sections
        sections = make(self)
        if before.map(\.rows.count) != sections.map(\.rows.count) { tableView.reloadData() }
    }

    private func field(_ label: String, _ text: String, in cell: UITableViewCell, changed: @escaping (String) -> Void) -> UITextField {
        let name = UILabel()
        name.text = label
        name.font = .preferredFont(forTextStyle: .body)
        name.adjustsFontForContentSizeCategory = true
        name.isAccessibilityElement = false
        name.setContentHuggingPriority(.required, for: .horizontal)
        let field = UITextField()
        field.text = text
        field.accessibilityLabel = label
        field.font = .preferredFont(forTextStyle: .body)
        field.adjustsFontForContentSizeCategory = true
        field.textAlignment = .right
        field.clearButtonMode = .whileEditing
        field.delegate = self
        field.addAction(UIAction { changed(($0.sender as! UITextField).text ?? "") }, for: .editingChanged)
        let row = UIStackView(arrangedSubviews: [name, field])
        row.spacing = 12
        row.translatesAutoresizingMaskIntoConstraints = false
        cell.contentView.addSubview(row)
        let m = cell.contentView.layoutMarginsGuide
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: m.leadingAnchor), row.trailingAnchor.constraint(equalTo: m.trailingAnchor),
            row.topAnchor.constraint(equalTo: cell.contentView.topAnchor, constant: 8),
            row.bottomAnchor.constraint(equalTo: cell.contentView.bottomAnchor, constant: -8),
            field.heightAnchor.constraint(greaterThanOrEqualToConstant: 32),
            field.widthAnchor.constraint(greaterThanOrEqualToConstant: 100),
        ])
        return field
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        let cell = tableView.cellForRow(at: indexPath)
        switch sections[indexPath.section].rows[indexPath.row] {
        case .choice(let label, let options, let get, let set):
            let sheet = UIAlertController(title: label, message: nil, preferredStyle: .actionSheet)
            for (i, option) in options.enumerated() {
                let action = UIAlertAction(title: option, style: .default) { [weak self] _ in
                    set(i)
                    self?.refresh()
                }
                action.setValue(i == get(), forKey: "checked")
                sheet.addAction(action)
            }
            sheet.addAction(UIAlertAction(title: NSLocalizedString("Cancel", comment: "alert"), style: .cancel))
            sheet.popoverPresentationController?.sourceView = cell ?? view
            present(sheet, animated: true)
        case .button(_, _, let action):
            view.endEditing(true)
            action(cell)
        case .link(_, _, let open):
            navigationController?.pushViewController(open(), animated: true)
        default:
            break
        }
    }

    func textFieldShouldReturn(_ textField: UITextField) -> Bool {
        textField.resignFirstResponder()
        return true
    }
}

/// Says something through VoiceOver.
func announce(_ text: String) {
    UIAccessibility.post(notification: .announcement, argument: text)
}
