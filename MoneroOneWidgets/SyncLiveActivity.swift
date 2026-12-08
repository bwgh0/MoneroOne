import SwiftUI
import WidgetKit
import ActivityKit

struct SyncLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: SyncActivityAttributes.self) { context in
            // Lock Screen / Banner UI
            LockScreenView(context: context)
        } dynamicIsland: { context in
            DynamicIsland {
                // Expanded UI
                DynamicIslandExpandedRegion(.leading) {
                    Image("MoneroSymbol")
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .frame(width: 28, height: 28)
                }

                DynamicIslandExpandedRegion(.trailing) {
                    if context.state.isBlocked {
                        Image(systemName: "location.slash")
                            .foregroundColor(.gray)
                            .font(.title2)
                    } else if context.state.isSynced {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundColor(.green)
                            .font(.title2)
                    } else if context.state.isConnecting {
                        Image(systemName: "antenna.radiowaves.left.and.right")
                            .foregroundColor(.brand)
                            .font(.title3)
                    } else {
                        Text("\(Int(context.state.progress))%")
                            .font(.title2.bold())
                            .foregroundColor(.brand)
                    }
                }

                DynamicIslandExpandedRegion(.center) {
                    if context.state.isBlocked {
                        Text("Sync Paused")
                            .font(.headline)
                    } else if context.state.isSynced {
                        if context.state.isUntrustedLocation {
                            Text("Synced — untrusted location")
                                .font(.headline)
                        } else if let locationName = context.state.trustedLocationName {
                            Text("Synced from \(locationName)")
                                .font(.headline)
                        } else {
                            Text("Synced")
                                .font(.headline)
                        }
                    } else if context.state.isConnecting {
                        Text("Connecting")
                            .font(.headline)
                    } else {
                        if context.state.isUntrustedLocation {
                            Text("Syncing — untrusted location")
                                .font(.headline)
                        } else if let locationName = context.state.trustedLocationName {
                            Text("Syncing from \(locationName)")
                                .font(.headline)
                        } else {
                            Text("Syncing Wallet")
                                .font(.headline)
                        }
                    }
                }

                DynamicIslandExpandedRegion(.bottom) {
                    if context.state.isBlocked {
                        Text("Outside trusted zone")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    } else if context.state.isSynced {
                        Text("Updated \(context.state.lastUpdated, style: .relative) ago")
                            .font(.caption2)
                            .foregroundColor(.secondary)
                    } else if context.state.isConnecting {
                        EmptyView()
                    } else {
                        VStack(spacing: 8) {
                            ProgressView(value: context.state.progress, total: 100)
                                .tint(.brand)

                            if let blocks = context.state.blocksRemaining, blocks > 0 {
                                Text("\(formatBlockCount(blocks)) blocks remaining")
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                        }
                        .padding(.horizontal)
                    }
                }
            } compactLeading: {
                Image("MoneroSymbol")
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(width: 18, height: 18)
                    .clipShape(Circle())
            } compactTrailing: {
                if context.state.isBlocked {
                    Image(systemName: "location.slash")
                        .foregroundColor(.gray)
                        .font(.caption)
                } else if context.state.isSynced {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundColor(.green)
                        .font(.caption)
                } else if context.state.isConnecting {
                    Image(systemName: "antenna.radiowaves.left.and.right")
                        .foregroundColor(.brand)
                        .font(.caption)
                } else {
                    // The folded iPhone Duo's island is narrower: when the
                    // glyph and the percent do not both fit, keep the percent.
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 4) {
                            Image(systemName: "arrow.triangle.2.circlepath")
                                .foregroundColor(.brand)
                                .font(.caption2)

                            Text("\(Int(context.state.progress))%")
                                .font(.caption.bold())
                                .foregroundColor(.brand)
                        }

                        Text("\(Int(context.state.progress))%")
                            .font(.caption.bold())
                            .foregroundColor(.brand)
                    }
                }
            } minimal: {
                if context.state.isBlocked {
                    Image(systemName: "location.slash")
                        .foregroundColor(.gray)
                } else if context.state.isSynced {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundColor(.green)
                } else if context.state.isConnecting {
                    Image(systemName: "antenna.radiowaves.left.and.right")
                        .foregroundColor(.brand)
                } else {
                    // The percent is the key fact. The minimal slot is about
                    // 31 pt wide, so "88%" may shrink a little to fit.
                    Text("\(Int(context.state.progress))%")
                        .font(.caption2.bold())
                        .foregroundColor(.brand)
                        .lineLimit(1)
                        .minimumScaleFactor(0.5)
                }
            }
        }
    }
}

