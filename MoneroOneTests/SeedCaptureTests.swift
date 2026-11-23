import XCTest
import SwiftUI
@testable import MoneroOne

/// The seed words leave the screen while it is recorded or mirrored, and a
/// screenshot of them brings up the warning to delete it. Malware that
/// reaches an old iOS reads seed phrases out of Photos.
@MainActor
final class SeedCaptureTests: XCTestCase {
    private var window: UIWindow?
    private let words = ["abandon", "ability", "able", "about", "above", "absent"]

    override func setUpWithError() throws {
        try super.setUpWithError()
        // SwiftUI builds the accessibility tree only while accessibility is
        // on (as in VoiceOverTests).
        guard let library = dlopen("/usr/lib/libAccessibility.dylib", RTLD_NOW),
              let symbol = dlsym(library, "_AXSApplicationAccessibilitySetEnabled") else {
            throw XCTSkip("No switch to turn accessibility on")
        }
        typealias SetEnabled = @convention(c) (Bool) -> Void
        unsafeBitCast(symbol, to: SetEnabled.self)(true)
    }

    override func tearDown() {
        window?.isHidden = true
        window = nil
        super.tearDown()
    }

    func testWordsHideWhileTheScreenIsRecordedOrMirrored() throws {
        let (window, controller) = try host(SeedPhraseView(words: words))

        XCTAssertEqual(wordLabels(in: controller.view).count, words.count, "the words show")
        XCTAssertFalse(hasCover(in: controller.view))

        window.traitOverrides.sceneCaptureState = .active
        spin(0.5)
        XCTAssertEqual(wordLabels(in: controller.view), [], "no word while captured")
        XCTAssertTrue(hasCover(in: controller.view), "the cover says why")

        window.traitOverrides.sceneCaptureState = .inactive
        spin(0.5)
        XCTAssertEqual(wordLabels(in: controller.view).count, words.count, "the words come back")
        XCTAssertFalse(hasCover(in: controller.view))
    }

    func testAScreenshotOfTheWordsBringsUpTheWarning() throws {
        let (_, controller) = try host(SeedPhraseView(words: words))

        NotificationCenter.default.post(name: UIApplication.userDidTakeScreenshotNotification, object: UIApplication.shared)
        spin(1.0)
        let alert = try XCTUnwrap(controller.presentedViewController as? UIAlertController, "the warning shows")
        XCTAssertEqual(alert.title, "Delete the Screenshot")
        XCTAssertTrue(alert.message?.contains("Recently Deleted") == true)
    }

    /// The restore screen warns only once it holds a word.
    func testNoWarningWhileNoSeedIsOnScreen() throws {
        let (_, controller) = try host(Text(verbatim: "No words yet").seedScreenshotWarning(isActive: false))

        NotificationCenter.default.post(name: UIApplication.userDidTakeScreenshotNotification, object: UIApplication.shared)
        spin(1.0)
        XCTAssertNil(controller.presentedViewController)
    }

    // MARK: - Helpers

    private func host<V: View>(_ view: V) throws -> (UIWindow, UIViewController) {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 402, height: 874)
        let controller = UIHostingController(rootView: view)
        window.rootViewController = controller
        window.makeKeyAndVisible()
        self.window = window
        spin(0.5)
        return (window, controller)
    }

    private func spin(_ seconds: TimeInterval) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    }

    private func wordLabels(in root: UIView) -> [String] {
        accessibilityElements(in: root).compactMap(\.accessibilityLabel).filter { $0.hasPrefix("Word ") }
    }

    private func hasCover(in root: UIView) -> Bool {
        accessibilityElements(in: root).contains { $0.accessibilityLabel?.contains("hidden while the screen is recorded") == true }
    }

    /// The elements VoiceOver visits, in order.
    private func accessibilityElements(in root: NSObject) -> [NSObject] {
        var found: [NSObject] = []
        func walk(_ node: NSObject) {
            if node.isAccessibilityElement {
                found.append(node)
            } else if let children = node.accessibilityElements as? [NSObject], !children.isEmpty {
                children.forEach(walk)
            } else if case let count = node.accessibilityElementCount(), count != NSNotFound, count > 0 {
                (0..<count).compactMap { node.accessibilityElement(at: $0) as? NSObject }.forEach(walk)
            } else if let view = node as? UIView {
                view.subviews.forEach(walk)
            }
        }
        walk(root)
        return found
    }
}
