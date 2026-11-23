import SwiftUI
import UIKit

struct SeedPhraseView: View {
    let words: [String]
    let columns = 3

    /// True while the screen is recorded, mirrored or sent over AirPlay.
    /// It starts from the scenes, so a screen that opens during a recording
    /// never draws the words, not even for the first frame.
    @State private var isCaptured = SceneCaptureStateView.anySceneCaptured()

    var body: some View {
        // The grid keeps its place while it is hidden, so the screen does
        // not move when a recording starts or stops.
        grid
            .opacity(isCaptured ? 0 : 1)
            .accessibilityHidden(isCaptured)
            .overlay {
                if isCaptured {
                    capturedCover
                }
            }
            .background(SceneCaptureProbe(isCaptured: $isCaptured))
            .seedScreenshotWarning()
    }

    private var grid: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: columns), spacing: 8) {
            ForEach(Array(words.enumerated()), id: \.offset) { index, word in
                HStack(spacing: 4) {
                    Text("\(index + 1).")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                        .frame(width: 20, alignment: .trailing)

                    Text(word)
                        .font(.system(.caption, design: .monospaced))
                        .fontWeight(.medium)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
                .background(Color(.tertiarySystemBackground))
                .cornerRadius(8)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Word \(index + 1): \(word)")
                .accessibilityIdentifier("seedPhrase.word.\(index)")
            }
        }
    }

    /// What a recording or a mirrored screen shows in place of the words.
    private var capturedCover: some View {
        VStack(spacing: 8) {
            Image(systemName: "eye.slash")
                .font(.title2)
            Text("The seed phrase is hidden while the screen is recorded or mirrored.")
                .font(.subheadline)
                .multilineTextAlignment(.center)
        }
        .foregroundStyle(.secondary)
        .padding()
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("seedPhrase.capturedCover")
    }
}

// MARK: - Screen capture

/// Sets `isCaptured` from the scene's capture state (`UITraitSceneCaptureState`):
/// true while the screen is recorded, mirrored or sent over AirPlay.
/// Screenshots do not change this state; see `seedScreenshotWarning()`.
struct SceneCaptureProbe: UIViewRepresentable {
    @Binding var isCaptured: Bool

    func makeUIView(context: Context) -> SceneCaptureStateView {
        let view = SceneCaptureStateView()
        view.onChange = { captured in
            if isCaptured != captured { isCaptured = captured }
        }
        return view
    }

    func updateUIView(_ view: SceneCaptureStateView, context: Context) {}
}

final class SceneCaptureStateView: UIView {
    var onChange: ((Bool) -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        isAccessibilityElement = false
        registerForTraitChanges([UITraitSceneCaptureState.self]) { (view: SceneCaptureStateView, _: UITraitCollection) in
            view.report()
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        report()
    }

    static func anySceneCaptured() -> Bool {
        UIApplication.shared.connectedScenes.contains {
            ($0 as? UIWindowScene)?.traitCollection.sceneCaptureState == .active
        }
    }

    /// Off a window the trait is unknown: the last state stays.
    private func report() {
        guard window != nil else { return }
        onChange?(traitCollection.sceneCaptureState == .active)
    }
}

// MARK: - Screenshot warning

extension View {
    /// After a screenshot of this view, tell the user to delete it. iOS
    /// cannot block a screenshot, and a seed phrase in Photos is open to
    /// every app and every piece of malware that can read the photo library.
    /// - Parameter isActive: False while the view shows no seed words.
    func seedScreenshotWarning(isActive: Bool = true) -> some View {
        modifier(SeedScreenshotWarning(isActive: isActive))
    }
}

private struct SeedScreenshotWarning: ViewModifier {
    let isActive: Bool
    @State private var tookScreenshot = false

    func body(content: Content) -> some View {
        content
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.userDidTakeScreenshotNotification)) { _ in
                if isActive { tookScreenshot = true }
            }
            .alert("Delete the Screenshot", isPresented: $tookScreenshot) {
                Button("OK", role: .cancel) {}
            } message: {
                Text("The screenshot shows your seed phrase. Apps and malware that can read your photos can take your funds. Delete the screenshot in Photos, then delete it again in Recently Deleted.")
            }
    }
}

#Preview {
    SeedPhraseView(words: [
        "abandon", "ability", "able", "about", "above",
        "absent", "absorb", "abstract", "absurd", "abuse",
        "access", "accident", "account", "accuse", "achieve",
        "acid", "acoustic", "acquire", "across", "act",
        "action", "actor", "actress", "actual", "adapt"
    ])
    .padding()
}
