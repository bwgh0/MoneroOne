import SwiftUI
import UIKit

/// "Use a Passphrase" on Restore and Create: an off-by-default switch, one
/// footnote line, and when on the passphrase field (with a show/hide eye)
/// and, on Create, a confirm field.
struct PassphraseSection: View {
    @Binding var isOn: Bool
    @Binding var passphrase: String
    /// Create only: the second field, typed again.
    var confirmation: Binding<String>?
    /// Restore of an encrypted Polyseed: the switch is on and stays on.
    var isLocked = false
    /// "restore" or "create", for the accessibility identifiers.
    let idPrefix: String
    var onFocusChange: (Bool) -> Void = { _ in }

    @State private var isShown = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Toggle("Use a Passphrase", isOn: $isOn)
                .disabled(isLocked)
                .accessibilityIdentifier("\(idPrefix).passphrase.toggle")

            Text("A passphrase makes a different wallet. You need both the words and the passphrase to restore it.")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if isOn {
                PassphraseField(
                    placeholder: String(localized: "Passphrase"),
                    text: $passphrase,
                    isShown: $isShown,
                    showsEye: true,
                    identifier: "\(idPrefix).passphrase.field",
                    onFocusChange: onFocusChange
                )
                if let confirmation {
                    PassphraseField(
                        placeholder: String(localized: "Confirm Passphrase"),
                        text: confirmation,
                        isShown: $isShown,
                        showsEye: false,
                        identifier: "\(idPrefix).passphrase.confirmField",
                        onFocusChange: onFocusChange
                    )
                }
                if let error {
                    Text(error)
                        .font(.caption)
                        .foregroundColor(.red)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("\(idPrefix).passphrase.error")
                }
            }
        }
        .onChange(of: isOn) { _, on in
            if !on { isShown = false }
        }
    }

    private var error: String? {
        if SeedPassphraseDerivation.isTooLong(passphrase) {
            return String(localized: "The passphrase is too long. Use \(SeedPassphraseDerivation.byteLimit) bytes or fewer.")
        }
        // Like "PINs don't match": only once the second entry goes wrong or
        // is as long as the first.
        if let typed = confirmation?.wrappedValue, !typed.isEmpty, typed != passphrase,
           !passphrase.hasPrefix(typed) || typed.count >= passphrase.count {
            return String(localized: "Passphrases don't match")
        }
        return nil
    }
}

/// One passphrase field: 54 tall, `.secondarySystemBackground`, hidden by
/// default. A UIKit field, because SwiftUI's `TextField` cannot turn off
/// smart quotes and dashes, which would change the passphrase bytes.
struct PassphraseField: View {
    let placeholder: String
    @Binding var text: String
    @Binding var isShown: Bool
    let showsEye: Bool
    let identifier: String
    var onFocusChange: (Bool) -> Void = { _ in }

    var body: some View {
        HStack(spacing: 8) {
            PassphraseTextField(
                text: $text,
                placeholder: placeholder,
                isSecure: !isShown,
                identifier: identifier,
                onFocusChange: onFocusChange
            )
            if showsEye {
                Button {
                    isShown.toggle()
                } label: {
                    Image(systemName: isShown ? "eye.slash" : "eye")
                        .font(.body)
                        .foregroundStyle(.secondary)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(isShown ? Text("Hide passphrase") : Text("Show passphrase"))
                .accessibilityIdentifier("\(identifier).eye")
            }
        }
        .padding(.leading, 16)
        .padding(.trailing, showsEye ? 4 : 16)
        .frame(height: 54)
        .background(Color(.secondarySystemBackground))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}

private struct PassphraseTextField: UIViewRepresentable {
    @Binding var text: String
    let placeholder: String
    let isSecure: Bool
    let identifier: String
    let onFocusChange: (Bool) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(text: $text, onFocusChange: onFocusChange)
    }

    func makeUIView(context: Context) -> UITextField {
        let field = UITextField()
        field.delegate = context.coordinator
        field.font = .preferredFont(forTextStyle: .body)
        field.adjustsFontForContentSizeCategory = true
        field.textColor = .label
        field.tintColor = .brand
        field.autocapitalizationType = .none
        field.autocorrectionType = .no
        field.spellCheckingType = .no
        field.smartQuotesType = .no
        field.smartDashesType = .no
        field.smartInsertDeleteType = .no
        // A secure field with no content type makes iOS offer "Save
        // Password?" when the step ends, which would copy the passphrase
        // into Passwords. The one-time-code type turns that offer off.
        field.textContentType = .oneTimeCode
        field.returnKeyType = .done
        field.clearButtonMode = .never
        field.accessibilityIdentifier = identifier
        field.pasteDelegate = context.coordinator
        field.addTarget(context.coordinator, action: #selector(Coordinator.editingChanged(_:)), for: .editingChanged)
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return field
    }

    func updateUIView(_ field: UITextField, context: Context) {
        context.coordinator.text = $text
        context.coordinator.onFocusChange = onFocusChange
        field.placeholder = placeholder
        field.accessibilityLabel = placeholder
        if field.isSecureTextEntry != isSecure {
            field.isSecureTextEntry = isSecure
        }
        if field.text != text {
            field.text = text
        }
    }

    final class Coordinator: NSObject, UITextFieldDelegate, UITextPasteDelegate {
        var text: Binding<String>
        var onFocusChange: (Bool) -> Void

        init(text: Binding<String>, onFocusChange: @escaping (Bool) -> Void) {
            self.text = text
            self.onFocusChange = onFocusChange
        }

        @objc func editingChanged(_ field: UITextField) {
            text.wrappedValue = SeedPassphraseDerivation.withoutControlCharacters(field.text ?? "")
        }

        /// A pasted line break or tab is not part of the passphrase: nobody
        /// sees it in the field or can type it again. The pasted text is
        /// cleaned here, because UIKit turns a line break into a space
        /// before the field's delegate gets the text.
        func textPasteConfigurationSupporting(_ textPasteConfigurationSupporting: UITextPasteConfigurationSupporting,
                                              combineItemAttributedStrings itemStrings: [NSAttributedString],
                                              for textRange: UITextRange) -> NSAttributedString {
            NSAttributedString(string: SeedPassphraseDerivation.withoutControlCharacters(itemStrings.map(\.string).joined()))
        }

        /// A secure field clears itself on the first key after it is shown
        /// again; edit it by hand so the passphrase stays. A shown field
        /// edits normally (marked IME text needs that), unless the new text
        /// holds a character that is dropped.
        func textField(_ field: UITextField, shouldChangeCharactersIn range: NSRange, replacementString raw: String) -> Bool {
            let string = SeedPassphraseDerivation.withoutControlCharacters(raw)
            guard field.isSecureTextEntry || string != raw else { return true }
            let current = field.text ?? ""
            guard let swiftRange = Range(range, in: current) else { return false }
            let updated = current.replacingCharacters(in: swiftRange, with: string)
            field.text = updated
            let offset = (current[..<swiftRange.lowerBound] + string).utf16.count
            if let position = field.position(from: field.beginningOfDocument, offset: offset) {
                field.selectedTextRange = field.textRange(from: position, to: position)
            }
            text.wrappedValue = updated
            return false
        }

        func textFieldShouldReturn(_ field: UITextField) -> Bool {
            field.resignFirstResponder()
            return true
        }

        func textFieldDidBeginEditing(_ field: UITextField) {
            onFocusChange(true)
        }

        func textFieldDidEndEditing(_ field: UITextField) {
            onFocusChange(false)
        }
    }
}