// Helper to format block counts (e.g., 1500 -> "1.5K", 1500000 -> "1.50M")
private func formatBlockCount(_ count: Int) -> String {
    if count >= 1_000_000 {
        return String(format: "%.2fM", Double(count) / 1_000_000)
    } else if count >= 1_000 {
        return String(format: "%.1fK", Double(count) / 1_000)
    } else {
        return "\(count)"
    }
}

struct LockScreenView: View {
    let context: ActivityViewContext<SyncActivityAttributes>

    var body: some View {
        HStack(spacing: 16) {
            // Monero logo
            Image("MoneroSymbol")
                .resizable()
                .aspectRatio(contentMode: .fit)
                .frame(width: 44, height: 44)

            VStack(alignment: .leading, spacing: 4) {
                if context.state.isBlocked {
                    Text("Sync Paused")
                        .font(.headline)
                        .foregroundColor(.primary)

                    Text("Outside trusted zone")
                        .font(.caption)
                        .foregroundColor(.secondary)
                } else if context.state.isSynced {
                    if context.state.isUntrustedLocation {
                        Text("Synced — untrusted location")
                            .font(.headline)
                            .foregroundColor(.primary)
                    } else if let locationName = context.state.trustedLocationName {
                        Text("Synced from \(locationName)")
                            .font(.headline)
                            .foregroundColor(.primary)
                    } else {
                        Text("Wallet Synced")
                            .font(.headline)
                            .foregroundColor(.primary)
                    }

                    Text("Updated \(context.state.lastUpdated, style: .relative) ago")
                        .font(.caption)
                        .foregroundColor(.secondary)
                } else if context.state.isConnecting {
                    Text("Connecting")
                        .font(.headline)
                        .foregroundColor(.primary)
                } else {
                    if context.state.isUntrustedLocation {
                        Text("Syncing — untrusted location")
                            .font(.headline)
                            .foregroundColor(.primary)
                    } else if let locationName = context.state.trustedLocationName {
                        Text("Syncing from \(locationName)")
                            .font(.headline)
                            .foregroundColor(.primary)
                    } else {
                        Text("Syncing Wallet")
                            .font(.headline)
                            .foregroundColor(.primary)
                    }

                    ProgressView(value: context.state.progress, total: 100)
                        .tint(.brand)

                    if let blocks = context.state.blocksRemaining, blocks > 0 {
                        Text("\(formatBlockCount(blocks)) blocks remaining")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }
            }

            Spacer()

            if context.state.isBlocked {
                Image(systemName: "location.slash")
                    .font(.title)
                    .foregroundColor(.gray)
            } else if context.state.isSynced {
                Image(systemName: "checkmark.circle.fill")
                    .font(.title)
                    .foregroundColor(.green)
            } else if context.state.isConnecting {
                Image(systemName: "antenna.radiowaves.left.and.right")
                    .font(.title2)
                    .foregroundColor(.brand)
            } else {
                Text("\(Int(context.state.progress))%")
                    .font(.title2.bold())
                    .foregroundColor(.brand)
            }
        }
        .padding()
        .activityBackgroundTint(Color(.systemBackground))
    }
}
