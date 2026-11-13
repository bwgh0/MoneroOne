import SwiftUI

struct NodeSettingsView: View {
    @EnvironmentObject var walletManager: WalletManager
    @StateObject private var nodeManager = NodeManager()
    @ObservedObject private var tor = BuiltInTor.shared
    @State private var showAddNode = false
    @State private var editingNode: MoneroNode? = nil
    @State private var torEnabled = TorNetwork.isEnabled()

    var body: some View {
        List {
            // MARK: - Nodes Section
            Section {
                Toggle(isOn: $nodeManager.autoSelectEnabled) {
                    Text("Auto Select")
                }

                // Clearnet default nodes
                ForEach(nodeManager.currentDefaultNodes) { node in
                    nodeRow(node: node)
                }

                // Custom clearnet nodes
                ForEach(customClearnetNodes) { node in
                    customNodeRow(node: node)
                }
                .onDelete(perform: deleteCustomClearnetNode)

                // .onion default nodes
                ForEach(NodeManager.torNodes) { node in
                    nodeRow(node: node)
                        .disabled(!torEnabled)
                        .opacity(torEnabled ? 1.0 : 0.4)
                }

                // Custom .onion nodes
                ForEach(customOnionNodes) { node in
                    customNodeRow(node: node)
                        .disabled(!torEnabled)
                        .opacity(torEnabled ? 1.0 : 0.4)
                }
                .onDelete(perform: deleteCustomOnionNode)

                addNodeButton
            } header: {
                Text(nodeManager.isTestnet ? "Testnet Nodes" : "Nodes")
            }

            // MARK: - Tor Section
            Section {
                Toggle(isOn: $torEnabled) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Use Tor")
                        Text("Wallet sync, prices and name lookups go through Tor.")
                            .font(.caption)
                            .foregroundColor(.secondary)
                        if torEnabled, let status = torStatusText {
                            HStack(spacing: 4) {
                                Circle()
                                    .fill(torStatusColor)
                                    .frame(width: 8, height: 8)
                                Text(status)
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                                    .monospacedDigit()
                                    .contentTransition(.numericText())
                            }
                        }
                    }
                }
            } header: {
                Text("Tor")
            } footer: {
                Text("Monero One runs Tor itself.")
            }
        }
        .navigationTitle(nodeManager.isTestnet ? "Remote Node (Testnet)" : "Remote Node")
        .navigationBarTitleDisplayMode(.inline)
        .animation(.easeInOut(duration: 0.2), value: torEnabled)
        .animation(.easeInOut(duration: 0.2), value: tor.status)
        .refreshable {
            await nodeManager.refreshStats()
        }
        .task {
            await nodeManager.refreshStats()
        }
        .onChange(of: torEnabled) { _, enabled in
            handleTorToggle(enabled)
        }
        .onReceive(nodeManager.autoSelectedNode) { node in
            walletManager.setNode(url: node.url, isTrusted: node.isTrusted, login: node.login, password: node.password)
        }
        .sheet(isPresented: $showAddNode) {
            AddCustomNodeView(takenURLs: nodeManager.listedURLs()) { name, url, login, password in
                nodeManager.addCustomNode(name: name, url: url, login: login, password: password)
                Task {
                    await nodeManager.refreshStats()
                }
            }
        }
        .sheet(item: $editingNode) { node in
            EditCustomNodeView(node: node, takenURLs: nodeManager.listedURLs(except: node.url)) { name, url, login, password in
                let updatedNode = MoneroNode(name: name, url: url, login: login, password: password)
                // Compared with the Keychain copy, which is what the kit reads.
                let needsReconnect = nodeManager.needsReconnect(editing: node, to: updatedNode)
                // The saved node has the one login its URL now has.
                let saved = nodeManager.updateCustomNode(oldURL: node.url, name: name, url: url, login: login, password: password) ?? updatedNode
                if nodeManager.selectedNode.id == node.id {
                    // Keeps the selection on the node with its new name.
                    nodeManager.selectNode(saved)
                    if needsReconnect {
                        walletManager.setNode(url: url, login: saved.login, password: saved.password)
                    }
                }
                // Measure again only after a connection change. A measurement
                // re-runs auto-select, which can switch nodes.
                if needsReconnect {
                    Task {
                        await nodeManager.refreshStats()
                    }
                }
            }
        }
    }

    // MARK: - Components

    private var addNodeButton: some View {
        Button {
            showAddNode = true
        } label: {
            HStack {
                Image(systemName: "plus.circle.fill")
                    .foregroundColor(.brand)
                Text("Add Node")
            }
        }
    }

    private func customNodeRow(node: MoneroNode) -> some View {
        HStack {
            nodeRow(node: node)
            Button {
                editingNode = nodeManager.nodeForEditing(node)
            } label: {
                Image(systemName: "pencil")
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .padding(8)
            }
            .buttonStyle(.plain)
        }
    }

    private func nodeRow(node: MoneroNode) -> some View {
        let isSelected = nodeManager.selectedNode.id == node.id
        let stats = nodeManager.nodeStats[node.url]
        let isOnion = node.url.contains(".onion")

        return Button {
            if nodeManager.autoSelectEnabled {
                nodeManager.autoSelectEnabled = false
            }
            selectNode(node)
        } label: {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Text(node.name)
                            .foregroundColor(nodeManager.autoSelectEnabled && !isSelected ? .secondary : .primary)

                        if isSelected && nodeManager.autoSelectEnabled {
                            Text("Auto")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.brand)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(Capsule().fill(Color.brand.opacity(0.15)))
                        }

                        if node.hasCredentials {
                            Image(systemName: "lock.fill")
                                .font(.caption2)
                                .foregroundColor(.secondary)
                        }
                    }

                    Text(node.url)
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)

                    // Stats row
                    if isOnion {
                        HStack(spacing: 4) {
                            Circle()
                                .fill(torEnabled ? torStatusColor : Color.gray)
                                .frame(width: 8, height: 8)
                            Text(torEnabled ? "Tor" : "Requires Tor")
                                .font(.caption2)
                                .foregroundColor(.secondary)
                        }
                    } else if let stats = stats {
                        HStack(spacing: 8) {
                            HStack(spacing: 4) {
                                Circle()
                                    .fill(uptimeColor(for: stats))
                                    .frame(width: 8, height: 8)
                                if let uptime = stats.uptimeMonth {
                                    Text(String(format: "%.1f%%", uptime))
                                        .font(.caption2)
                                        .foregroundColor(.secondary)
                                } else {
                                    Text("--")
                                        .font(.caption2)
                                        .foregroundColor(.secondary)
                                }
                            }

                            if stats.authFailed {
                                Text("•")
                                    .foregroundColor(.secondary)
                                Text("Auth failed")
                                    .font(.caption2)
                                    .foregroundStyle(.red)
                            } else if let latency = stats.latencyMs {
                                Text("•")
                                    .foregroundColor(.secondary)
                                Text("\(latency)ms")
                                    .font(.caption2)
                                    .foregroundColor(.secondary)
                            } else if nodeManager.isLoadingStats {
                                ProgressView()
                                    .scaleEffect(0.5)
                            }
                        }
                    } else if nodeManager.isLoadingStats {
                        HStack(spacing: 4) {
                            ProgressView()
                                .scaleEffect(0.5)
                            Text("Checking...")
                                .font(.caption2)
                                .foregroundColor(.secondary)
                        }
                    }
                }

                Spacer()

                if isSelected {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundColor(.brand)
                }
            }
        }
        .opacity(nodeManager.autoSelectEnabled && !isSelected ? 0.5 : 1.0)
        .accessibilityValue(missingLatencyDescription(isOnion: isOnion, stats: stats))
    }

    /// Spoken when a clearnet row shows no latency. The row is otherwise
    /// silent about it, so a node that did not answer the latency test
    /// (blocked or down on this network) sounded like a VoiceOver bug.
    private func missingLatencyDescription(isOnion: Bool, stats: NodeStats?) -> String {
        guard !isOnion, let stats, stats.latencyMs == nil, !stats.authFailed else { return "" }
        return nodeManager.isLoadingStats ? String(localized: "Checking latency") : String(localized: "No response")
    }

    // MARK: - Helpers

    private func uptimeColor(for stats: NodeStats) -> Color {
        switch stats.uptimeColor {
        case .green: return .green
        case .yellow: return .yellow
        case .red: return .red
        case .unknown: return .gray
        }
    }

    /// The line under the Tor switch. None while Tor is off.
    private var torStatusText: LocalizedStringKey? {
        switch tor.status {
        case .off: return nil
        case .connecting(let progress): return "Connecting to Tor… \(progress)%"
        case .connected: return "Connected to Tor"
        case .failed: return "Tor could not connect. No node will connect until it does. Close and open Monero One to try again."
        }
    }

    /// Pending is brand, ready green, failed red, off gray.
    private var torStatusColor: Color {
        switch tor.status {
        case .off: return .gray
        case .connecting: return .brand
        case .connected: return .green
        case .failed: return .red
        }
    }

    private var customClearnetNodes: [MoneroNode] {
        nodeManager.customNodes.filter { !$0.url.contains(".onion") }
    }

    private var customOnionNodes: [MoneroNode] {
        nodeManager.customNodes.filter { $0.url.contains(".onion") }
    }

    private func selectNode(_ node: MoneroNode) {
        nodeManager.selectNode(node)
        walletManager.setNode(url: node.url, isTrusted: node.isTrusted, login: node.login, password: node.password)
    }

    /// Tor on starts built-in tor. Until tor is ready, no node connects.
    /// Tor off stops it. On an .onion node, the clearnet fallback is saved
    /// first, so the one restart on the route change opens the fallback
    /// and never looks up an .onion name directly.
    private func handleTorToggle(_ enabled: Bool) {
        guard enabled != tor.isEnabled else { return }
        if !enabled, nodeManager.selectedNode.url.contains(".onion"),
           let fallback = nodeManager.currentDefaultNodes.first {
            nodeManager.selectNode(fallback)
            walletManager.saveNode(url: fallback.url, login: fallback.login, password: fallback.password)
        }
        tor.setEnabled(enabled)
    }

    private func deleteCustomClearnetNode(at offsets: IndexSet) {
        let nodes = customClearnetNodes
        for index in offsets {
            nodeManager.removeCustomNode(nodes[index])
        }
    }

    private func deleteCustomOnionNode(at offsets: IndexSet) {
        let nodes = customOnionNodes
        for index in offsets {
            nodeManager.removeCustomNode(nodes[index])
        }
    }

}

