import SwiftUI

struct ContentView: View {
    @EnvironmentObject var walletManager: WalletManager
    @AppStorage("hasAcceptedDisclaimer") private var hasAcceptedDisclaimer = false
    @ObservedObject private var stores = ProtectedData.shared
    @Environment(\.scenePhase) private var scenePhase
    @State private var coverWaitedOut = false

    /// How long the cover stays once the app is on screen. The stores of a
    /// process with nothing saved never confirm.
    static let coverLimit: Duration = .seconds(3)

    /// A process that started before the first unlock reads no accepted
    /// Disclaimer and no wallet, whatever is saved. Until the stores are
    /// confirmed (`ProtectedData`) or the wait is over, the launch screen's
    /// color takes the place of Disclaimer and Welcome.
    static func showsCover(storesReadable: Bool, waitedOut: Bool, hasAcceptedDisclaimer: Bool, hasWallet: Bool) -> Bool {
        !storesReadable && !waitedOut && (!hasAcceptedDisclaimer || !hasWallet)
    }

    private var showsCover: Bool {
        Self.showsCover(storesReadable: stores.isAvailable, waitedOut: coverWaitedOut,
                        hasAcceptedDisclaimer: hasAcceptedDisclaimer, hasWallet: walletManager.hasWallet)
    }

    var body: some View {
        Group {
            if showsCover {
                Color(.systemBackground).ignoresSafeArea()
            } else if !hasAcceptedDisclaimer {
                DisclaimerView(hasAcceptedDisclaimer: $hasAcceptedDisclaimer)
            } else if !walletManager.hasWallet {
                WelcomeView()
            } else if !walletManager.isUnlocked {
                // No wallet has its keys on this iPhone (device backup,
                // Quick Start): no PIN can unlock, so offer the restore.
                if walletManager.allWalletsNeedRestore {
                    NeedsRestoreView()
                } else {
                    UnlockView()
                }
            } else {
                MainTabView()
                    .id(walletManager.walletSessionId)
            }
        }
        .edgeBreathingRoom()
        .animation(.easeInOut, value: showsCover)
        .animation(.easeInOut, value: hasAcceptedDisclaimer)
        .animation(.easeInOut, value: walletManager.hasWallet)
        .animation(.easeInOut, value: walletManager.isUnlocked)
        .animation(.easeInOut, value: walletManager.allWalletsNeedRestore)
        .task(id: scenePhase) {
            guard scenePhase == .active, !stores.isAvailable, !coverWaitedOut else { return }
            guard (try? await Task.sleep(for: Self.coverLimit)) != nil else { return }
            coverWaitedOut = true
        }
    }
}

#Preview {
    ContentView()
        .environmentObject(WalletManager())
}
