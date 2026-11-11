import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

struct PINEntryView: View {
    @Binding var pin: String
    let length: Int
    let label: LocalizedStringResource
    var autoFocus: Bool = false
    var accessibilityID: String? = nil
    var onComplete: (() -> Void)? = nil

    @FocusState private var isFocused: Bool

    var body: some View {
        VStack(spacing: 16) {
            // Label
            Text(label)
                .font(.subheadline)
                .foregroundColor(.secondary)

            // Dot indicators
            HStack(spacing: 12) {
                ForEach(0..<length, id: \.self) { index in
                    let isFilled = index < pin.count
                    let isNextDot = index == pin.count && isFocused
                    Circle()
                        .fill(isFilled ? Color.brand : Color.gray.opacity(0.3))
                        .frame(width: 16, height: 16)
                        .overlay(
                            Circle()
                                .strokeBorder(
                                    isNextDot ? Color.brand : (isFilled ? Color.brand : Color.gray.opacity(0.5)),
                                    lineWidth: isNextDot ? 2 : 1
                                )
                        )
                        .scaleEffect(isNextDot ? 1.2 : 1.0)
                        .animation(.easeInOut(duration: 0.2), value: isNextDot)
                        .animation(.spring(response: 0.2), value: pin.count)
                }
            }
            .contentShape(Rectangle())
            .onTapGesture {
                isFocused = true
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(String(localized: label)), \(pin.count) of \(length) digits entered")
            .accessibilityIdentifier(accessibilityID.map { "\($0).dots" } ?? "")

            // Hidden input field using TextField with secure display
            TextField("", text: $pin)
                #if os(iOS)
                .keyboardType(.numberPad)
                .textContentType(.oneTimeCode)
                #endif
                .frame(width: 1, height: 1)
                .opacity(0.01)
                .accessibilityLabel(Text(label))
                .accessibilityHint("Enter \(length) digit PIN")
                .accessibilityIdentifier(accessibilityID ?? "")
                .focused($isFocused)
                .onChange(of: pin) { newValue in
                    // Filter to digits only
                    let filtered = newValue.filter { $0.isNumber }
                    if filtered != newValue {
                        pin = filtered
                    }
                    // Limit to max length
                    if pin.count > length {
                        pin = String(pin.prefix(length))
                    }
                    // Trigger completion
                    if pin.count == length {
                        onComplete?()
                    }
                }
        }
        .onAppear {
            if autoFocus {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                    isFocused = true
                }
            }
        }
        .onChange(of: pin) { newValue in
            if newValue.isEmpty && autoFocus {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                    isFocused = true
                }
            }
        }
    }
}

// Version with external focus binding
struct PINEntryFieldView<Field: Hashable>: View {
    @Binding var pin: String
    let length: Int
    let label: LocalizedStringResource
    var field: Field
    var focusedField: FocusState<Field?>.Binding
    var accessibilityID: String? = nil
    var onComplete: (() -> Void)? = nil

    private var isFieldFocused: Bool {
        focusedField.wrappedValue == field
    }

    var body: some View {
        VStack(spacing: 16) {
            // Label
            Text(label)
                .font(.subheadline)
                .foregroundColor(.secondary)

            // Dot indicators
            HStack(spacing: 12) {
                ForEach(0..<length, id: \.self) { index in
                    let isFilled = index < pin.count
                    let isNextDot = index == pin.count && isFieldFocused
                    Circle()
                        .fill(isFilled ? Color.brand : Color.gray.opacity(0.3))
                        .frame(width: 16, height: 16)
                        .overlay(
                            Circle()
                                .strokeBorder(
                                    isNextDot ? Color.brand : (isFilled ? Color.brand : Color.gray.opacity(0.5)),
                                    lineWidth: isNextDot ? 2 : 1
                                )
                        )
                        .scaleEffect(isNextDot ? 1.2 : 1.0)
                        .animation(.easeInOut(duration: 0.2), value: isNextDot)
                        .animation(.spring(response: 0.2), value: pin.count)
                }
            }
            .contentShape(Rectangle())
            .onTapGesture {
                focusedField.wrappedValue = field
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(String(localized: label)), \(pin.count) of \(length) digits entered")
            .accessibilityIdentifier(accessibilityID.map { "\($0).dots" } ?? "")

            // Hidden input field
            TextField("", text: $pin)
                #if os(iOS)
                .keyboardType(.numberPad)
                .textContentType(.oneTimeCode)
                #endif
                .frame(width: 1, height: 1)
                .opacity(0.01)
                .accessibilityLabel(Text(label))
                .accessibilityHint("Enter \(length) digit PIN")
                .accessibilityIdentifier(accessibilityID ?? "")
                .focused(focusedField, equals: field)
                .onChange(of: pin) { newValue in
                    // Filter to digits only
                    let filtered = newValue.filter { $0.isNumber }
                    if filtered != newValue {
                        pin = filtered
                    }
                    // Limit to max length
                    if pin.count > length {
                        pin = String(pin.prefix(length))
                    }
                    // Trigger completion
                    if pin.count == length {
                        onComplete?()
                    }
                }
        }
    }
}

/// The app PIN in place of Face ID, before a send or a security change.
/// The layout of the Face ID PIN sheet in Security.
struct PINApprovalSheet: View {
    @ObservedObject var gate: PINApprovalGate
    let request: PINApprovalGate.Request

    var body: some View {
        NavigationStack {
            VStack(spacing: 24) {
                Spacer()

                Image(systemName: "lock.fill")
                    .font(.system(size: 48))
                    .foregroundColor(.brand)
                    .accessibilityHidden(true)

                Text(request.reason)
                    .font(.headline)
                    .multilineTextAlignment(.center)

                PINEntryView(
                    pin: $gate.pin,
                    length: request.pinLength,
                    label: "Enter your PIN",
                    autoFocus: true,
                    accessibilityID: "approvalPIN",
                    onComplete: { gate.submit() }
                )

                if let error = gate.errorMessage {
                    Text(error)
                        .foregroundColor(.red)
                        .font(.caption)
                }

                Button {
                    gate.submit()
                } label: {
                    Text("Continue")
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(gate.pin.count == request.pinLength ? Color.brand : Color.gray)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 16)
                }
                .glassButtonStyle()
                .disabled(gate.pin.count < request.pinLength)
                .padding(.horizontal)

                Spacer()
            }
            .padding()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { gate.cancel() }
                }
            }
        }
        .presentationDetents([.medium])
    }
}

extension View {
    /// Shows the PIN sheet when `gate` asks for the app PIN.
    func pinApprovalSheet(_ gate: PINApprovalGate) -> some View {
        modifier(PINApprovalSheetModifier(gate: gate))
    }
}

private struct PINApprovalSheetModifier: ViewModifier {
    @ObservedObject var gate: PINApprovalGate

    func body(content: Content) -> some View {
        content.sheet(
            item: Binding(
                get: { gate.request },
                // A swipe down is Cancel.
                set: { if $0 == nil { gate.cancel() } }
            )
        ) { request in
            PINApprovalSheet(gate: gate, request: request)
        }
    }
}

#Preview {
    struct PreviewWrapper: View {
        @State private var pin = ""

        var body: some View {
            VStack(spacing: 32) {
                PINEntryView(pin: $pin, length: 4, label: "Enter PIN")
                PINEntryView(pin: $pin, length: 6, label: "Enter PIN")
                Text("PIN: \(pin)")
            }
            .padding()
        }
    }

    return PreviewWrapper()
}