// MARK: - Add Custom Node Sheet

struct AddCustomNodeView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var url = ""
    @State private var login = ""
    @State private var password = ""
    @State private var showAuth = false

    /// The listed URLs, from `NodeManager.listedURLs`.
    let takenURLs: Set<String>
    var onAdd: (String, String, String?, String?) -> Void

    private var isListed: Bool {
        takenURLs.contains(NodeManager.normalizedURL(url))
    }

    private var isValid: Bool {
        !name.trimmingCharacters(in: .whitespaces).isEmpty &&
        !url.trimmingCharacters(in: .whitespaces).isEmpty &&
        NodeManager.hasValidPort(nodeURL: url) &&
        !isListed
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Name", text: $name)
                        .textInputAutocapitalization(.words)
                    TextField("https://node.example.com:18089", text: $url)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                } header: {
                    Text("Node Details")
                } footer: {
                    if isListed {
                        Text("This node is already in the list")
                            .foregroundStyle(.red)
                    } else if !name.isEmpty && url.isEmpty {
                        Text("URL is required")
                            .foregroundColor(.red)
                    }
                }

                Section {
                    DisclosureGroup("Authentication", isExpanded: $showAuth) {
                        TextField("Username", text: $login)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        SecureField("Password", text: $password)
                    }
                } footer: {
                    Text("Only for nodes that need a login.")
                }
            }
            .navigationTitle("Add Node")
            .navigationBarTitleDisplayMode(.inline)
            .horizontalBarsOnDuo()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Add") {
                        let trimmedLogin = login.trimmingCharacters(in: .whitespaces)
                        let trimmedPassword = password.trimmingCharacters(in: .whitespaces)
                        onAdd(
                            name.trimmingCharacters(in: .whitespaces),
                            url.trimmingCharacters(in: .whitespaces),
                            trimmedLogin.isEmpty ? nil : trimmedLogin,
                            trimmedPassword.isEmpty ? nil : trimmedPassword
                        )
                        dismiss()
                    }
                    .disabled(!isValid)
                    .fontWeight(.semibold)
                }
            }
        }
        .presentationDetents([.medium])
    }
}

// MARK: - Edit Custom Node Sheet

struct EditCustomNodeView: View {
    @Environment(\.dismiss) private var dismiss
    let node: MoneroNode
    /// The listed URLs except this node's, from `NodeManager.listedURLs`.
    let takenURLs: Set<String>
    var onSave: (String, String, String?, String?) -> Void

    @State private var name: String = ""
    @State private var url: String = ""
    @State private var login: String = ""
    @State private var password: String = ""
    @State private var showAuth: Bool = false

    private var isListed: Bool {
        takenURLs.contains(NodeManager.normalizedURL(url))
    }

    private var isValid: Bool {
        !name.trimmingCharacters(in: .whitespaces).isEmpty &&
        !url.trimmingCharacters(in: .whitespaces).isEmpty &&
        NodeManager.hasValidPort(nodeURL: url) &&
        !isListed
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Name", text: $name)
                        .textInputAutocapitalization(.words)
                    TextField("https://node.example.com:18089", text: $url)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                } header: {
                    Text("Node Details")
                } footer: {
                    if isListed {
                        Text("This node is already in the list")
                            .foregroundStyle(.red)
                    }
                }

                Section {
                    DisclosureGroup("Authentication", isExpanded: $showAuth) {
                        TextField("Username", text: $login)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        SecureField("Password", text: $password)
                    }
                } footer: {
                    Text("Only for nodes that need a login.")
                }
            }
            .navigationTitle("Edit Node")
            .navigationBarTitleDisplayMode(.inline)
            .horizontalBarsOnDuo()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        let trimmedLogin = login.trimmingCharacters(in: .whitespaces)
                        let trimmedPassword = password.trimmingCharacters(in: .whitespaces)
                        onSave(
                            name.trimmingCharacters(in: .whitespaces),
                            url.trimmingCharacters(in: .whitespaces),
                            trimmedLogin.isEmpty ? nil : trimmedLogin,
                            trimmedPassword.isEmpty ? nil : trimmedPassword
                        )
                        dismiss()
                    }
                    .disabled(!isValid)
                    .fontWeight(.semibold)
                }
            }
            .onAppear {
                name = node.name
                url = node.url
                login = node.login ?? ""
                password = node.password ?? ""
                showAuth = node.hasCredentials
            }
        }
        .presentationDetents([.medium])
    }
}

#Preview {
    NavigationStack {
        NodeSettingsView()
            .environmentObject(WalletManager())
    }
}
