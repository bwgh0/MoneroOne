import Combine
import CryptoKit
import Network
import XCTest
@testable import MoneroOne

/// The node settings a NodeManager reads and writes in UserDefaults. The
/// tests run inside MoneroOne.app and share its UserDefaults, so a test that
/// changes them saves them first and puts them back after it. A test run
/// then leaves the simulator's own node list, selection and proxy as they
/// were.
private struct SavedNodeSettings {
    static let keys = [
        "isTestnet",
        "selectedNodeURL", "selectedTestnetNodeURL",
        "customNodes", "customTestnetNodes",
        "autoSelectNode", "autoSelectTestnetNode",
        "torEnabled",
        "nodeCredsMigratedToKeychain",
    ]

    private let values = SavedNodeSettings.keys.map { UserDefaults.standard.object(forKey: $0) }

    /// Puts each saved value back, and removes a key that had none.
    func restore() {
        for (key, value) in zip(Self.keys, values) {
            if let value {
                UserDefaults.standard.set(value, forKey: key)
            } else {
                UserDefaults.standard.removeObject(forKey: key)
            }
        }
    }
}

@MainActor
final class NodeManagerTests: XCTestCase {

    var nodeManager: NodeManager!
    private var fake: FakeNodeKeychain!
    private var savedSettings: SavedNodeSettings!

    override func setUp() async throws {
        // Start from no saved selection and no custom nodes. The fake
        // Keychain keeps selectNode from clearing the app's own node login.
        savedSettings = SavedNodeSettings()
        UserDefaults.standard.removeObject(forKey: "selectedNodeURL")
        UserDefaults.standard.removeObject(forKey: "customNodes")
        fake = FakeNodeKeychain()
        nodeManager = NodeManager(keychain: fake.keychain)
    }

    override func tearDown() async throws {
        nodeManager = nil
        fake = nil
        savedSettings.restore()
    }

    // MARK: - Default Nodes Tests

    func testDefaultNodesExist() {
        XCTAssertFalse(NodeManager.defaultNodes.isEmpty, "Should have default nodes")
        XCTAssertGreaterThanOrEqual(NodeManager.defaultNodes.count, 3, "Should have at least 3 default nodes")
    }

    func testDefaultNodesHaveValidURLs() {
        for node in NodeManager.defaultNodes {
            XCTAssertFalse(node.url.isEmpty, "Node URL should not be empty")
            XCTAssertNotNil(URL(string: node.url), "Node URL should be valid: \(node.url)")
            XCTAssertTrue(node.url.hasPrefix("https://"), "Node URL should use HTTPS: \(node.url)")
        }
    }

    func testDefaultNodesHaveNames() {
        for node in NodeManager.defaultNodes {
            XCTAssertFalse(node.name.isEmpty, "Node should have a name")
        }
    }

    // MARK: - Node Selection Tests

    func testInitialSelectedNodeIsFirstDefault() {
        let firstDefault = NodeManager.defaultNodes[0]
        XCTAssertEqual(nodeManager.selectedNode.url, firstDefault.url, "Initial selection should be first default node")
    }

    func testSelectNodeUpdatesSelection() {
        let secondNode = NodeManager.defaultNodes[1]
        nodeManager.selectNode(secondNode)

        XCTAssertEqual(nodeManager.selectedNode.url, secondNode.url, "Selected node should be updated")
    }

    func testSelectNodePersistsToUserDefaults() {
        let secondNode = NodeManager.defaultNodes[1]
        nodeManager.selectNode(secondNode)

        let savedURL = UserDefaults.standard.string(forKey: "selectedNodeURL")
        XCTAssertEqual(savedURL, secondNode.url, "Selection should be persisted to UserDefaults")
    }

    func testSelectionPersistsAcrossInstances() {
        let secondNode = NodeManager.defaultNodes[1]
        nodeManager.selectNode(secondNode)

        // Create new instance
        let newManager = NodeManager(keychain: fake.keychain)
        XCTAssertEqual(newManager.selectedNode.url, secondNode.url, "Selection should persist across instances")
    }

    // MARK: - Custom Node Tests

    func testAddCustomNode() {
        let customURL = "https://custom.node.com:18081"
        let customName = "My Custom Node"

        nodeManager.addCustomNode(name: customName, url: customURL)

        XCTAssertEqual(nodeManager.customNodes.count, 1, "Should have 1 custom node")
        XCTAssertEqual(nodeManager.customNodes[0].name, customName)
        XCTAssertEqual(nodeManager.customNodes[0].url, customURL)
    }

    func testRemoveCustomNode() {
        nodeManager.addCustomNode(name: "Test", url: "https://test.com:18081")
        let addedNode = nodeManager.customNodes[0]

        nodeManager.removeCustomNode(addedNode)

        XCTAssertTrue(nodeManager.customNodes.isEmpty, "Custom nodes should be empty after removal")
    }

    func testRemoveSelectedCustomNodeSwitchesToDefault() {
        let customURL = "https://custom.node.com:18081"
        nodeManager.addCustomNode(name: "Custom", url: customURL)
        let customNode = nodeManager.customNodes[0]

        nodeManager.selectNode(customNode)
        nodeManager.removeCustomNode(customNode)

        XCTAssertEqual(nodeManager.selectedNode.url, NodeManager.defaultNodes[0].url,
                       "Should switch to default node when selected custom node is removed")
    }

    func testCustomNodesPersistAcrossInstances() {
        nodeManager.addCustomNode(name: "Persistent", url: "https://persistent.com:18081")

        let newManager = NodeManager(keychain: fake.keychain)
        XCTAssertEqual(newManager.customNodes.count, 1, "Custom nodes should persist")
        XCTAssertEqual(newManager.customNodes[0].name, "Persistent")
    }

    // MARK: - Edit Reconnect Tests

    private let editedNode = MoneroNode(name: "Home", url: "https://home.node:18089", login: "user", password: "pass")

    func testRenameDoesNotNeedReconnect() {
        let renamed = MoneroNode(name: "Basement", url: editedNode.url, login: "user", password: "pass")
        XCTAssertFalse(NodeManager.needsReconnect(from: editedNode, to: renamed),
                       "A rename alone should keep the wallet on its connection")
    }

    func testURLChangeNeedsReconnect() {
        let moved = MoneroNode(name: editedNode.name, url: "https://other.node:18089", login: "user", password: "pass")
        XCTAssertTrue(NodeManager.needsReconnect(from: editedNode, to: moved))
    }

    func testLoginChangeNeedsReconnect() {
        let newUser = MoneroNode(name: editedNode.name, url: editedNode.url, login: "admin", password: "pass")
        let newPassword = MoneroNode(name: editedNode.name, url: editedNode.url, login: "user", password: "secret")
        let noLogin = MoneroNode(name: editedNode.name, url: editedNode.url)
        XCTAssertTrue(NodeManager.needsReconnect(from: editedNode, to: newUser))
        XCTAssertTrue(NodeManager.needsReconnect(from: editedNode, to: newPassword))
        XCTAssertTrue(NodeManager.needsReconnect(from: editedNode, to: noLogin))
    }

    func testEmptyLoginMatchesNoLogin() {
        // The edit sheet saves an empty field as nil.
        let stored = MoneroNode(name: "Open", url: "https://open.node:18089", login: "", password: "")
        let renamed = MoneroNode(name: "Open Node", url: stored.url)
        XCTAssertFalse(NodeManager.needsReconnect(from: stored, to: renamed))
    }
}

// MARK: - Node Login Keychain Tests

/// Stands in for the Keychain: items in a dictionary, with writes that can fail.
private final class FakeNodeKeychain {
    var items: [String: Data] = [:]
    /// Accounts whose writes fail, as on a locked or broken Keychain.
    var failingAccounts: Set<String> = []
    /// Writes report success but store nothing, so only the read-back catches them.
    var dropsWrites = false
    /// Reads return nothing, as on a Keychain that is still locked.
    var failsReads = false
    private(set) var writes = 0

    var keychain: NodeCredentialStore.Keychain {
        NodeCredentialStore.Keychain(
            read: { self.failsReads ? nil : self.items[$0] },
            write: { account, data in
                self.writes += 1
                guard !self.failingAccounts.contains(account) else { return false }
                if !self.dropsWrites { self.items[account] = data }
                return true
            },
            delete: { self.items[$0] = nil }
        )
    }
}

/// A custom node in the shape that builds before the Keychain move encoded
/// it, login included.
private struct LegacyNode: Codable {
    let name: String
    let url: String
    var isTrusted = false
    var login: String? = nil
    var password: String? = nil
}

@MainActor
final class NodeLoginMigrationTests: XCTestCase {

    private let suiteName = "one.monero.MoneroOneTests.NodeLoginMigration"
    private var defaults: UserDefaults!
    private var fake: FakeNodeKeychain!

    private let home = "https://home.node:18089"
    private let lab = "http://lab.node:18081"
    private let open = "https://open.node:18089"

    override func setUp() async throws {
        defaults = UserDefaults(suiteName: suiteName)
        defaults.removePersistentDomain(forName: suiteName)
        fake = FakeNodeKeychain()
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
        fake = nil
    }

    private func listKey(_ testnet: Bool) -> String {
        testnet ? "customTestnetNodes" : "customNodes"
    }

    private func storeLegacyList(_ nodes: [LegacyNode], testnet: Bool = false) throws {
        defaults.set(try JSONEncoder().encode(nodes), forKey: listKey(testnet))
    }

    /// The stored list as plain JSON objects.
    private func storedEntries(testnet: Bool = false) throws -> [[String: Any]] {
        let data = try XCTUnwrap(defaults.data(forKey: listKey(testnet)))
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [[String: Any]])
    }

    private func item(_ url: String, testnet: Bool = false) -> NodeCredentials? {
        NodeCredentialStore.loadNode(url: url, isTestnet: testnet, keychain: fake.keychain)
    }

    private func migrate() {
        NodeManager.migrateCustomNodeLogins(defaults: defaults, keychain: fake.keychain)
    }

    func testMigrationMovesLoginsToKeychain() throws {
        try storeLegacyList([
            LegacyNode(name: "Home", url: home, login: "alice", password: "hunter2"),
            LegacyNode(name: "Open", url: open),
            LegacyNode(name: "Lab", url: lab, isTrusted: true, login: "bob", password: "s3cret"),
        ])

        migrate()

        XCTAssertEqual(item(home), NodeCredentials(login: "alice", password: "hunter2"))
        XCTAssertEqual(item(lab), NodeCredentials(login: "bob", password: "s3cret"))
        XCTAssertNil(item(open))
        for entry in try storedEntries() {
            XCTAssertNil(entry["login"])
            XCTAssertNil(entry["password"])
        }
        let data = try XCTUnwrap(defaults.data(forKey: "customNodes"))
        let raw = String(decoding: data, as: UTF8.self)
        for secret in ["alice", "hunter2", "bob", "s3cret"] {
            XCTAssertFalse(raw.contains(secret), "The list must hold no login after the move")
        }
        // Everything else in the list stays as it was.
        let nodes = try JSONDecoder().decode([LegacyNode].self, from: data)
        XCTAssertEqual(nodes.map(\.name), ["Home", "Open", "Lab"])
        XCTAssertEqual(nodes.map(\.url), [home, open, lab])
        XCTAssertEqual(nodes.map(\.isTrusted), [false, false, true])
    }

    func testMigrationTwiceIsNoOp() throws {
        try storeLegacyList([
            LegacyNode(name: "Home", url: home, login: "alice", password: "hunter2"),
            LegacyNode(name: "Open", url: open),
        ])
        migrate()
        let list = defaults.data(forKey: "customNodes")
        let items = fake.items
        let writes = fake.writes

        migrate()

        XCTAssertEqual(defaults.data(forKey: "customNodes"), list)
        XCTAssertEqual(fake.items, items)
        XCTAssertEqual(fake.writes, writes, "A second run writes nothing")
    }

    func testFailedKeychainWriteKeepsLoginInList() throws {
        try storeLegacyList([
            LegacyNode(name: "Home", url: home, login: "alice", password: "hunter2"),
            LegacyNode(name: "Lab", url: lab, login: "bob", password: "s3cret"),
        ])
        fake.failingAccounts = [NodeCredentialStore.nodeAccount(url: lab, isTestnet: false)]

        migrate()

        XCTAssertEqual(item(home), NodeCredentials(login: "alice", password: "hunter2"))
        XCTAssertNil(item(lab))
        var entries = try storedEntries()
        XCTAssertNil(entries[0]["login"])
        XCTAssertEqual(entries[1]["login"] as? String, "bob", "A login whose write failed stays in the list")
        XCTAssertEqual(entries[1]["password"] as? String, "s3cret")

        // The next launch, with a working Keychain, finishes the move.
        fake.failingAccounts = []
        migrate()

        XCTAssertEqual(item(lab), NodeCredentials(login: "bob", password: "s3cret"))
        entries = try storedEntries()
        XCTAssertNil(entries[1]["login"])
        XCTAssertNil(entries[1]["password"])
    }

    func testWriteThatDoesNotReadBackKeepsLogin() throws {
        try storeLegacyList([LegacyNode(name: "Home", url: home, login: "alice", password: "hunter2")])
        fake.dropsWrites = true

        migrate()

        XCTAssertNil(item(home))
        XCTAssertEqual(try storedEntries()[0]["login"] as? String, "alice")
        XCTAssertEqual(try storedEntries()[0]["password"] as? String, "hunter2")
    }

    func testSelectedNodeKeychainLoginWins() throws {
        try storeLegacyList([
            LegacyNode(name: "Home", url: home, login: "alice", password: "old"),
            LegacyNode(name: "Home Again", url: home, login: "bob", password: "other"),
        ])
        defaults.set(home, forKey: "selectedNodeURL")
        NodeCredentialStore.save(login: "alice", password: "new", isTestnet: false, keychain: fake.keychain)

        migrate()

        XCTAssertEqual(item(home), NodeCredentials(login: "alice", password: "new"))
        for entry in try storedEntries() {
            XCTAssertNil(entry["login"], "Every copy of the URL uses its one item")
            XCTAssertNil(entry["password"])
        }
    }

    func testListLoginWinsOverAnOlderItem() throws {
        // After a downgrade, an earlier build saved a new login in the list.
        // The item still holds the old one.
        try storeLegacyList([LegacyNode(name: "Home", url: home, login: "alice", password: "changed")])
        NodeCredentialStore.saveNode(url: home, credentials: NodeCredentials(login: "alice", password: "hunter2"),
                                     isTestnet: false, keychain: fake.keychain)

        migrate()

        XCTAssertEqual(item(home), NodeCredentials(login: "alice", password: "changed"))
        XCTAssertNil(try storedEntries()[0]["password"])
    }

    func testEmptySlotTakesTheSelectedNodesItem() throws {
        // After a downgrade, an earlier build selected the node again without
        // its login, which cleared the login the wallet reads. The item kept it.
        let login = NodeCredentials(login: "alice", password: "hunter2")
        try storeLegacyList([LegacyNode(name: "Home", url: home)])
        defaults.set(home, forKey: "selectedNodeURL")
        NodeCredentialStore.saveNode(url: home, credentials: login, isTestnet: false, keychain: fake.keychain)

        migrate()

        let kit = NodeCredentialStore.load(isTestnet: false, keychain: fake.keychain)
        XCTAssertEqual(NodeCredentials(login: kit.login, password: kit.password), login)
    }

    func testEmptySlotWaitsWhileTheListHoldsANewerLogin() throws {
        // The item holds an old login, and the write of the newer one fails.
        let newer = NodeCredentials(login: "alice", password: "changed")
        try storeLegacyList([LegacyNode(name: "Home", url: home, login: "alice", password: "changed")])
        defaults.set(home, forKey: "selectedNodeURL")
        NodeCredentialStore.saveNode(url: home, credentials: NodeCredentials(login: "alice", password: "hunter2"),
                                     isTestnet: false, keychain: fake.keychain)
        fake.failingAccounts = [NodeCredentialStore.nodeAccount(url: home, isTestnet: false)]

        migrate()

        XCTAssertNil(NodeCredentialStore.load(isTestnet: false, keychain: fake.keychain).login,
                     "The old item must not reach the wallet, or it would win on the next launch")
        XCTAssertEqual(try storedEntries()[0]["password"] as? String, "changed")

        // The next launch, with a working Keychain, gives the newer login to all.
        fake.failingAccounts = []
        migrate()

        XCTAssertEqual(item(home), newer)
        let kit = NodeCredentialStore.load(isTestnet: false, keychain: fake.keychain)
        XCTAssertEqual(NodeCredentials(login: kit.login, password: kit.password), newer)
        XCTAssertNil(try storedEntries()[0]["password"])
    }

    func testEmptySlotStaysEmptyForAnUnlistedURL() throws {
        // An item that no listed node uses never reaches the wallet.
        try storeLegacyList([LegacyNode(name: "Open", url: open)])
        defaults.set(home, forKey: "selectedNodeURL")
        NodeCredentialStore.saveNode(url: home, credentials: NodeCredentials(login: "alice", password: "hunter2"),
                                     isTestnet: false, keychain: fake.keychain)

        migrate()

        let kit = NodeCredentialStore.load(isTestnet: false, keychain: fake.keychain)
        XCTAssertNil(kit.login)
        XCTAssertNil(kit.password)
    }

    func testSelectedNodeWithoutKeychainLoginUsesList() throws {
        // A phone restored from a backup: the list kept the login, the Keychain did not.
        try storeLegacyList([LegacyNode(name: "Home", url: home, login: "alice", password: "hunter2")])
        defaults.set(home, forKey: "selectedNodeURL")

        migrate()

        XCTAssertEqual(item(home), NodeCredentials(login: "alice", password: "hunter2"))
        XCTAssertNil(try storedEntries()[0]["login"])
    }

    func testTestnetListMovesToTestnetItems() throws {
        try storeLegacyList([LegacyNode(name: "Home", url: home, login: "alice", password: "hunter2")], testnet: true)

        migrate()

        XCTAssertEqual(item(home, testnet: true), NodeCredentials(login: "alice", password: "hunter2"))
        XCTAssertNil(item(home, testnet: false))
        XCTAssertNil(try storedEntries(testnet: true)[0]["login"])
    }

    func testURLListedTwiceGetsTheLastCopysLogin() throws {
        try storeLegacyList([
            LegacyNode(name: "Home", url: home, login: "alice", password: "hunter2"),
            LegacyNode(name: "Home Again", url: home, login: "bob", password: "s3cret"),
        ])

        migrate()
        let writes = fake.writes
        migrate()

        // One login per URL. Add appends, so the last copy has the newest login.
        XCTAssertEqual(item(home), NodeCredentials(login: "bob", password: "s3cret"))
        for entry in try storedEntries() {
            XCTAssertNil(entry["login"])
            XCTAssertNil(entry["password"])
        }
        XCTAssertEqual(fake.writes, writes, "A second run writes nothing")
    }

    func testURLListedTwiceWithTheItemsLoginLeavesTheList() throws {
        let login = NodeCredentials(login: "alice", password: "hunter2")
        try storeLegacyList([
            LegacyNode(name: "Home", url: home),
            LegacyNode(name: "Home Again", url: home, login: "alice", password: "hunter2"),
        ])
        NodeCredentialStore.saveNode(url: home, credentials: login, isTestnet: false, keychain: fake.keychain)
        let writesBefore = fake.writes

        migrate()

        XCTAssertEqual(item(home), login)
        XCTAssertNil(try storedEntries()[1]["login"])
        XCTAssertNil(try storedEntries()[1]["password"])
        XCTAssertEqual(fake.writes, writesBefore, "The item that the first copy uses stays as it is")
    }

    func testEmptyLoginFieldsGoWithoutWrites() throws {
        try storeLegacyList([LegacyNode(name: "Open", url: open, login: "", password: "")])

        migrate()

        XCTAssertNil(item(open))
        XCTAssertNil(try storedEntries()[0]["login"])
        XCTAssertEqual(fake.writes, 0)
    }

    func testMigratedListStillDecodesInEarlierBuilds() throws {
        // After a downgrade, an earlier build reads the list in the old shape.
        try storeLegacyList([LegacyNode(name: "Home", url: home, login: "alice", password: "hunter2")])

        migrate()

        let data = try XCTUnwrap(defaults.data(forKey: "customNodes"))
        let nodes = try JSONDecoder().decode([LegacyNode].self, from: data)
        XCTAssertEqual(nodes.first?.url, home)
        XCTAssertNil(nodes.first?.login)
    }
}

@MainActor
final class NodeLoginKeychainTests: XCTestCase {

    private var fake: FakeNodeKeychain!
    private var manager: NodeManager!

    private let home = "https://home.node:18089"
    private let moved = "https://moved.node:18089"
    private let keys = ["selectedNodeURL", "customNodes", "isTestnet"]
    private var savedSettings: SavedNodeSettings!

    override func setUp() async throws {
        savedSettings = SavedNodeSettings()
        keys.forEach { UserDefaults.standard.removeObject(forKey: $0) }
        fake = FakeNodeKeychain()
        manager = NodeManager(keychain: fake.keychain)
    }

    override func tearDown() async throws {
        manager = nil
        fake = nil
        savedSettings.restore()
    }

    private var storedList: String {
        String(decoding: UserDefaults.standard.data(forKey: "customNodes") ?? Data(), as: UTF8.self)
    }

    private func item(_ url: String) -> NodeCredentials? {
        NodeCredentialStore.loadNode(url: url, isTestnet: false, keychain: fake.keychain)
    }

    private func addHome() {
        manager.addCustomNode(name: "Home", url: home, login: "alice", password: "hunter2")
    }

    func testAddWritesItemAndKeepsListFree() {
        addHome()

        XCTAssertEqual(item(home), NodeCredentials(login: "alice", password: "hunter2"))
        for text in ["alice", "hunter2", "login", "password"] {
            XCTAssertFalse(storedList.contains(text), "The list in UserDefaults must not hold \(text)")
        }
        XCTAssertTrue(manager.customNodes[0].hasCredentials, "The row keeps its lock icon")
    }

    func testListLoadsLoginsFromKeychain() {
        addHome()

        let reloaded = NodeManager(keychain: fake.keychain)

        XCTAssertEqual(reloaded.customNodes.first?.login, "alice")
        XCTAssertEqual(reloaded.customNodes.first?.password, "hunter2")
    }

    func testEditPrefillsFromKeychain() {
        addHome()

        let prefilled = manager.nodeForEditing(MoneroNode(name: "Home", url: home))

        XCTAssertEqual(prefilled.login, "alice")
        XCTAssertEqual(prefilled.password, "hunter2")
    }

    func testEditUpdatesItem() {
        addHome()

        manager.updateCustomNode(oldURL: home, name: "Home", url: home, login: "bob", password: "s3cret")

        XCTAssertEqual(item(home), NodeCredentials(login: "bob", password: "s3cret"))
        XCTAssertFalse(storedList.contains("s3cret"))
    }

    func testEditRemovingLoginRemovesItem() {
        addHome()

        manager.updateCustomNode(oldURL: home, name: "Home", url: home, login: nil, password: nil)

        XCTAssertNil(item(home))
        XCTAssertFalse(manager.customNodes[0].hasCredentials)
    }

    func testURLChangeMovesItem() {
        addHome()

        manager.updateCustomNode(oldURL: home, name: "Home", url: moved, login: "alice", password: "hunter2")

        XCTAssertEqual(item(moved), NodeCredentials(login: "alice", password: "hunter2"))
        XCTAssertNil(item(home), "The old URL keeps no item")
        XCTAssertFalse(storedList.contains("hunter2"))
    }

    func testURLChangeWithFailedWriteKeepsLogin() {
        addHome()
        fake.failingAccounts = [NodeCredentialStore.nodeAccount(url: moved, isTestnet: false)]

        manager.updateCustomNode(oldURL: home, name: "Home", url: moved, login: "alice", password: "hunter2")

        XCTAssertNotNil(item(home), "The old item stays until the new one holds the login")
        XCTAssertTrue(storedList.contains("hunter2"), "The list keeps the login until a write goes through")
    }

    func testDeleteRemovesItem() {
        addHome()

        manager.removeCustomNode(manager.customNodes[0])

        XCTAssertNil(item(home))
    }

    func testFailedWriteOnAddKeepsLoginInList() {
        fake.failingAccounts = [NodeCredentialStore.nodeAccount(url: home, isTestnet: false)]

        addHome()

        XCTAssertNil(item(home))
        XCTAssertTrue(storedList.contains("hunter2"), "The list keeps the login until a write goes through")
        XCTAssertEqual(NodeManager(keychain: fake.keychain).customNodes.first?.password, "hunter2")

        // A later launch with a working Keychain moves it.
        fake.failingAccounts = []
        NodeManager.migrateCustomNodeLogins(keychain: fake.keychain)

        XCTAssertEqual(item(home), NodeCredentials(login: "alice", password: "hunter2"))
        XCTAssertFalse(storedList.contains("hunter2"))
    }

    // MARK: One login per URL

    private func assertListHoldsNoLogin(file: StaticString = #filePath, line: UInt = #line) {
        for text in ["alice", "hunter2", "bob", "s3cret", "login", "password"] {
            XCTAssertFalse(storedList.contains(text), "The list in UserDefaults must not hold \(text)", file: file, line: line)
        }
    }

    func testAddingAURLAgainGivesEveryCopyTheNewLogin() {
        addHome()

        manager.addCustomNode(name: "Home Again", url: home, login: "bob", password: "s3cret")

        let login = NodeCredentials(login: "bob", password: "s3cret")
        XCTAssertEqual(item(home), login)
        XCTAssertEqual(manager.customNodes.map(\.credentials), [login, login])
        assertListHoldsNoLogin()
        // The next launch keeps one copy of the URL, with the login.
        XCTAssertEqual(NodeManager(keychain: fake.keychain).customNodes.map(\.credentials), [login])
    }

    func testURLAddedAgainWithoutLoginKeepsItsLogin() {
        addHome()

        manager.addCustomNode(name: "Home Again", url: home)

        let login = NodeCredentials(login: "alice", password: "hunter2")
        XCTAssertEqual(item(home), login)
        XCTAssertEqual(manager.customNodes.map(\.credentials), [login, login])
        assertListHoldsNoLogin()
    }

    func testEditOntoAnotherNodesURLGivesEveryCopyTheLogin() {
        addHome()
        manager.addCustomNode(name: "Lab", url: moved, login: "bob", password: "s3cret")

        manager.updateCustomNode(oldURL: moved, name: "Lab", url: home, login: "bob", password: "s3cret")

        let login = NodeCredentials(login: "bob", password: "s3cret")
        XCTAssertEqual(item(home), login)
        XCTAssertNil(item(moved), "No listed node uses the old URL now")
        XCTAssertEqual(manager.customNodes.map(\.credentials), [login, login])
        assertListHoldsNoLogin()
        XCTAssertEqual(NodeManager(keychain: fake.keychain).customNodes.map(\.credentials), [login])
    }

    func testNodeMovedWithoutLoginOntoAListedURLTakesItsLogin() {
        addHome()
        manager.addCustomNode(name: "Lab", url: moved)

        let saved = manager.updateCustomNode(oldURL: moved, name: "Lab", url: home)

        // The edit sheet selects this node and gives its login to the wallet.
        let login = NodeCredentials(login: "alice", password: "hunter2")
        XCTAssertEqual(saved?.credentials, login)
        XCTAssertEqual(item(home), login)
        XCTAssertEqual(manager.customNodes.map(\.credentials), [login, login])
        assertListHoldsNoLogin()
    }

    func testAddWithoutLoginKeepsTheItemWhenTheLoadReadFailed() {
        addHome()
        fake.failsReads = true
        let reloaded = NodeManager(keychain: fake.keychain)
        XCTAssertFalse(reloaded.customNodes[0].hasCredentials, "The list loaded without the login")
        fake.failsReads = false

        reloaded.addCustomNode(name: "Home Again", url: home)

        let login = NodeCredentials(login: "alice", password: "hunter2")
        XCTAssertEqual(item(home), login, "The item stays")
        XCTAssertEqual(reloaded.customNodes.map(\.credentials), [login, login])
    }

    func testClearingTheLoginOnOneCopyClearsEveryCopy() {
        addHome()
        manager.addCustomNode(name: "Home Again", url: home)

        manager.updateCustomNode(oldURL: home, name: "Home", url: home)

        XCTAssertNil(item(home))
        XCTAssertEqual(manager.customNodes.map(\.credentials), [NodeCredentials.none, NodeCredentials.none])
        XCTAssertEqual(NodeManager(keychain: fake.keychain).customNodes.map(\.credentials), [NodeCredentials.none])
        assertListHoldsNoLogin()
    }

    func testEditOntoTheSelectedURLGivesTheWalletItsLogin() {
        addHome()
        manager.selectNode(manager.customNodes[0])
        manager.addCustomNode(name: "Lab", url: moved, login: "bob", password: "s3cret")

        manager.updateCustomNode(oldURL: moved, name: "Lab", url: home, login: "bob", password: "s3cret")

        let kit = NodeCredentialStore.load(isTestnet: false, keychain: fake.keychain)
        XCTAssertEqual(item(home), NodeCredentials(login: "bob", password: "s3cret"))
        XCTAssertEqual(NodeCredentials(login: kit.login, password: kit.password), item(home))
    }

    func testAddWithoutLoginTakesOverAPendingLogin() {
        // The first write fails, so the login waits in the list.
        fake.failingAccounts = [NodeCredentialStore.nodeAccount(url: home, isTestnet: false)]
        addHome()

        manager.addCustomNode(name: "Home Again", url: home)

        // The new copy takes the waiting login, and both keep it in the list
        // while the write still fails.
        let login = NodeCredentials(login: "alice", password: "hunter2")
        XCTAssertNil(item(home))
        XCTAssertEqual(manager.customNodes.map(\.credentials), [login, login])
        // The next launch keeps one copy, and the login still waits in it.
        XCTAssertEqual(NodeManager(keychain: fake.keychain).customNodes.map(\.credentials), [login])
        XCTAssertTrue(storedList.contains("hunter2"))

        // A later launch with a working Keychain moves it.
        fake.failingAccounts = []
        NodeManager.migrateCustomNodeLogins(keychain: fake.keychain)

        XCTAssertEqual(item(home), login)
        XCTAssertFalse(storedList.contains("hunter2"))
    }

    func testNewLoginOfTheSelectedURLReachesTheWallet() {
        addHome()
        manager.selectNode(manager.customNodes[0])

        manager.addCustomNode(name: "Home Again", url: home, login: "bob", password: "s3cret")

        // Else the launch migration would let the old login win.
        let kit = NodeCredentialStore.load(isTestnet: false, keychain: fake.keychain)
        XCTAssertEqual(kit.login, "bob")
        XCTAssertEqual(kit.password, "s3cret")
    }

    func testOlderBuildsLoginEditOfTheSelectedNodeWinsAfterUpgrade() throws {
        addHome()
        manager.selectNode(manager.customNodes[0])
        // After a downgrade, an earlier build edits the selected node's login.
        // It writes the new login to the list and to the selected-node login.
        // The item keeps the old login.
        let legacy = [LegacyNode(name: "Home", url: home, login: "alice", password: "changed")]
        UserDefaults.standard.set(try JSONEncoder().encode(legacy), forKey: "customNodes")
        NodeCredentialStore.save(login: "alice", password: "changed", isTestnet: false, keychain: fake.keychain)

        // The upgrade: the launch migration runs, then the list loads.
        let upgraded = NodeManager(keychain: fake.keychain)

        let changed = NodeCredentials(login: "alice", password: "changed")
        XCTAssertEqual(item(home), changed)
        let kit = NodeCredentialStore.load(isTestnet: false, keychain: fake.keychain)
        XCTAssertEqual(NodeCredentials(login: kit.login, password: kit.password), changed)
        XCTAssertEqual(upgraded.customNodes.map(\.credentials), [changed])
        XCTAssertFalse(storedList.contains("changed"))
        XCTAssertFalse(storedList.contains("hunter2"))
    }

    func testSelectingNodeGivesKitItsLogin() {
        addHome()

        manager.selectNode(manager.customNodes[0])

        // The wallet reads this pair when it starts (MoneroWallet.defaultNode).
        let kit = NodeCredentialStore.load(isTestnet: false, keychain: fake.keychain)
        XCTAssertEqual(kit.login, "alice")
        XCTAssertEqual(kit.password, "hunter2")
    }

    // MARK: needsReconnect against the Keychain copy

    func testSelectedNodeRenameKeepsConnection() {
        addHome()
        manager.selectNode(manager.customNodes[0])

        let renamed = MoneroNode(name: "Basement", url: home, login: "alice", password: "hunter2")

        XCTAssertFalse(manager.needsReconnect(editing: manager.customNodes[0], to: renamed))
    }

    func testSelectedNodeLoginChangeReconnects() {
        addHome()
        manager.selectNode(manager.customNodes[0])

        let changed = MoneroNode(name: "Home", url: home, login: "alice", password: "changed")

        XCTAssertTrue(manager.needsReconnect(editing: manager.customNodes[0], to: changed))
    }

    func testSelectedNodeMissingKitLoginReconnects() {
        // A phone restored from a backup: the node shows its login, but the
        // login the kit reads at start is gone. Saving it again must reconnect.
        addHome()
        manager.selectNode(manager.customNodes[0])
        NodeCredentialStore.clear(isTestnet: false, keychain: fake.keychain)

        let unchanged = MoneroNode(name: "Home", url: home, login: "alice", password: "hunter2")

        XCTAssertTrue(manager.needsReconnect(editing: manager.customNodes[0], to: unchanged))
    }

    func testUnselectedNodeComparesWithItsItem() {
        addHome()
        let node = manager.customNodes[0]
        XCTAssertNotEqual(manager.selectedNode.id, node.id)

        let renamed = MoneroNode(name: "Basement", url: home, login: "alice", password: "hunter2")
        let changed = MoneroNode(name: "Home", url: home, login: "alice", password: "changed")

        XCTAssertFalse(manager.needsReconnect(editing: node, to: renamed))
        XCTAssertTrue(manager.needsReconnect(editing: node, to: changed))
    }
}

// MARK: - Duplicate URLs

@MainActor
final class NodeDuplicateURLTests: XCTestCase {

    private var fake: FakeNodeKeychain!
    private let home = "https://home.node:18089"
    private let lab = "http://lab.node:18081"
    private let keys = ["selectedNodeURL", "customNodes", "isTestnet"]
    private var savedSettings: SavedNodeSettings!

    override func setUp() async throws {
        savedSettings = SavedNodeSettings()
        keys.forEach { UserDefaults.standard.removeObject(forKey: $0) }
        fake = FakeNodeKeychain()
    }

    override func tearDown() async throws {
        fake = nil
        savedSettings.restore()
    }

    private func storeList(_ nodes: [LegacyNode]) throws {
        UserDefaults.standard.set(try JSONEncoder().encode(nodes), forKey: "customNodes")
    }

    private func storedEntries() throws -> [[String: Any]] {
        let data = try XCTUnwrap(UserDefaults.standard.data(forKey: "customNodes"))
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [[String: Any]])
    }

    // MARK: Port out of range

    func testANodeURLWithAPortOutOfRangeIsNotValid() {
        for url in ["http://example.com:180891", "http://example.com:99999", "https://example.com:65536", "http://example.com:0",
                    "http://example.com:99999999999999999999999", "http://user:pw@example.com:70000/path", "http://[::1]:70000",
                    "example.com:99999", "http://example.com:18a", "http://example.com:-1", " http://example.com:180891 "] {
            XCTAssertFalse(NodeManager.hasValidPort(nodeURL: url), url)
        }
        for url in ["http://example.com:18089", "https://example.com:443", "http://example.com:65535", "http://example.com:1",
                    "https://example.com", "http://example.com/", "http://example.com:", "http://user:pw@example.com:18081/path",
                    "http://us:er:pw@example.com", "http://[::1]:18081", "http://[::1]", "abcdef.onion:18081",
                    "http://example.com/a:99999", " https://node.example.com:18089/ "] + NodeManager.defaultNodes.map(\.url) {
            XCTAssertTrue(NodeManager.hasValidPort(nodeURL: url), url)
        }
    }

    /// A saved node whose port is above 65535 (a typo of 18089) made the
    /// latency check trap at each open of Remote Node. It gets no check.
    @MainActor
    func testLatencyOfASavedNodeWithAPortOutOfRangeIsNilWithNoTrap() async {
        // Tor off: on a blocked route the check ends before it reads the port.
        let key = TorNetwork.enabledKey
        let saved = UserDefaults.standard.object(forKey: key)
        let savedLive = TorNetwork.liveProxy
        addTeardownBlock {
            if let saved {
                UserDefaults.standard.set(saved, forKey: key)
            } else {
                UserDefaults.standard.removeObject(forKey: key)
            }
            TorNetwork.setLiveProxy(savedLive)
        }
        UserDefaults.standard.set(false, forKey: key)
        TorNetwork.setLiveProxy(nil)
        XCTAssertEqual(TorNetwork.currentRoute(), .direct)
        for url in ["http://example.com:180891", "http://example.com:99999", "http://example.com:0",
                    "http://example.com:99999999999999999999999"] {
            let latency = await NodeManager(keychain: fake.keychain).measureLatency(for: MoneroNode(name: "Typo", url: url))
            XCTAssertNil(latency, url)
        }
    }

    func testNormalizedURL() {
        XCTAssertEqual(NodeManager.normalizedURL("  HTTPS://Node.Example.COM:18089/ \n"), "https://node.example.com:18089")
        XCTAssertEqual(NodeManager.normalizedURL("http://node.example.com:18081//"), "http://node.example.com:18081")
        XCTAssertEqual(NodeManager.normalizedURL("http://Alice:PW@Node.Example.com:18081"), "http://Alice:PW@node.example.com:18081")
        XCTAssertEqual(NodeManager.normalizedURL("http://node.example.com:18081/RPC"), "http://node.example.com:18081/RPC")
        XCTAssertEqual(NodeManager.normalizedURL("Node.Example.com:18081"), "node.example.com:18081")
        // Another scheme or port is another node.
        XCTAssertNotEqual(NodeManager.normalizedURL("http://node.example.com:443"), NodeManager.normalizedURL("https://node.example.com:443"))
        XCTAssertNotEqual(NodeManager.normalizedURL("http://node.example.com:18081"), NodeManager.normalizedURL("http://node.example.com:18089"))
    }

    func testListedURLsHoldEveryListedNode() {
        let manager = NodeManager(keychain: fake.keychain)
        manager.addCustomNode(name: "Home", url: home)

        let listed = manager.listedURLs()

        for node in NodeManager.defaultNodes + NodeManager.torNodes {
            XCTAssertTrue(listed.contains(NodeManager.normalizedURL(node.url)), node.url)
        }
        XCTAssertTrue(listed.contains(NodeManager.normalizedURL("https://HOME.node:18089/")), "A URL in another case is listed")
        XCTAssertFalse(listed.contains(NodeManager.normalizedURL(lab)))
    }

    func testListedURLsLeaveOutTheEditedNode() {
        let manager = NodeManager(keychain: fake.keychain)
        manager.addCustomNode(name: "Home", url: home)
        manager.addCustomNode(name: "Lab", url: lab)

        let listed = manager.listedURLs(except: home)

        XCTAssertFalse(listed.contains(NodeManager.normalizedURL(home)), "The edited node can keep its own URL")
        XCTAssertTrue(listed.contains(NodeManager.normalizedURL(lab)), "Another node's URL is still taken")
        XCTAssertTrue(listed.contains(NodeManager.normalizedURL(NodeManager.defaultNodes[0].url)))
    }

    func testStoredCopiesOfAURLLoadAsOneNode() throws {
        // Earlier builds let the same URL be added twice. The second copy's
        // login still waits in the list.
        try storeList([
            LegacyNode(name: "Home", url: home),
            LegacyNode(name: "Lab", url: lab),
            LegacyNode(name: "Home Again", url: home, login: "alice", password: "hunter2"),
        ])
        fake.failingAccounts = [NodeCredentialStore.nodeAccount(url: home, isTestnet: false)]
        UserDefaults.standard.set(home, forKey: "selectedNodeURL")

        let manager = NodeManager(keychain: fake.keychain)

        XCTAssertEqual(manager.customNodes.map(\.url), [home, lab])
        XCTAssertEqual(manager.customNodes.map(\.name), ["Home", "Lab"], "The first copy keeps its name and place")
        XCTAssertEqual(manager.customNodes[0].credentials, NodeCredentials(login: "alice", password: "hunter2"),
                       "The login of the dropped copy stays")
        let entries = try storedEntries()
        XCTAssertEqual(entries.compactMap { $0["url"] as? String }, [home, lab], "The list is saved without the copy")
        XCTAssertEqual(entries[0]["password"] as? String, "hunter2", "The login keeps waiting for its Keychain write")
        XCTAssertEqual(manager.selectedNode.url, home)
        XCTAssertEqual(UserDefaults.standard.string(forKey: "selectedNodeURL"), home, "The selection stays")
    }

    func testListWithoutCopiesIsNotSavedAgain() throws {
        try storeList([LegacyNode(name: "Home", url: home), LegacyNode(name: "Lab", url: lab)])
        let before = try XCTUnwrap(UserDefaults.standard.data(forKey: "customNodes"))

        _ = NodeManager(keychain: fake.keychain)

        XCTAssertEqual(UserDefaults.standard.data(forKey: "customNodes"), before)
    }

    func testAutoSelectSkipsANodeThatTurnsDownItsLogin() {
        // Set before the manager loads it, so no deferred auto-select runs.
        UserDefaults.standard.set(true, forKey: "autoSelectNode")
        let manager = NodeManager(keychain: fake.keychain)
        manager.addCustomNode(name: "Home", url: home, login: "alice", password: "wrong")
        let hashvault = NodeManager.defaultNodes[1].url
        manager.nodeStats = [
            home: NodeStats(uptimeMonth: 100, uptimeYear: 100, isUp: true, latencyMs: 1, authFailed: true),
            hashvault: NodeStats(uptimeMonth: 99, uptimeYear: 99, isUp: true, latencyMs: 80),
        ]

        manager.selectBestNode()

        XCTAssertEqual(manager.selectedNode.url, hashvault)
    }
}

// MARK: - Restart on a node change

/// A wallet with no wallet2 behind it. Its stop can be held open, as a dead
/// node holds a real stop open. It counts the pauses that do not wait, and
/// logs the pause that waits.
@MainActor
private final class SpyWallet: MoneroWallet {
    var stopGate: Gate?
    var log: @MainActor (String) -> Void = { _ in }
    private(set) var pauseCount = 0

    override func stopAsync() async {
        log("stop")
        await stopGate?.wait()
        log("stopped")
    }

    override func pauseSync() {
        pauseCount += 1
    }

    override func pauseSyncAsync() async {
        log("paused")
    }

    override func startSync() {
        log("startSync")
    }

    override func refresh() {
        log("refresh")
    }

    /// The main address this wallet reports. Empty, as with no kit.
    var mainAddress = ""
    override var primaryAddress: String { mainAddress }

    /// The address the opened wallet file reports, and the error text of a
    /// hardware open that failed. Empty, as with no kit.
    var openedAddress = ""
    override var openedPrimaryAddress: String { openedAddress }
    var openError = ""
    override var deviceOpenError: String { openError }

    /// Whether the node answered this wallet in this session. False, as
    /// with no kit.
    var answered = false
    override var nodeAnswered: Bool { answered }

    /// What Backup Seed's other formats and Export View Key read from the
    /// live wallet. Nil, as with no kit.
    var legacyWords: [String]?
    override func getLegacySeed() -> [String]? { legacyWords }
    var polyseedWords: [String]?
    override func getPolyseed() -> [String]? { polyseedWords }
    var viewKey: String?
    override var secretViewKey: String? { viewKey }

    /// The proxy this wallet opened with. Nil, as with no kit.
    var routeText: String?
    override var proxyText: String? { routeText }
}

/// The order of the steps a test watches.
@MainActor
private final class EventLog {
    private(set) var items: [String] = []

    func add(_ item: String) {
        items.append(item)
    }
}

/// Holds each waiter until it opens.
@MainActor
private final class Gate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        guard !isOpen else { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func open() {
        isOpen = true
        waiters.forEach { $0.resume() }
        waiters.removeAll()
    }
}

/// A node, login or proxy change restarts the wallet for every wallet type.
@MainActor
final class NodeChangeRestartTests: XCTestCase {

    private let seed = ["abandon", "ability", "able", "about"]
    private let pin = "123456"
    private let trezor = WalletSource.hardware(.trezor(TrezorBinding(model: "Safe 7", deviceId: "T1")))
    private var savedSettings: SavedNodeSettings!

    override func setUp() async throws {
        savedSettings = SavedNodeSettings()
        ["selectedNodeURL", "customNodes", "isTestnet"].forEach { UserDefaults.standard.removeObject(forKey: $0) }
    }

    override func tearDown() async throws {
        savedSettings.restore()
    }

    private func wallet(_ source: WalletSource) -> WalletInfo {
        WalletInfo(id: UUID(), name: "Wallet", source: source, createdAt: Date(), restoreHeight: 0, syncResetCount: 0,
                   userCreatedSubaddressIndices: [], cachedPrimaryAddress: nil, cachedBalance: nil)
    }

    private func restartKeys(
        for wallet: WalletInfo?,
        isUnlocked: Bool = true,
        seed: [String]? = nil,
        pin: String? = "123456",
        session: WalletManager.HardwareSessionState = .idle,
        switching: Bool = false
    ) -> WalletManager.RestartKeys? {
        WalletManager.restartKeys(for: wallet, isUnlocked: isUnlocked, currentSeed: seed, currentPin: pin,
                                  hardwareSession: session, isSwitchingWallet: switching)
    }

    /// A manager that ran one restart, so `first` is its open wallet. No
    /// wallet2 runs, and the node is a closed local port.
    private func managerRunning(_ info: WalletInfo, keys: WalletManager.RestartKeys) async -> (WalletManager, SpyWallet) {
        UserDefaults.standard.set("http://localhost:1", forKey: "selectedNodeURL")
        let manager = WalletManager()
        manager.activeWallet = info
        manager.isUnlocked = true
        let first = SpyWallet()
        manager.openRestartedWalletForTesting = { _ in first }
        XCTAssertTrue(manager.restartActiveWallet(with: keys))
        await manager.restartTask?.value
        XCTAssertTrue(manager.moneroWallet === first)
        XCTAssertEqual(first.pauseCount, 0, "Sync runs when nothing paused it")
        return (manager, first)
    }

    func testEveryWalletTypeRestarts() {
        let seeded = wallet(.seed(.polyseed))
        let viewOnly = wallet(.viewOnly)
        let hardware = wallet(trezor)

        XCTAssertEqual(restartKeys(for: seeded, seed: seed), .seed(seed))
        XCTAssertEqual(restartKeys(for: viewOnly), .viewKeys(walletId: viewOnly.id, pin: pin))
        XCTAssertEqual(restartKeys(for: hardware), .viewKeys(walletId: hardware.id, pin: pin),
                       "A Trezor wallet opens watch-only from its view keys, without the device")
    }

    func testAViewOnlyWalletDoesNotRestartFromALeftoverSeed() {
        let viewOnly = wallet(.viewOnly)

        XCTAssertEqual(restartKeys(for: viewOnly, seed: seed), .viewKeys(walletId: viewOnly.id, pin: pin))
    }

    func testNoRestartWithoutTheSecret() {
        XCTAssertNil(restartKeys(for: wallet(.seed(.bip39)), seed: nil))
        XCTAssertNil(restartKeys(for: wallet(.viewOnly), pin: nil))
        XCTAssertNil(restartKeys(for: wallet(trezor), pin: nil))
    }

    func testNoRestartWhileLocked() {
        XCTAssertNil(restartKeys(for: wallet(.seed(.legacy)), isUnlocked: false, seed: seed))
        XCTAssertNil(restartKeys(for: wallet(.viewOnly), isUnlocked: false))
        XCTAssertNil(restartKeys(for: wallet(trezor), isUnlocked: false))
        XCTAssertNil(restartKeys(for: nil))
    }

    func testNoRestartWhileATrezorSessionHoldsTheWallet() {
        let hardware = wallet(trezor)
        let running: [WalletManager.HardwareSessionState] = [
            .connecting, .openingFull, .syncingFull(progress: 0.5, blocksRemaining: 10),
            .syncingKeyImages, .signing, .broadcasting, .tearingDown,
        ]
        let ended: [WalletManager.HardwareSessionState] = [.idle, .complete(message: "Done"), .failed(message: "Failed")]

        for state in running {
            XCTAssertNil(restartKeys(for: hardware, session: state), "\(state)")
        }
        for state in ended {
            XCTAssertEqual(restartKeys(for: hardware, session: state), .viewKeys(walletId: hardware.id, pin: pin), "\(state)")
        }
    }

    func testNoRestartWhileAWalletSwitchRuns() {
        // A change during a switch waits until the switch ends.
        XCTAssertNil(restartKeys(for: wallet(.viewOnly), switching: true))
        XCTAssertNil(restartKeys(for: wallet(.seed(.polyseed)), seed: seed, switching: true))
        XCTAssertNil(restartKeys(for: wallet(trezor), switching: true))
    }

    func testASwitchWaitsForASlowRestartStop() async throws {
        let info = wallet(.viewOnly)
        let (manager, old) = await managerRunning(info, keys: .viewKeys(walletId: info.id, pin: pin))
        let events = EventLog()
        let stop = Gate()
        old.stopGate = stop
        old.log = events.add
        manager.openRestartedWalletForTesting = { _ in events.add("open"); return SpyWallet() }

        XCTAssertTrue(manager.restartActiveWallet(with: .viewKeys(walletId: info.id, pin: pin)))
        // Without a PIN in memory the switch throws before it opens a wallet.
        let switching = Task {
            try? await manager.completeSwitchToWallet(target: self.wallet(.viewOnly))
            events.add("switch done")
        }
        try await Task.sleep(nanoseconds: 1_000_000_000)
        XCTAssertEqual(events.items, ["stop"], "The switch waits while the old wallet stops")

        stop.open()
        await switching.value

        XCTAssertEqual(events.items, ["stop", "stopped", "switch done"], "The cancelled restart opens no wallet")
        XCTAssertNil(manager.moneroWallet)
    }

    func testALockDuringASlowRestartStopOpensNoWallet() async {
        let info = wallet(.seed(.polyseed))
        let (manager, old) = await managerRunning(info, keys: .seed(seed))
        let events = EventLog()
        let stop = Gate()
        old.stopGate = stop
        old.log = events.add
        manager.openRestartedWalletForTesting = { _ in events.add("open"); return SpyWallet() }

        XCTAssertTrue(manager.restartActiveWallet(with: .seed(seed)))
        manager.lock()
        // An unlock comes in while the old wallet still stops.
        manager.isUnlocked = true
        stop.open()
        await manager.restartTask?.value

        XCTAssertEqual(events.items, ["stop", "stopped"], "The restart opens no wallet after a lock")
        XCTAssertNil(manager.moneroWallet)
    }

    func testABackgroundPauseDuringASlowRestartWaitsUntilTheNewWalletPauses() async throws {
        let info = wallet(trezor)
        let (manager, old) = await managerRunning(info, keys: .viewKeys(walletId: info.id, pin: pin))
        let events = EventLog()
        let stop = Gate()
        old.stopGate = stop
        old.log = events.add
        let new = SpyWallet()
        new.log = events.add
        manager.openRestartedWalletForTesting = { _ in events.add("open"); return new }

        XCTAssertTrue(manager.restartActiveWallet(with: .viewKeys(walletId: info.id, pin: pin)))
        // The app goes to the background while the old wallet still stops.
        let background = Task {
            await manager.pauseSyncAsync()
            events.add("pause done")
        }
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(events.items, ["stop"], "The pause waits for the restart")

        stop.open()
        await background.value

        XCTAssertEqual(events.items, ["stop", "stopped", "open", "paused", "pause done"],
                       "The new wallet has paused before iOS can suspend the app")
        XCTAssertTrue(manager.moneroWallet === new)
        XCTAssertEqual(new.pauseCount, 1, "The restart pauses the new wallet too")
    }

    func testAReturnToTheForegroundDuringASlowRestartLeavesTheNewWalletSyncing() async throws {
        let info = wallet(.viewOnly)
        let (manager, old) = await managerRunning(info, keys: .viewKeys(walletId: info.id, pin: pin))
        let events = EventLog()
        let stop = Gate()
        old.stopGate = stop
        old.log = events.add
        let new = SpyWallet()
        new.log = events.add
        manager.openRestartedWalletForTesting = { _ in events.add("open"); return new }

        XCTAssertTrue(manager.restartActiveWallet(with: .viewKeys(walletId: info.id, pin: pin)))
        let background = Task {
            await manager.pauseSyncAsync()
            events.add("pause done")
        }
        try await Task.sleep(nanoseconds: 300_000_000)
        // The app comes back before the old wallet has stopped.
        manager.resumeSync()
        stop.open()
        await background.value

        XCTAssertEqual(events.items, ["stop", "stopped", "open", "pause done"], "Nothing pauses the new wallet")
        XCTAssertTrue(manager.moneroWallet === new)
        XCTAssertEqual(new.pauseCount, 0)
    }

    /// Seen on the iPhone Duo: each trip to the background dropped the
    /// status from "Synced" to the step ladder ("Stage: synced → syncing"
    /// with the same daemon and wallet height), and on return the ladder
    /// showed until wallet2 sent "synced" again.
    func testABackgroundPauseKeepsSyncedThroughTheReturnToTheApp() async throws {
        let info = wallet(.viewOnly)
        let (manager, running) = await managerRunning(info, keys: .viewKeys(walletId: info.id, pin: pin))
        running.syncState = .synced
        // The height updates count once per 0.5 s; the open sent the first.
        try await Task.sleep(nanoseconds: 600_000_000)
        XCTAssertEqual(manager.syncState, .synced)
        XCTAssertEqual(manager.connectionStage, .synced)

        await manager.pauseSyncAsync()
        XCTAssertEqual(manager.syncState, .synced, "The background pause keeps the sync state")

        // wallet2 sends a last height after the pause.
        running.daemonHeight = 100
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(manager.connectionStage, .synced, "The status row stays on Synced in the background")

        manager.resumeSync()
        XCTAssertEqual(manager.syncState, .synced, "The return to the app shows Synced, not the ladder")
        XCTAssertEqual(manager.connectionStage, .synced)
    }

    /// Seen on max27 (send-during-stop QA, 2026-11-10): Home, more than the
    /// Auto-Lock time, back to the app (it locks), PIN. The reopened wallet
    /// stayed on "Scanning..." with its sync updates dropped, and pull to
    /// refresh did nothing, until the app was killed. The background pause
    /// ended only on an unlocked return.
    func testALockOnTheReturnToTheAppEndsTheBackgroundPause() async throws {
        let info = wallet(.viewOnly)
        let keys = WalletManager.RestartKeys.viewKeys(walletId: info.id, pin: pin)
        let (manager, _) = await managerRunning(info, keys: keys)

        await manager.pauseSyncAsync()
        XCTAssertTrue(manager.isSyncBlocked)
        // Auto-Lock: the return to the app locks it first.
        manager.lock()
        manager.appDidBecomeActive()
        XCTAssertFalse(manager.isSyncBlocked, "The background pause ends with the background, also on a locked return")

        // The PIN opens the wallet again.
        manager.isUnlocked = true
        let reopened = SpyWallet()
        manager.openRestartedWalletForTesting = { _ in reopened }
        XCTAssertTrue(manager.restartActiveWallet(with: keys))
        await manager.restartTask?.value
        XCTAssertTrue(manager.moneroWallet === reopened)
        XCTAssertEqual(reopened.pauseCount, 0, "Nothing pauses the reopened wallet")

        reopened.syncState = .synced
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(manager.syncState, .synced, "The reopened wallet's sync updates reach Home")
    }

    func testANodeChangeDuringASwitchRestartsTheWalletWhenTheSwitchEnds() async {
        let activeIdKey = "one.monero.walletStore.activeWalletId"
        let savedActiveId = UserDefaults.standard.string(forKey: activeIdKey)
        let savedLogin = NodeCredentialStore.load(isTestnet: false)
        defer {
            UserDefaults.standard.set(savedActiveId, forKey: activeIdKey)
            NodeCredentialStore.save(login: savedLogin.login, password: savedLogin.password, isTestnet: false)
        }
        let info = wallet(.viewOnly)
        let target = wallet(.viewOnly)
        let (manager, _) = await managerRunning(info, keys: .viewKeys(walletId: info.id, pin: pin))
        manager.setCurrentPinForTesting(pin)
        manager.wallets = [info, target]
        let opened = EventLog()
        let new = SpyWallet()
        manager.openRestartedWalletForTesting = { keys in
            if case .viewKeys(let id, _) = keys { opened.add(id.uuidString) }
            return new
        }

        XCTAssertNotNil(manager.prepareSwitchToWallet(id: target.id))
        let restartBeforeTheChange = manager.restartTask
        let switching = Task { try await manager.completeSwitchToWallet(target: target) }
        // The node changes while the switch runs.
        manager.setNode(url: "http://localhost:2")
        XCTAssertTrue(manager.restartTask == restartBeforeTheChange, "No restart runs during the switch")

        // A cancel ends the switch before it reads the Keychain, which this
        // test does not use.
        switching.cancel()
        _ = await switching.result
        XCTAssertFalse(manager.isSwitchingWallet)
        XCTAssertFalse(manager.restartTask == restartBeforeTheChange, "The switch ends with a restart")
        await manager.restartTask?.value

        XCTAssertEqual(opened.items, [target.id.uuidString], "One restart opens the wallet the switch went to")
        XCTAssertTrue(manager.moneroWallet === new)
    }

    func testAutoSelectSendsTheNodeItSwitchesTo() {
        // Set before the manager loads it, so no deferred auto-select runs.
        UserDefaults.standard.set(true, forKey: "autoSelectNode")
        let manager = NodeManager(keychain: FakeNodeKeychain().keychain)
        let moneroOne = NodeManager.defaultNodes[0].url
        let hashvault = NodeManager.defaultNodes[1].url
        manager.selectNode(NodeManager.defaultNodes[0])
        manager.nodeStats = [
            moneroOne: NodeStats(uptimeMonth: 100, uptimeYear: 100, isUp: true, latencyMs: 400),
            hashvault: NodeStats(uptimeMonth: 100, uptimeYear: 100, isUp: true, latencyMs: 20),
        ]
        var sent: [String] = []
        let subscription = manager.autoSelectedNode.sink { sent.append($0.url) }
        defer { subscription.cancel() }

        manager.selectBestNode()
        manager.selectBestNode()

        XCTAssertEqual(manager.selectedNode.url, hashvault)
        XCTAssertEqual(sent, [hashvault], "Sent once, on the switch")
    }

    func testAutoSelectSendsNothingWithoutASwitch() {
        UserDefaults.standard.set(true, forKey: "autoSelectNode")
        let manager = NodeManager(keychain: FakeNodeKeychain().keychain)
        let moneroOne = NodeManager.defaultNodes[0].url
        manager.selectNode(NodeManager.defaultNodes[0])
        manager.nodeStats = [moneroOne: NodeStats(uptimeMonth: 100, uptimeYear: 100, isUp: true, latencyMs: 20)]
        var sent: [String] = []
        let subscription = manager.autoSelectedNode.sink { sent.append($0.url) }
        defer { subscription.cancel() }

        manager.selectBestNode()
        manager.autoSelectEnabled = false
        manager.nodeStats[NodeManager.defaultNodes[1].url] = NodeStats(uptimeMonth: 100, uptimeYear: 100, isUp: true, latencyMs: 1)
        manager.selectBestNode()

        XCTAssertEqual(manager.selectedNode.url, moneroOne)
        XCTAssertEqual(sent, [], "Nothing is sent while the best node is selected or auto-select is off")
    }

    // MARK: N8: a retry on an onion node closes its tor circuits first

    private let usOnion = "5tvl5acn3sm7id4gzc4mj6n7lrwlyrhssr2r57zkxk6eugxwix4ze4qd.onion"

    /// A manager whose wallet failed to sync, on `node` with Tor on or off.
    /// `events` gets each close, then the retry's restart of the wallet.
    private func failedManager(node: String, tor: Bool, events: EventLog) async -> WalletManager {
        let info = wallet(.viewOnly)
        let (manager, spy) = await managerRunning(info, keys: .viewKeys(walletId: info.id, pin: pin))
        spy.log = events.add
        manager.closeOnionCircuits = { onion, _ in events.add("close \(onion)"); return [] }
        UserDefaults.standard.set(node, forKey: "selectedNodeURL")
        UserDefaults.standard.set(tor, forKey: "torEnabled")
        manager.syncState = .error("Connection timed out. Try again or switch nodes.")
        return manager
    }

    func testRetryOnAnOnionNodeClosesItsCircuitsBeforeTheRestart() async {
        let events = EventLog()
        let manager = await failedManager(node: "http://\(usOnion.uppercased()):18089", tor: true, events: events)
        await manager.refresh()
        // The kit restarts a failed wallet at its refresh.
        XCTAssertEqual(events.items, ["close \(usOnion)", "startSync", "refresh"])
    }

    func testRetryKeepsTheCircuitsOfAClearnetNodeAndWithTorOff() async {
        for (node, tor) in [("https://node.monero.one:443", true), ("http://\(usOnion):18089", false)] {
            let events = EventLog()
            let manager = await failedManager(node: node, tor: tor, events: events)
            await manager.refresh()
            XCTAssertEqual(events.items, ["startSync", "refresh"], "\(node), Tor \(tor)")
        }
    }

    func testARefreshWithoutAnErrorClosesNoCircuit() async {
        let events = EventLog()
        let manager = await failedManager(node: "http://\(usOnion):18089", tor: true, events: events)
        manager.syncState = .synced
        await manager.refresh()
        XCTAssertEqual(events.items, ["startSync", "refresh"])
    }

    /// Tor's joined circuits to the onion, as the retries see and close them.
    @MainActor private final class OnionCircuits {
        var joined: [String] = []
        private(set) var closed: [String] = []
        private(set) var asked: [Set<String>?] = []

        func close(_ onion: String, only: Set<String>?) -> [String]? {
            asked.append(only)
            let seen = joined
            let gone = seen.filter { only?.contains($0) ?? true }
            closed += gone
            joined.removeAll { gone.contains($0) }
            return seen
        }
    }

    private func onionRetries(_ circuits: OnionCircuits) async -> WalletManager {
        let manager = await failedManager(node: "http://\(usOnion):18089", tor: true, events: EventLog())
        manager.closeOnionCircuits = { circuits.close($0, only: $1) }
        return manager
    }

    func testTheFirstRetryClosesAllTheJoinedCircuits() async {
        let circuits = OnionCircuits()
        let manager = await onionRetries(circuits)
        circuits.joined = ["9", "12"]
        await manager.refresh()
        XCTAssertEqual(circuits.asked, [nil])
        XCTAssertEqual(circuits.closed, ["9", "12"])
    }

    func testALaterRetryKeepsACircuitThatJoinedSinceThePreviousRetry() async {
        let circuits = OnionCircuits()
        let manager = await onionRetries(circuits)
        circuits.joined = ["9"]
        await manager.refresh()
        // FX1: a slow new rendezvous joins just before the next try times out.
        circuits.joined = ["25"]
        await manager.refresh()
        XCTAssertEqual(circuits.asked, [nil, ["9"]])
        XCTAssertEqual(circuits.closed, ["9"], "Circuit 25 had one try only")
        XCTAssertEqual(circuits.joined, ["25"])
    }

    func testALaterRetryClosesACircuitSeenAtThePreviousRetry() async {
        let circuits = OnionCircuits()
        let manager = await onionRetries(circuits)
        await manager.refresh()
        circuits.joined = ["25"]
        await manager.refresh()
        circuits.joined = ["25", "31"]
        await manager.refresh()
        XCTAssertEqual(circuits.asked, [nil, [], ["25"]])
        XCTAssertEqual(circuits.closed, ["25"], "25 failed two tries; 31 joined since the previous retry")
        XCTAssertEqual(circuits.joined, ["31"])
    }

    func testASuccessEndsTheRowOfRetries() async {
        let circuits = OnionCircuits()
        let manager = await onionRetries(circuits)
        manager.walletHeight = 3_500_000
        circuits.joined = ["9"]
        await manager.refresh()
        circuits.joined = ["25"]

        // Synced.
        manager.syncState = .synced
        manager.syncState = .error("Connection timed out. Try again or switch nodes.")
        await manager.refresh()
        XCTAssertEqual(circuits.asked.last, .some(nil), "After Synced the next retry is a first retry")
        XCTAssertEqual(circuits.closed, ["9", "25"])

        // The wallet height moves while the node answers. The height that a
        // restarted wallet loads from its cache is no move.
        circuits.joined = ["40"]
        await manager.refresh()
        XCTAssertEqual(circuits.asked.last, .some(["25"]))
        manager.walletHeight = 0
        manager.walletHeight = 3_500_000
        await manager.refresh()
        XCTAssertEqual(circuits.asked.last, .some(["40"]), "Still in a row")
        circuits.joined = ["41"]
        manager.daemonHeight = 3_500_100
        manager.walletHeight = 3_500_001
        await manager.refresh()
        XCTAssertEqual(circuits.asked.last, .some(nil), "After the height moved the next retry is a first retry")
        XCTAssertEqual(circuits.closed, ["9", "25", "40", "41"])
    }

    func testOnionHostNeedsTorAndAnOnionNode() {
        XCTAssertEqual(WalletManager.builtInTorOnionHost(nodeURL: "http://user:pass@\(usOnion):18089", torEnabled: true), usOnion)
        XCTAssertNil(WalletManager.builtInTorOnionHost(nodeURL: "http://\(usOnion):18089", torEnabled: false))
        XCTAssertNil(WalletManager.builtInTorOnionHost(nodeURL: "https://node.monero.one:443", torEnabled: true))
        XCTAssertNil(WalletManager.builtInTorOnionHost(nodeURL: "https://onion.example.com:443", torEnabled: true))
        XCTAssertNil(WalletManager.builtInTorOnionHost(nodeURL: nil, torEnabled: true))
    }
}

// MARK: - Reset Sync Data for view-only and Trezor wallets

/// Reset Sync Data failed with "No wallet to reset" for view-only and Trezor
/// wallets: it read the seed, and they keep none. Now they open again from
/// their view keys at their own restore height, after their cache is gone.
/// No wallet2 runs, and the node is a closed local port.
@MainActor
final class KeyOnlyResetSyncTests: XCTestCase {

    private let pin = "123456"
    private let trezor = WalletSource.hardware(.trezor(TrezorBinding(model: "Safe 7", deviceId: "T1")))
    private var savedSettings: SavedNodeSettings!
    private var madeDirs: [URL] = []

    override func setUp() async throws {
        savedSettings = SavedNodeSettings()
        ["selectedNodeURL", "customNodes", "isTestnet"].forEach { UserDefaults.standard.removeObject(forKey: $0) }
    }

    override func tearDown() async throws {
        madeDirs.forEach { try? FileManager.default.removeItem(at: $0) }
        savedSettings.restore()
    }

    /// A cache dir with a wallet file in it, where MoneroKit keeps one.
    private func makeCache(_ id: String) throws -> URL {
        let appSupport = try XCTUnwrap(FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first)
        let dir = appSupport.appendingPathComponent("MoneroKit").appendingPathComponent(id)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("cache".utf8).write(to: dir.appendingPathComponent(id))
        madeDirs.append(dir)
        return dir
    }

    private func keyOnlyWallet(_ source: WalletSource, deviceWalletId: String? = nil) -> WalletInfo {
        WalletInfo(id: UUID(), name: "Key only", source: source, createdAt: Date(), restoreHeight: 3_412_345,
                   syncResetCount: 0, userCreatedSubaddressIndices: [], cachedPrimaryAddress: "44AFFq5k",
                   cachedBalance: nil, derivedWalletId: "reset-test-view-\(UUID().uuidString)",
                   deviceWalletId: deviceWalletId)
    }

    /// A manager with `info` open and its PIN in memory, as after unlock.
    private func managerRunning(_ info: WalletInfo) async -> (WalletManager, SpyWallet) {
        UserDefaults.standard.set("http://localhost:1", forKey: "selectedNodeURL")
        let manager = WalletManager()
        manager.activeWallet = info
        manager.isUnlocked = true
        manager.setCurrentPinForTesting(pin)
        let first = SpyWallet()
        manager.openRestartedWalletForTesting = { _ in first }
        XCTAssertTrue(manager.restartActiveWallet(with: .viewKeys(walletId: info.id, pin: pin)))
        await manager.restartTask?.value
        XCTAssertTrue(manager.moneroWallet === first)
        return (manager, first)
    }

    private func assertResetRescans(_ info: WalletInfo, caches: [URL], file: StaticString = #filePath, line: UInt = #line) async throws {
        let (manager, old) = await managerRunning(info)
        manager.balance = 5
        manager.unlockedBalance = 5
        let events = EventLog()
        let stop = Gate()
        old.stopGate = stop
        old.log = events.add
        var openedWith: WalletManager.RestartKeys?
        let reopened = SpyWallet()
        manager.openRestartedWalletForTesting = { keys in
            openedWith = keys
            events.add(caches.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) } ? "open, cache gone" : "open, cache left")
            return reopened
        }
        manager.resetSyncData()

        XCTAssertEqual(manager.syncState, .connecting, file: file, line: line)
        XCTAssertEqual(manager.balance, 0, file: file, line: line)
        XCTAssertEqual(manager.unlockedBalance, 0, file: file, line: line)
        await Task.yield()
        for cache in caches {
            XCTAssertTrue(FileManager.default.fileExists(atPath: cache.path), "The cache stays while the old wallet runs", file: file, line: line)
        }
        stop.open()
        await manager.restartTask?.value

        XCTAssertEqual(events.items, ["stop", "stopped", "open, cache gone"], file: file, line: line)
        XCTAssertEqual(openedWith, .viewKeys(walletId: info.id, pin: pin), "Opens from the view keys, never a seed", file: file, line: line)
        XCTAssertTrue(manager.moneroWallet === reopened, file: file, line: line)
        let after = try XCTUnwrap(manager.activeWallet, file: file, line: line)
        XCTAssertEqual(after.restoreHeight, info.restoreHeight, "Scans from its own restore height", file: file, line: line)
        XCTAssertEqual(after.derivedWalletId, info.derivedWalletId, "Same cache id: it comes from the keys", file: file, line: line)
        XCTAssertEqual(after.syncResetCount, info.syncResetCount, file: file, line: line)
        XCTAssertEqual(after.source, info.source, file: file, line: line)
    }

    func testViewOnlyResetRescansFromItsViewKeys() async throws {
        let info = keyOnlyWallet(.viewOnly)
        let cache = try makeCache(try XCTUnwrap(info.derivedWalletId))

        try await assertResetRescans(info, caches: [cache])
    }

    /// The Trezor session cache goes too, so the next session scans again.
    func testTrezorResetRescansWithoutTheDevice() async throws {
        let info = keyOnlyWallet(trezor, deviceWalletId: "reset-test-full-\(UUID().uuidString)")
        let viewCache = try makeCache(try XCTUnwrap(info.derivedWalletId))
        let fullCache = try makeCache(try XCTUnwrap(info.deviceWalletId))

        try await assertResetRescans(info, caches: [viewCache, fullCache])
    }

    func testResetWithoutThePinChangesNothing() async throws {
        let info = keyOnlyWallet(.viewOnly)
        let cache = try makeCache(try XCTUnwrap(info.derivedWalletId))
        let (manager, old) = await managerRunning(info)
        manager.setCurrentPinForTesting(nil)
        manager.balance = 5

        manager.resetSyncData()
        await manager.restartTask?.value

        XCTAssertEqual(manager.syncState, .error(String(localized: "No wallet to reset")))
        XCTAssertTrue(manager.moneroWallet === old)
        XCTAssertEqual(manager.balance, 5)
        XCTAssertTrue(FileManager.default.fileExists(atPath: cache.path))
    }
}

// MARK: - Reset Sync Data of a seed wallet during a switch or a lock

/// Reset Sync Data of a seed wallet opens the wallet again in its own task.
/// A wallet switch or a lock that comes in during that open holds: the wallet
/// that opened stops and never shows under the next wallet or behind the
/// lock. The wallets keep their seeds in the Keychain under the test PIN. No
/// wallet2 runs.
@MainActor
final class SeedResetSyncTests: XCTestCase {

    private let pin = "123456"
    private let activeIdKey = "one.monero.walletStore.activeWalletId"
    private let keychain = KeychainStorage()
    private var savedSettings: SavedNodeSettings!
    private var savedActiveId: String?
    private var keychainWalletIds: [UUID] = []

    override func setUp() async throws {
        savedSettings = SavedNodeSettings()
        savedActiveId = UserDefaults.standard.string(forKey: activeIdKey)
        ["selectedNodeURL", "customNodes", "isTestnet"].forEach { UserDefaults.standard.removeObject(forKey: $0) }
        UserDefaults.standard.set("http://localhost:1", forKey: "selectedNodeURL")
    }

    override func tearDown() async throws {
        for id in keychainWalletIds {
            keychain.deleteSeed(walletId: id)
        }
        UserDefaults.standard.set(savedActiveId, forKey: activeIdKey)
        savedSettings.restore()
    }

    /// A seed wallet whose seed is in the Keychain under the test PIN.
    private func seedWallet(_ name: String) throws -> WalletInfo {
        let info = WalletInfo(id: UUID(), name: name, source: .seed(.polyseed), createdAt: Date(), restoreHeight: 3_412_345,
                              syncResetCount: 0, userCreatedSubaddressIndices: [], cachedPrimaryAddress: nil, cachedBalance: nil)
        keychainWalletIds.append(info.id)
        try keychain.saveSeed("\(name) seed words", pin: pin, walletId: info.id)
        return info
    }

    /// Lets the main queue run what it holds, as `receive(on:)` sends there.
    private func mainQueueDrained() async {
        await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }
    }

    /// Waits until `done` holds, 2 s at most.
    private func waitUntil(_ done: @MainActor () -> Bool) async throws {
        for _ in 0..<200 where !done() {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        await mainQueueDrained()
    }

    /// A manager that the PIN unlocked on seed wallet A (wallet `running` is
    /// open), with a second seed wallet B in the list.
    private func managerUnlockedOnA(_ running: SpyWallet) async throws -> (WalletManager, WalletInfo, WalletInfo) {
        let a = try seedWallet("A")
        let b = try seedWallet("B")
        let manager = WalletManager()
        manager.wallets = [a, b]
        manager.activeWallet = a
        manager.openWalletForTesting = { _ in running }
        try await manager.unlock(pin: pin)
        XCTAssertTrue(manager.moneroWallet === running)
        return (manager, a, b)
    }

    /// The reset with no switch and no lock: the wallet that opened shows.
    func testAResetBindsTheWalletItOpened() async throws {
        let running = SpyWallet()
        running.mainAddress = "address-of-A"
        let (manager, a, _) = try await managerUnlockedOnA(running)
        let reset = SpyWallet()
        reset.mainAddress = "address-of-A"
        var openedFor: UUID?
        manager.openWalletForTesting = { id in
            openedFor = id
            return reset
        }

        manager.resetSyncData()
        try await waitUntil { manager.moneroWallet != nil }

        XCTAssertEqual(openedFor, a.id)
        XCTAssertTrue(manager.moneroWallet === reset)
        XCTAssertEqual(manager.activeWallet?.id, a.id)
        XCTAssertEqual(manager.activeWallet?.syncResetCount, 1)
        XCTAssertEqual(manager.primaryAddress, "address-of-A")
    }

    /// A switch to wallet B lands while the reset of wallet A opens A again.
    /// A's wallet stops. Receive never shows A's address under B's name, and
    /// B's own open shows B.
    func testASwitchDuringAResetOpenNeverShowsTheResetWalletUnderTheNextWallet() async throws {
        let (manager, a, b) = try await managerUnlockedOnA(SpyWallet())
        let events = EventLog()
        let opening = Gate()
        let openEnds = Gate()
        let reset = SpyWallet()
        reset.mainAddress = "address-of-A"
        reset.address = "address-of-A"
        reset.balance = 9
        reset.log = { events.add("reset \($0)") }
        let next = SpyWallet()
        next.mainAddress = "address-of-B"
        manager.openWalletForTesting = { id in
            guard id == a.id else {
                events.add("open B")
                return next
            }
            events.add("open A")
            opening.open()
            await openEnds.wait()
            return reset
        }

        manager.resetSyncData()
        await opening.wait()
        XCTAssertNotNil(manager.prepareSwitchToWallet(id: b.id))
        openEnds.open()
        try await waitUntil { events.items.contains("reset stopped") || manager.moneroWallet != nil }

        XCTAssertNil(manager.moneroWallet, "A's wallet never binds under B")
        XCTAssertEqual(events.items, ["open A", "reset stop", "reset stopped"], "A's wallet stops")
        XCTAssertEqual(manager.activeWallet?.id, b.id)
        XCTAssertNotEqual(manager.primaryAddress, "address-of-A", "Receive never shows A's address under B")
        XCTAssertNotEqual(manager.address, "address-of-A")
        XCTAssertEqual(manager.balance, 0, "B never shows A's balance")
        XCTAssertEqual(manager.wallets.first { $0.id == b.id }?.restoreHeight, b.restoreHeight)

        try await manager.completeSwitchToWallet(target: b)
        await mainQueueDrained()

        XCTAssertEqual(events.items, ["open A", "reset stop", "reset stopped", "open B"])
        XCTAssertTrue(manager.moneroWallet === next, "The switch opens B")
        XCTAssertEqual(manager.primaryAddress, "address-of-B")
    }

    /// The app locks while the reset opens the wallet again. The wallet stops
    /// and the app stays locked. The next unlock waits for that stop and
    /// opens the wallet once.
    func testALockDuringAResetOpenStopsTheWalletThatOpened() async throws {
        let (manager, a, _) = try await managerUnlockedOnA(SpyWallet())
        let events = EventLog()
        let opening = Gate()
        let openEnds = Gate()
        let stopEnds = Gate()
        let reset = SpyWallet()
        reset.mainAddress = "address-of-A"
        reset.stopGate = stopEnds
        reset.log = { events.add("reset \($0)") }
        let second = SpyWallet()
        second.mainAddress = "address-of-A"
        manager.openWalletForTesting = { id in
            XCTAssertEqual(id, a.id)
            events.add("open")
            guard events.items.filter({ $0 == "open" }).count == 1 else { return second }
            opening.open()
            await openEnds.wait()
            return reset
        }

        manager.resetSyncData()
        await opening.wait()
        manager.lock()
        openEnds.open()
        try await waitUntil { events.items.contains("reset stop") || manager.moneroWallet != nil }

        XCTAssertNil(manager.moneroWallet, "The wallet that opened does not run behind the lock")
        XCTAssertFalse(manager.isUnlocked)
        XCTAssertEqual(manager.primaryAddress, "")

        // The PIN comes in while that wallet still stops.
        let unlocking = Task { try await manager.unlock(pin: self.pin) }
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(events.items, ["open", "reset stop"], "The unlock waits while the reset wallet stops")
        stopEnds.open()
        try await unlocking.value

        XCTAssertEqual(events.items, ["open", "reset stop", "reset stopped", "open"])
        XCTAssertTrue(manager.isUnlocked)
        XCTAssertTrue(manager.moneroWallet === second, "The unlock opens the wallet once")
        XCTAssertEqual(manager.activeWallet?.syncResetCount, 1, "The reset holds: the next open scans again")
        XCTAssertEqual(manager.primaryAddress, "address-of-A")
    }

    /// R-IE4: the app locks while the address check of a phrase has the
    /// wallet stopped. The stop blanked the shown address and balance. The
    /// lock keeps the wallet's stored address and balance: the Needs Restore
    /// match and the view-only duplicate check read them.
    func testALockDuringTheAddressCheckKeepsTheStoredAddress() async throws {
        var a = try seedWallet("A")
        a.cachedPrimaryAddress = "address-of-A"
        a.cachedBalance = 5
        let running = SpyWallet()
        running.mainAddress = "address-of-A"
        let manager = WalletManager()
        manager.wallets = [a]
        manager.activeWallet = a
        manager.openWalletForTesting = { _ in running }
        try await manager.unlock(pin: pin)
        XCTAssertTrue(manager.moneroWallet === running)

        // The address check stops the wallet, then the app locks.
        await manager.suspendActiveWalletForPairing()
        XCTAssertEqual(manager.primaryAddress, "")
        manager.lock()

        let stored = try XCTUnwrap(manager.wallets.first { $0.id == a.id })
        XCTAssertEqual(stored.cachedPrimaryAddress, "address-of-A")
        XCTAssertEqual(stored.cachedBalance, 5)
        XCTAssertEqual(manager.activeWallet?.cachedPrimaryAddress, "address-of-A")
    }

    /// R-IE4 for a switch: the user switches to wallet B while the address
    /// check of a phrase has wallet A stopped. The stop blanked the shown
    /// address and balance. A's stored address and balance stay.
    func testASwitchDuringTheAddressCheckKeepsTheStoredAddress() async throws {
        var a = try seedWallet("A")
        a.cachedPrimaryAddress = "address-of-A"
        a.cachedBalance = 5
        let b = try seedWallet("B")
        let runningA = SpyWallet()
        runningA.mainAddress = "address-of-A"
        let runningB = SpyWallet()
        runningB.mainAddress = "address-of-B"
        let manager = WalletManager()
        manager.wallets = [a, b]
        manager.activeWallet = a
        manager.openWalletForTesting = { id in id == b.id ? runningB : runningA }
        try await manager.unlock(pin: pin)
        XCTAssertTrue(manager.moneroWallet === runningA)

        // The address check stops the wallet, then the user switches to B.
        await manager.suspendActiveWalletForPairing()
        XCTAssertEqual(manager.primaryAddress, "")
        try await manager.switchToWallet(id: b.id)
        XCTAssertTrue(manager.moneroWallet === runningB)

        let stored = try XCTUnwrap(manager.wallets.first { $0.id == a.id })
        XCTAssertEqual(stored.cachedPrimaryAddress, "address-of-A")
        XCTAssertEqual(stored.cachedBalance, 5)
    }

    /// R-IF1: a payment-link check starts while the reset opens the wallet
    /// again. The suspend waits for that open and stops its wallet, so the
    /// reset's wallet never runs beside the envelope wallet (it would hold
    /// the kit slot, and the link check would stall).
    func testAPaymentLinkSuspendDuringAResetOpenStopsTheResetWallet() async throws {
        let (manager, _, _) = try await managerUnlockedOnA(SpyWallet())
        let events = EventLog()
        let opening = Gate()
        let openEnds = Gate()
        let reset = SpyWallet()
        reset.mainAddress = "address-of-A"
        reset.log = { events.add("reset \($0)") }
        manager.openWalletForTesting = { _ in
            events.add("open")
            opening.open()
            await openEnds.wait()
            return reset
        }

        manager.resetSyncData()
        await opening.wait()
        let suspending = Task { await manager.suspendActiveWalletForEnvelope() }
        // The suspend runs while the reset's open is still in flight.
        try await Task.sleep(nanoseconds: 200_000_000)
        openEnds.open()
        let suspended = await suspending.value
        try await waitUntil { manager.moneroWallet != nil || events.items.contains("reset stopped") }

        XCTAssertTrue(suspended)
        XCTAssertNil(manager.moneroWallet, "no wallet of the reset runs beside the envelope wallet")
        XCTAssertEqual(events.items, ["open", "reset stop", "reset stopped"])
    }
}

// MARK: - A Trezor session checks which wallet the device holds (IH1)

final class TrezorWalletMatchTests: XCTestCase {
    private let walletA = "4" + String(repeating: "A", count: 94)
    private let walletB = "4" + String(repeating: "B", count: 94)

    /// wallet2's text when the connected device does not hold the keys of
    /// the wallet file.
    private func mismatch(device: String, file: String) -> String {
        "Device wallet does not match wallet address. Device address: \(device), wallet address: \(file)"
    }

    func testTheDeviceMatchesOnlyOnTheSameAddress() {
        XCTAssertTrue(WalletManager.deviceMatchesWallet(deviceAddress: walletA, walletAddress: walletA))
        XCTAssertFalse(WalletManager.deviceMatchesWallet(deviceAddress: walletB, walletAddress: walletA))
        XCTAssertFalse(WalletManager.deviceMatchesWallet(deviceAddress: "", walletAddress: walletA))
        XCTAssertFalse(WalletManager.deviceMatchesWallet(deviceAddress: "", walletAddress: ""))
    }

    func testAMismatchFromAnotherDeviceSkipsTheHeal() {
        XCTAssertTrue(WalletManager.deviceHoldsOtherWallet(
            openError: mismatch(device: walletB, file: walletA), walletAddress: walletA))
    }

    /// The file on disk belongs to another wallet and this wallet's own
    /// Trezor is connected, so the file is made again.
    func testAMismatchFromThisWalletsDeviceStillHeals() {
        XCTAssertFalse(WalletManager.deviceHoldsOtherWallet(
            openError: mismatch(device: walletA, file: walletB), walletAddress: walletA))
    }

    func testAMismatchWithNoDeviceAddressSkipsTheHeal() {
        XCTAssertTrue(WalletManager.deviceHoldsOtherWallet(
            openError: "Device wallet does not match wallet address.", walletAddress: walletA))
    }

    func testOtherOpenErrorsStillHeal() {
        XCTAssertFalse(WalletManager.deviceHoldsOtherWallet(openError: "failed to get hashes", walletAddress: walletA))
        XCTAssertFalse(WalletManager.deviceHoldsOtherWallet(openError: "", walletAddress: walletA))
    }

    /// The real text of wallet2 0.18 (wallet2.cpp, load_keys_buf).
    func testTheOpenErrorNamesWhatTheDeviceHolds() {
        func real(device: String, file: String) -> String {
            "internal error: Device wallet does not match wallet address. If the device uses the passphrase feature, "
                + "please check whether the passphrase was entered correctly (it may have been misspelled - different "
                + "passphrases generate different wallets, passphrase is case-sensitive). "
                + "Device address: \(device), wallet address: \(file)"
        }
        XCTAssertEqual(WalletManager.deviceCheck(afterOpenError: real(device: walletB, file: walletA), walletAddress: walletA), .otherWallet)
        XCTAssertEqual(WalletManager.deviceCheck(afterOpenError: real(device: walletA, file: walletB), walletAddress: walletA), .otherFile)
        XCTAssertEqual(WalletManager.deviceCheck(afterOpenError: "Device wallet does not match wallet address.", walletAddress: walletA),
                       .otherWallet, "no device address in the text: never this wallet's")
        let other = "internal error: Could not connect to the device Trezor"
        XCTAssertEqual(WalletManager.deviceCheck(afterOpenError: other, walletAddress: walletA), .openFailed(error: other))
    }

    /// The heal deletes the wallet's FULL folder. After an open that failed
    /// at the device, a folder from before the session stays.
    func testNoHealAfterAnOpenThatFailedAtTheDevice() {
        typealias Manager = WalletManager
        for text in ["internal error: Could not connect to the device Trezor", "internal error: Could not initialize the device Trezor",
                     "internal error: Cannot get a device address", "internal error: Could not set device name Trezor"] {
            for reachedNode in [true, false] {
                XCTAssertFalse(Manager.healAllowed(after: .openFailed(error: text), sessionMadeFolder: false, reachedNode: reachedNode), text)
                XCTAssertTrue(Manager.healAllowed(after: .openFailed(error: text), sessionMadeFolder: true, reachedNode: reachedNode), "nothing to lose: \(text)")
            }
        }
        // The file opened with this wallet's Trezor, the node answered and
        // the sync failed: the case the heal is for.
        XCTAssertTrue(Manager.healAllowed(after: .matches, sessionMadeFolder: false, reachedNode: true))
        // The file itself did not open, so no wallet ever asked the node.
        for reachedNode in [true, false] {
            XCTAssertTrue(Manager.healAllowed(after: .openFailed(error: "invalid password"), sessionMadeFolder: false, reachedNode: reachedNode))
            XCTAssertTrue(Manager.healAllowed(after: .openFailed(error: "failed to get hashes"), sessionMadeFolder: false, reachedNode: reachedNode))
        }
    }

    /// The node never answered (no route while tor starts, a network that
    /// blocks Tor, a dead node): the sync failed, and that says nothing
    /// about the file. A FULL folder from before stays, with the tx keys of
    /// its past sends.
    func testNoHealWhenTheNodeNeverAnswered() {
        typealias Manager = WalletManager
        XCTAssertFalse(Manager.healAllowed(after: .matches, sessionMadeFolder: false, reachedNode: false))
        XCTAssertTrue(Manager.healAllowed(after: .matches, sessionMadeFolder: false, reachedNode: true))
        XCTAssertTrue(Manager.healAllowed(after: .matches, sessionMadeFolder: true, reachedNode: false), "A folder this session made holds nothing to lose")
    }
}

/// A Trezor session with a FULL wallet that no wallet2 and no device back.
/// The wallet entry keeps address A. The session must stop before it syncs,
/// signs or saves anything when the connected Trezor holds another wallet.
@MainActor
final class TrezorSessionWalletCheckTests: XCTestCase {

    private let pin = "123456"
    private let keychain = KeychainStorage()
    private let walletA = "4" + String(repeating: "A", count: 94)
    private let walletB = "4" + String(repeating: "B", count: 94)
    private let otherWalletText = String(localized: "This Trezor holds a different wallet.")
    private var savedSettings: SavedNodeSettings!
    private var info: WalletInfo!
    private var states: [WalletManager.HardwareSessionState] = []
    private var watch: AnyCancellable?

    override func setUp() async throws {
        savedSettings = SavedNodeSettings()
        ["selectedNodeURL", "customNodes", "isTestnet"].forEach { UserDefaults.standard.removeObject(forKey: $0) }
        UserDefaults.standard.set("http://localhost:1", forKey: "selectedNodeURL")
        info = WalletInfo(id: UUID(), name: "Trezor", source: .hardware(.trezor(TrezorBinding(model: "Safe 7", deviceId: "T1"))),
                          createdAt: Date(), restoreHeight: 3_412_345, syncResetCount: 0, userCreatedSubaddressIndices: [],
                          cachedPrimaryAddress: walletA, cachedBalance: nil,
                          derivedWalletId: "ih1-test-view-\(UUID().uuidString)", deviceWalletId: "ih1-test-full-\(UUID().uuidString)")
        try keychain.saveViewOnly(address: walletA, viewKey: "view key", pin: pin, walletId: info.id)
        states = []
    }

    override func tearDown() async throws {
        watch = nil
        keychain.deleteViewOnly(walletId: info.id)
        try? FileManager.default.removeItem(at: fullFolder)
        snapshotFiles.forEach { try? FileManager.default.removeItem(at: $0) }
        savedSettings.restore()
    }

    private var appSupport: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    }

    /// Where MoneroKit keeps the FULL wallet of this entry.
    private var fullFolder: URL {
        appSupport.appendingPathComponent("MoneroKit").appendingPathComponent(info.deviceWalletId ?? "none")
    }

    private var snapshotFiles: [URL] {
        ["HardwareTxSnapshots", "HardwareBalanceSnapshots"].map {
            appSupport.appendingPathComponent("MoneroOne").appendingPathComponent($0).appendingPathComponent("\(info.id.uuidString).json")
        }
    }

    /// The FULL folder with a wallet file in it, as wallet2 makes it.
    private func makeFullFolder() throws {
        try FileManager.default.createDirectory(at: fullFolder, withIntermediateDirectories: true)
        try Data("cache".utf8).write(to: fullFolder.appendingPathComponent("wallet"))
    }

    private var fullFolderExists: Bool {
        FileManager.default.fileExists(atPath: fullFolder.appendingPathComponent("wallet").path)
    }

    private func mismatch(device: String, file: String) -> String {
        "internal error: Device wallet does not match wallet address. Device address: \(device), wallet address: \(file)"
    }

    /// An unlocked manager with the Trezor entry open as a view wallet.
    /// `viewAgain` is the view wallet that opens when the session ends.
    private func managerRunning() async -> (manager: WalletManager, viewAgain: SpyWallet) {
        let manager = WalletManager()
        manager.wallets = [info]
        manager.activeWallet = info
        manager.isUnlocked = true
        manager.setCurrentPinForTesting(pin)
        let view = SpyWallet()
        manager.openRestartedWalletForTesting = { _ in view }
        XCTAssertTrue(manager.restartActiveWallet(with: .viewKeys(walletId: info.id, pin: pin)))
        await manager.restartTask?.value
        XCTAssertTrue(manager.moneroWallet === view)
        let viewAgain = SpyWallet()
        manager.openWalletForTesting = { _ in viewAgain }
        watch = manager.$hardwareSessionState.sink { [weak self] in self?.states.append($0) }
        return (manager, viewAgain)
    }

    /// A FULL wallet that logs its steps. A session that reaches the sync
    /// is cancelled there, so a test ends at once and does not wait for a
    /// sync that never comes.
    private func fullWallet(_ manager: WalletManager, events: EventLog, opened: String = "", openError: String = "") -> SpyWallet {
        let wallet = SpyWallet()
        wallet.openedAddress = opened
        wallet.openError = openError
        wallet.log = { [weak manager] step in
            events.add(step)
            if step == "startSync" { manager?.cancelHardwareSession() }
        }
        return wallet
    }

    private func assertNothingWasSyncedSignedOrSaved(_ events: EventLog, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertFalse(events.items.contains("startSync"), "the FULL wallet never syncs", file: file, line: line)
        XCTAssertTrue(events.items.contains("stopped"), "the FULL wallet stops", file: file, line: line)
        for state in states {
            switch state {
            case .syncingFull, .syncingKeyImages, .signing, .broadcasting, .complete:
                XCTFail("the session went on to \(state)", file: file, line: line)
            default:
                break
            }
        }
        for snapshot in snapshotFiles {
            XCTAssertFalse(FileManager.default.fileExists(atPath: snapshot.path), "no snapshot under this wallet: \(snapshot.lastPathComponent)", file: file, line: line)
        }
    }

    /// The first session of the wallet: wallet2 makes the FULL wallet from
    /// the Trezor that is connected, and that Trezor holds wallet B.
    func testAnotherTrezorOnTheFirstSessionSavesNothing() async throws {
        let (manager, viewAgain) = await managerRunning()
        let events = EventLog()
        var opens = 0
        manager.openFullWalletForTesting = { [self] id in
            XCTAssertEqual(id, info.deviceWalletId)
            opens += 1
            try makeFullFolder()
            return fullWallet(manager, events: events, opened: walletB)
        }

        await manager.runHardwareSyncSession()

        XCTAssertEqual(manager.hardwareSessionState, .failed(message: otherWalletText))
        XCTAssertEqual(manager.lastHardwareSessionOutcome, .failed(message: otherWalletText, mayHaveSent: false))
        XCTAssertEqual(opens, 1, "no second try with the same Trezor")
        assertNothingWasSyncedSignedOrSaved(events)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fullFolder.path), "the folder this session made holds wallet B: it goes")
        XCTAssertTrue(manager.moneroWallet === viewAgain, "the view wallet of this entry runs again")
    }

    /// A send with the other Trezor: nothing is built or signed.
    func testAnotherTrezorSendsNothing() async throws {
        let (manager, _) = await managerRunning()
        let events = EventLog()
        manager.openFullWalletForTesting = { [self] _ in
            try makeFullFolder()
            return fullWallet(manager, events: events, opened: walletB)
        }

        let txId = await manager.runHardwareSendSession(to: walletB, amount: 1, memo: nil)

        XCTAssertNil(txId)
        XCTAssertEqual(manager.hardwareSessionState, .failed(message: otherWalletText))
        XCTAssertEqual(manager.lastHardwareSessionOutcome, .failed(message: otherWalletText, mayHaveSent: false))
        XCTAssertFalse(manager.hardwareSendInFlight)
        assertNothingWasSyncedSignedOrSaved(events)
    }

    /// The wallet has a FULL file from its own Trezor. wallet2 refuses the
    /// file for the other Trezor, and can still list the file's address.
    /// The file and the tx keys in it stay: no heal.
    func testAnotherTrezorKeepsTheFullFileFromBefore() async throws {
        try makeFullFolder()
        let (manager, viewAgain) = await managerRunning()
        let events = EventLog()
        var opens = 0
        manager.openFullWalletForTesting = { [self] _ in
            opens += 1
            return fullWallet(manager, events: events, opened: walletA, openError: mismatch(device: walletB, file: walletA))
        }

        await manager.runHardwareSyncSession()

        XCTAssertEqual(manager.hardwareSessionState, .failed(message: otherWalletText))
        XCTAssertEqual(opens, 1, "the file is not made again from the other Trezor")
        assertNothingWasSyncedSignedOrSaved(events)
        XCTAssertTrue(fullFolderExists, "this wallet's FULL file stays")
        XCTAssertTrue(manager.moneroWallet === viewAgain)
    }

    /// The FULL file opens cleanly, to wallet B (a session of an older build
    /// made it with the other Trezor, and that Trezor is connected again).
    /// The session did not make the folder, so it does not delete it.
    func testAFullFileOfAnotherWalletIsNotUsed() async throws {
        try makeFullFolder()
        let (manager, _) = await managerRunning()
        let events = EventLog()
        manager.openFullWalletForTesting = { [self] _ in fullWallet(manager, events: events, opened: walletB) }

        await manager.runHardwareSyncSession()

        XCTAssertEqual(manager.hardwareSessionState, .failed(message: otherWalletText))
        assertNothingWasSyncedSignedOrSaved(events)
        XCTAssertTrue(fullFolderExists)
    }

    /// The same file with this wallet's own Trezor: wallet2 says the device
    /// holds A and the file holds B. The file is made again from the Trezor.
    func testThisWalletsTrezorMakesAnotherWalletsFileAgain() async throws {
        try makeFullFolder()
        let (manager, viewAgain) = await managerRunning()
        let events = EventLog()
        var opens = 0
        manager.openFullWalletForTesting = { [self] _ in
            opens += 1
            if opens == 1 {
                return fullWallet(manager, events: events, opened: walletB, openError: mismatch(device: walletA, file: walletB))
            }
            events.add(fullFolderExists ? "open, old file left" : "open, old file gone")
            return fullWallet(manager, events: events, opened: walletA)
        }

        await manager.runHardwareSyncSession()

        XCTAssertEqual(events.items, ["stop", "stopped", "open, old file gone", "startSync", "stop", "stopped"])
        XCTAssertEqual(manager.hardwareSessionState, .idle, "the test cancelled the session at the sync")
        XCTAssertTrue(manager.moneroWallet === viewAgain)
    }

    /// R-IF2: the file is still another wallet's after the one heal. The
    /// session fails with wallet2's mismatch text, which ends with two full
    /// addresses. The screen and the diagnostic log get the text without
    /// them: the log export says it never holds a wallet address.
    func testAMismatchAfterTheHealKeepsTheAddressesOutOfTheLog() async throws {
        try makeFullFolder()
        let (manager, _) = await managerRunning()
        DiagnosticLog.shared.clear()
        let events = EventLog()
        var opens = 0
        manager.openFullWalletForTesting = { [self] _ in
            opens += 1
            return fullWallet(manager, events: events, opened: walletB, openError: mismatch(device: walletA, file: walletB))
        }

        await manager.runHardwareSyncSession()

        XCTAssertEqual(opens, 2, "one heal, then the session fails")
        guard case .failed(let message, _) = manager.lastHardwareSessionOutcome else {
            return XCTFail("the session fails, got \(String(describing: manager.lastHardwareSessionOutcome))")
        }
        XCTAssertTrue(message.contains("does not match wallet address"), message)
        let log = DiagnosticLog.shared.export()
        XCTAssertTrue(log.contains("Trezor session failed"))
        for address in [walletA, walletB] {
            XCTAssertFalse(message.contains(address), message)
            XCTAssertFalse(log.contains(address), "no full address in the diagnostic log")
        }
    }

    /// The control: this wallet's Trezor goes on to the sync.
    func testThisWalletsTrezorGoesOnToTheSync() async throws {
        try makeFullFolder()
        let (manager, _) = await managerRunning()
        let events = EventLog()
        manager.openFullWalletForTesting = { [self] _ in fullWallet(manager, events: events, opened: walletA) }

        await manager.runHardwareSyncSession()

        XCTAssertEqual(events.items, ["startSync", "stop", "stopped"])
        XCTAssertTrue(fullFolderExists)
    }

    /// An open that threw leaves no wallet and no address. The session does
    /// not wait for an address that never comes.
    func testAnOpenThatThrewDoesNotWaitForAnAddress() async throws {
        let (manager, _) = await managerRunning()
        let events = EventLog()
        manager.openFullWalletForTesting = { [self] _ in
            let wallet = fullWallet(manager, events: events)
            wallet.syncState = .error("Wallet failed to start")
            return wallet
        }

        await manager.runHardwareSyncSession()

        XCTAssertEqual(events.items, ["startSync", "stop", "stopped"], "the session goes on as before the address check")
    }

    private var syncTimedOutText: String {
        String(localized: "Device wallet sync failed: \(String(localized: "Timed out waiting for device wallet to sync."))")
    }

    /// A FULL wallet of this wallet's Trezor that syncs until the wait runs
    /// out (the test's short timeout). It does not cancel the session.
    private func slowFullWallet(events: EventLog, daemonHeight: UInt64, walletHeight: UInt64, nodeAnswered: Bool) -> SpyWallet {
        let wallet = SpyWallet()
        wallet.openedAddress = walletA
        wallet.daemonHeight = daemonHeight
        wallet.walletHeight = walletHeight
        wallet.answered = nodeAnswered
        wallet.log = { events.add($0) }
        return wallet
    }

    /// R-IC8: a FULL folder from before fills the daemon height from the
    /// heights its last session stored. The node never answers this session,
    /// and the wait runs out. The folder and the tx keys in it stay.
    func testAStoredDaemonHeightIsNotAnAnswerFromTheNode() async throws {
        try makeFullFolder()
        let (manager, viewAgain) = await managerRunning()
        manager.fullSyncTimeoutForTesting = 1
        let events = EventLog()
        var opens = 0
        manager.openFullWalletForTesting = { [self] _ in
            opens += 1
            return slowFullWallet(events: events, daemonHeight: 3_669_455, walletHeight: 3_646_773, nodeAnswered: false)
        }

        await manager.runHardwareSyncSession()

        XCTAssertEqual(opens, 1, "no heal: the node never answered in this session")
        XCTAssertTrue(fullFolderExists, "the FULL file and the tx keys in it stay")
        XCTAssertEqual(manager.lastHardwareSessionOutcome, .failed(message: syncTimedOutText, mayHaveSent: false))
        XCTAssertTrue(manager.moneroWallet === viewAgain)
    }

    /// The control: the node answered in this session, and the scan stalled.
    /// The heal makes the FULL file again, once.
    func testAStallAfterTheNodeAnsweredStillHeals() async throws {
        try makeFullFolder()
        let (manager, _) = await managerRunning()
        manager.fullSyncTimeoutForTesting = 1
        let events = EventLog()
        var opens = 0
        manager.openFullWalletForTesting = { [self] _ in
            opens += 1
            if opens == 2 { events.add(fullFolderExists ? "open, old file left" : "open, old file gone") }
            return slowFullWallet(events: events, daemonHeight: 3_669_455, walletHeight: 3_646_773, nodeAnswered: true)
        }

        await manager.runHardwareSyncSession()

        XCTAssertEqual(opens, 2)
        XCTAssertTrue(events.items.contains("open, old file gone"))
        XCTAssertEqual(manager.lastHardwareSessionOutcome, .failed(message: syncTimedOutText, mayHaveSent: false))
    }

    /// R-IE6: a long scan runs out of time while its height still rises.
    /// The heal would delete the FULL file (and the tx keys in it) and scan
    /// again from the restore height, so a long scan could never end. The
    /// file stays with its progress, and the next session goes on from it.
    func testASlowScanThatRunsOutOfTimeKeepsTheFullFile() async throws {
        try makeFullFolder()
        let (manager, viewAgain) = await managerRunning()
        manager.fullSyncTimeoutForTesting = 2
        let events = EventLog()
        var opens = 0
        manager.openFullWalletForTesting = { [self] _ in
            opens += 1
            let wallet = slowFullWallet(events: events, daemonHeight: 3_669_455, walletHeight: 3_400_000, nodeAnswered: true)
            wallet.syncState = .syncing(progress: 0.1, remaining: 269_455)
            // The scan moves while the session waits.
            wallet.log = { [weak wallet] step in
                events.add(step)
                guard step == "startSync" else { return }
                Task { @MainActor in
                    for _ in 0..<3 {
                        try? await Task.sleep(nanoseconds: 400_000_000)
                        wallet?.walletHeight += 2_000
                    }
                }
            }
            return wallet
        }

        await manager.runHardwareSyncSession()

        XCTAssertEqual(opens, 1, "no heal: the scan moved until the time ran out")
        XCTAssertTrue(fullFolderExists, "the FULL file keeps its progress and the tx keys")
        XCTAssertEqual(manager.lastHardwareSessionOutcome, .failed(message: syncTimedOutText, mayHaveSent: false))
        XCTAssertTrue(manager.moneroWallet === viewAgain)
    }

    /// Cancel closes the sheet while the session still winds down. The user
    /// then switches to another wallet. The end of the session opens no view
    /// wallet of the Trezor under that wallet (IK8-T).
    func testASwitchAfterCancelKeepsTheTrezorWalletOffTheNextWallet() async throws {
        let activeIdKey = "one.monero.walletStore.activeWalletId"
        let savedActiveId = UserDefaults.standard.string(forKey: activeIdKey)
        let other = WalletInfo(id: UUID(), name: "Other", source: .seed(.polyseed), createdAt: Date(), restoreHeight: 0, syncResetCount: 0,
                               userCreatedSubaddressIndices: [], cachedPrimaryAddress: nil, cachedBalance: nil)
        try keychain.saveSeed("other seed words", pin: pin, walletId: other.id)
        defer {
            keychain.deleteSeed(walletId: other.id)
            UserDefaults.standard.set(savedActiveId, forKey: activeIdKey)
        }
        let (manager, trezorView) = await managerRunning()
        manager.wallets = [info, other]
        let events = EventLog()
        let fullOpens = Gate()
        let fullOpenEnds = Gate()
        manager.openFullWalletForTesting = { [self] _ in
            fullOpens.open()
            await fullOpenEnds.wait()
            return fullWallet(manager, events: EventLog(), opened: walletA)
        }
        let otherWallet = SpyWallet()
        otherWallet.mainAddress = "address-of-other"
        otherWallet.log = { events.add("other \($0)") }
        trezorView.mainAddress = walletA
        var opens = 0
        manager.openWalletForTesting = { _ in
            opens += 1
            guard opens == 1 else {
                events.add("open the trezor view")
                return trezorView
            }
            events.add("open other")
            return otherWallet
        }

        let session = Task { await manager.runHardwareSyncSession() }
        await fullOpens.wait()
        // Cancel: the sheet closes and the main screen is live again.
        manager.cancelHardwareSession()
        let tap = try XCTUnwrap(manager.prepareSwitchToWallet(id: other.id))
        try await manager.completeSwitchToWallet(target: tap.target, persistPrevious: tap.previous)
        XCTAssertTrue(manager.moneroWallet === otherWallet)
        // The session sees the Cancel, stops the FULL wallet and ends.
        fullOpenEnds.open()
        await session.value

        XCTAssertEqual(events.items, ["open other"], "The session opens no wallet, and the other wallet keeps running")
        XCTAssertTrue(manager.moneroWallet === otherWallet, "The other wallet stays the bound wallet")
        XCTAssertEqual(manager.activeWallet?.id, other.id)
        XCTAssertEqual(manager.primaryAddress, "address-of-other", "Receive shows the other wallet's address")
        XCTAssertFalse(manager.isViewOnly, "The other wallet can still send")
        XCTAssertTrue(manager.isUnlocked)
        XCTAssertEqual(manager.hardwareSessionState, .idle)
        manager.lock()
    }
}

// MARK: - Lock during a wallet open

/// A lock that comes in while a wallet opens holds: the app stays locked, and
/// the next unlock opens the wallet once. The target wallet keeps its keys in
/// the Keychain under the test PIN. No wallet2 runs.
@MainActor
final class LockDuringOpenTests: XCTestCase {

    private let pin = "123456"
    private let activeIdKey = "one.monero.walletStore.activeWalletId"
    private let keychain = KeychainStorage()
    private let trezor = WalletSource.hardware(.trezor(TrezorBinding(model: "Safe 7", deviceId: "T1")))
    private var savedSettings: SavedNodeSettings!
    private var savedActiveId: String?
    private var keychainWalletIds: [UUID] = []

    override func setUp() async throws {
        savedSettings = SavedNodeSettings()
        savedActiveId = UserDefaults.standard.string(forKey: activeIdKey)
        ["selectedNodeURL", "customNodes", "isTestnet"].forEach { UserDefaults.standard.removeObject(forKey: $0) }
        UserDefaults.standard.set("http://localhost:1", forKey: "selectedNodeURL")
    }

    override func tearDown() async throws {
        for id in keychainWalletIds {
            keychain.deleteViewOnly(walletId: id)
            keychain.deleteSeed(walletId: id)
        }
        UserDefaults.standard.set(savedActiveId, forKey: activeIdKey)
        savedSettings.restore()
    }

    private func wallet(_ source: WalletSource, name: String) -> WalletInfo {
        WalletInfo(id: UUID(), name: name, source: source, createdAt: Date(), restoreHeight: 0, syncResetCount: 0,
                   userCreatedSubaddressIndices: [], cachedPrimaryAddress: nil, cachedBalance: nil)
    }

    /// A wallet whose keys are in the Keychain under the test PIN.
    private func walletInTheKeychain(_ source: WalletSource) throws -> WalletInfo {
        let info = wallet(source, name: "Target")
        keychainWalletIds.append(info.id)
        switch source {
        case .seed:
            try keychain.saveSeed("target seed words", pin: pin, walletId: info.id)
        case .viewOnly, .hardware:
            try keychain.saveViewOnly(address: "target address", viewKey: "target view key", pin: pin, walletId: info.id)
        }
        return info
    }

    /// An unlocked manager. Its wallet `running` is open on `from`.
    private func managerRunning(_ from: WalletInfo, wallets: [WalletInfo]) async -> (WalletManager, SpyWallet) {
        let manager = WalletManager()
        manager.wallets = wallets
        manager.activeWallet = from
        manager.isUnlocked = true
        manager.setCurrentPinForTesting(pin)
        let running = SpyWallet()
        manager.openRestartedWalletForTesting = { _ in running }
        XCTAssertTrue(manager.restartActiveWallet(with: .viewKeys(walletId: from.id, pin: pin)))
        await manager.restartTask?.value
        XCTAssertTrue(manager.moneroWallet === running)
        return (manager, running)
    }

    func testALockDuringASwitchToASeedWalletHolds() async throws {
        try await checkALockDuringASwitch(to: .seed(.polyseed))
    }

    func testALockDuringASwitchToAViewOnlyWalletHolds() async throws {
        try await checkALockDuringASwitch(to: .viewOnly)
    }

    func testALockDuringASwitchToATrezorWatchOnlyWalletHolds() async throws {
        try await checkALockDuringASwitch(to: trezor)
    }

    /// The app locks while a switch opens the target wallet. The wallet that
    /// opened stops before it shows, the app stays locked, and the next
    /// unlock opens the target wallet.
    private func checkALockDuringASwitch(to source: WalletSource) async throws {
        let from = wallet(.viewOnly, name: "From")
        let target = try walletInTheKeychain(source)
        let (manager, _) = await managerRunning(from, wallets: [from, target])
        let events = EventLog()
        let opening = Gate()
        let openEnds = Gate()
        let first = SpyWallet()
        first.log = { events.add("first \($0)") }
        let second = SpyWallet()
        manager.openWalletForTesting = { id in
            XCTAssertEqual(id, target.id)
            events.add("open")
            guard events.items.filter({ $0 == "open" }).count == 1 else { return second }
            opening.open()
            await openEnds.wait()
            return first
        }

        XCTAssertNotNil(manager.prepareSwitchToWallet(id: target.id))
        let switching = Task { try await manager.completeSwitchToWallet(target: target) }
        await opening.wait()
        manager.lock()
        openEnds.open()

        let result = await switching.result
        XCTAssertThrowsError(try result.get()) { XCTAssertEqual($0 as? WalletError, .notUnlocked) }
        XCTAssertEqual(events.items, ["open", "first stop", "first stopped"], "The wallet that opened stops")
        XCTAssertFalse(manager.isUnlocked, "The app stays locked")
        XCTAssertNil(manager.moneroWallet, "The wallet that opened does not show")

        try await manager.unlock(pin: pin)

        XCTAssertEqual(events.items, ["open", "first stop", "first stopped", "open"])
        XCTAssertTrue(manager.isUnlocked)
        XCTAssertTrue(manager.moneroWallet === second, "The unlock opens the target wallet")
        XCTAssertEqual(manager.activeWallet?.id, target.id)
    }

    /// The PIN comes in while the wallet that opened after the lock still
    /// stops. The unlock waits for that stop, so two opens of one wallet never
    /// run at the same time.
    func testAnUnlockWaitsUntilTheWalletThatTheLockStoppedHasStopped() async throws {
        let from = wallet(.viewOnly, name: "From")
        let target = try walletInTheKeychain(.seed(.polyseed))
        let (manager, _) = await managerRunning(from, wallets: [from, target])
        let events = EventLog()
        let opening = Gate()
        let openEnds = Gate()
        let stopEnds = Gate()
        let first = SpyWallet()
        first.stopGate = stopEnds
        first.log = { events.add("first \($0)") }
        let second = SpyWallet()
        manager.openWalletForTesting = { _ in
            events.add("open")
            guard events.items.filter({ $0 == "open" }).count == 1 else { return second }
            opening.open()
            await openEnds.wait()
            return first
        }

        XCTAssertNotNil(manager.prepareSwitchToWallet(id: target.id))
        let switching = Task { try? await manager.completeSwitchToWallet(target: target) }
        await opening.wait()
        manager.lock()
        let unlocking = Task { try await manager.unlock(pin: self.pin) }
        openEnds.open()
        try await Task.sleep(nanoseconds: 1_000_000_000)
        XCTAssertEqual(events.items, ["open", "first stop"], "The unlock waits while the first wallet stops")
        XCTAssertFalse(manager.isUnlocked)

        stopEnds.open()
        _ = await switching.value
        try await unlocking.value

        XCTAssertEqual(events.items, ["open", "first stop", "first stopped", "open"])
        XCTAssertTrue(manager.isUnlocked)
        XCTAssertTrue(manager.moneroWallet === second)
    }

    /// The app locks while a switch stops the old wallet, and the PIN comes in
    /// before that stop ends. The unlock opens the target wallet, and the
    /// switch then opens no second wallet.
    func testAPINDuringASwitchStopOpensTheTargetWalletOnce() async throws {
        let from = wallet(.viewOnly, name: "From")
        let target = try walletInTheKeychain(.seed(.polyseed))
        let (manager, old) = await managerRunning(from, wallets: [from, target])
        let events = EventLog()
        let stopping = Gate()
        let stopEnds = Gate()
        old.stopGate = stopEnds
        old.log = { item in
            events.add("old \(item)")
            if item == "stop" { stopping.open() }
        }
        let opened = SpyWallet()
        manager.openWalletForTesting = { id in
            XCTAssertEqual(id, target.id)
            events.add("open")
            return opened
        }

        XCTAssertNotNil(manager.prepareSwitchToWallet(id: target.id))
        let switching = Task { try await manager.completeSwitchToWallet(target: target) }
        await stopping.wait()
        manager.lock()
        try await manager.unlock(pin: pin)
        XCTAssertTrue(manager.moneroWallet === opened, "The unlock opens the target wallet")

        stopEnds.open()
        let result = await switching.result
        XCTAssertThrowsError(try result.get()) { XCTAssertEqual($0 as? WalletError, .notUnlocked) }
        XCTAssertEqual(events.items, ["old stop", "open", "old stopped"], "The switch opens no second wallet")
        XCTAssertTrue(manager.isUnlocked)
        XCTAssertTrue(manager.moneroWallet === opened)
    }
}

// MARK: - Another wallet becomes the open wallet during a wallet open (IK8)

/// Edit Wallet can delete the wallet that a switch still opens. The delete
/// makes the next wallet the open wallet and starts a second switch. The
/// wallet that the first switch opened is the removed one: it stops, and its
/// address, balance and history never show under the next wallet. The second
/// switch opens the next wallet once. The same rule holds for Remove All, a
/// wallet switch during a restart, and Add Wallet. No wallet2 runs.
@MainActor
final class DeleteDuringOpenTests: XCTestCase {

    private let pin = "123456"
    private let keychain = KeychainStorage()
    private let store = WalletStore()
    /// The Monero General Fund's published view-only pair (see ViewKeyCheckTests).
    private let fundAddress = "44AFFq5kSiGBoZ4NMDwYtN18obc8AemS33DBLWs3H7otXft3XjrpDtQGv7SqSsaBYBb98uNbr2VBBEt7f2wfn3RVGQBEP3A"
    private let fundViewKey = "f359631075708155cc3d92a32b75a7d02a5dcf27756707b47a2b31b21c389501"
    private let nextRestoreHeight: UInt64 = 3_412_345
    private var savedSettings: SavedNodeSettings!

    override func setUp() async throws {
        savedSettings = SavedNodeSettings()
        ["selectedNodeURL", "customNodes"].forEach { UserDefaults.standard.removeObject(forKey: $0) }
        UserDefaults.standard.set(false, forKey: "isTestnet")
        UserDefaults.standard.set("http://localhost:1", forKey: "selectedNodeURL")
        WalletManager().deleteAllWallets()
        keychain.resetFailedAttempts()
    }

    override func tearDown() async throws {
        WalletManager().deleteAllWallets()
        keychain.resetFailedAttempts()
        savedSettings.restore()
    }

    private func row(_ id: String) -> MoneroTransaction {
        MoneroTransaction(id: id, type: .incoming, amount: 1, fee: 0, address: "", timestamp: Date(),
                          confirmations: 20, status: .confirmed, memo: nil, blockHeight: 3_000_000)
    }

    /// Lets the main queue run what it holds, as `receive(on:)` sends there.
    private func mainQueueDrained() async {
        await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }
    }

    /// Waits until `done` holds, 20 s at most (a switch waits 0.4 s and
    /// derives the Keychain key from the PIN).
    private func waitUntil(_ done: @MainActor () -> Bool) async throws {
        for _ in 0..<2000 where !done() {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        await mainQueueDrained()
    }

    /// The wallets "Removed" and "Next", saved the way Add Wallet saves
    /// them, and a manager that the PIN unlocked on "Next". "Next" is a seed
    /// wallet. `running` is its open wallet.
    private func managerUnlockedOnNext(removedIsViewOnly: Bool, running: SpyWallet) async throws
        -> (manager: WalletManager, removed: WalletInfo, next: WalletInfo) {
        let manager = WalletManager()
        if removedIsViewOnly {
            try await manager.restoreViewOnlyWallet(name: "Removed", address: fundAddress, viewKey: fundViewKey, pin: pin)
        } else {
            try manager.addWallet(name: "Removed", mnemonic: manager.generatePolyseed(), pin: pin)
        }
        let removed = try XCTUnwrap(manager.activeWallet)
        try manager.addWallet(name: "Next", mnemonic: manager.generatePolyseed(), pin: pin, restoreHeight: nextRestoreHeight)
        let next = try XCTUnwrap(manager.activeWallet)
        manager.openWalletForTesting = { _ in running }
        try await manager.unlock(pin: pin)
        XCTAssertTrue(manager.moneroWallet === running)
        XCTAssertEqual(manager.activeWallet?.id, next.id)
        return (manager, removed, next)
    }

    /// A wallet that names itself in each value a screen can show.
    private func spy(_ name: String, balance: Decimal, _ events: EventLog) -> SpyWallet {
        let spy = SpyWallet()
        spy.mainAddress = "address-of-\(name)"
        spy.address = "address-of-\(name)"
        spy.balance = balance
        spy.unlockedBalance = balance
        spy.transactions = [row("\(name)-1")]
        spy.log = { events.add("\(name) \($0)") }
        return spy
    }

    /// The wallet that the open of "Removed" returns, with values that no
    /// screen of "Next" may show.
    private func removedSpy(_ events: EventLog) -> SpyWallet {
        spy("removed", balance: 9, events)
    }

    private func nextSpy(_ events: EventLog) -> SpyWallet {
        spy("next", balance: 3, events)
    }

    /// Records each value that Receive, Home and Send read from the manager.
    private func watch(_ manager: WalletManager, into shown: EventLog) -> [AnyCancellable] {
        [
            manager.$primaryAddress.sink { shown.add("main address \($0)") },
            manager.$address.sink { shown.add("address \($0)") },
            manager.$balance.sink { shown.add("balance \($0)") },
            manager.$unlockedBalance.sink { shown.add("unlocked \($0)") },
            manager.$transactions.sink { rows in shown.add("rows \(rows.map(\.id).joined(separator: ","))") },
        ]
    }

    /// What the wallet `name` (balance 9) sends after its open: a new
    /// receive address, a balance, a payment and a restore height. A bound
    /// wallet shows and saves these.
    private func sendsNews(_ spy: SpyWallet, _ name: String) async {
        spy.address = "address-of-\(name)-2"
        spy.balance = 11
        spy.unlockedBalance = 11
        spy.transactions = [row("\(name)-2"), row("\(name)-1")]
        spy.actualRestoreHeight = 77
        spy.syncState = .synced
        await mainQueueDrained()
    }

    private func removedWalletSendsNews(_ spy: SpyWallet) async {
        await sendsNews(spy, "removed")
    }

    /// The values of the wallet `name` (balance 9, then 11) that showed.
    private func values(of name: String, in shown: EventLog) -> [String] {
        shown.items.filter { $0.contains(name) || ["balance 9", "balance 11", "unlocked 9", "unlocked 11"].contains($0) }
    }

    private func removedValues(in shown: EventLog) -> [String] {
        values(of: "removed", in: shown)
    }

    /// The words of `wallet` in the Keychain. A test compares them and
    /// never prints them.
    private func words(of wallet: WalletInfo) throws -> [String] {
        try XCTUnwrap(keychain.getSeed(pin: pin, walletId: wallet.id)).split(separator: " ").map(String.init)
    }

    func testADeleteDuringTheOpenOfASeedWalletNeverShowsItUnderTheNextWallet() async throws {
        try await checkADeleteDuringTheOpen(removedIsViewOnly: false)
    }

    func testADeleteDuringTheOpenOfAViewOnlyWalletNeverShowsItUnderTheNextWallet() async throws {
        try await checkADeleteDuringTheOpen(removedIsViewOnly: true)
    }

    /// The user taps "Removed" in the wallet list and deletes it in Edit
    /// Wallet while it still opens. The open then ends before the second
    /// switch opens "Next".
    private func checkADeleteDuringTheOpen(removedIsViewOnly: Bool) async throws {
        let (manager, removed, next) = try await managerUnlockedOnNext(removedIsViewOnly: removedIsViewOnly, running: SpyWallet())
        let events = EventLog()
        let opening = Gate()
        let openEnds = Gate()
        let removedWallet = removedSpy(events)
        let nextWallet = nextSpy(events)
        manager.openWalletForTesting = { id in
            guard id == removed.id else {
                events.add("open next")
                return nextWallet
            }
            events.add("open removed")
            opening.open()
            await openEnds.wait()
            return removedWallet
        }

        let first = try XCTUnwrap(manager.prepareSwitchToWallet(id: removed.id))
        let switching = Task { try await manager.completeSwitchToWallet(target: first.target, persistPrevious: first.previous) }
        await opening.wait()
        manager.deleteWallet(id: removed.id)
        XCTAssertEqual(manager.activeWallet?.id, next.id, "The delete makes Next the open wallet")
        XCTAssertEqual(manager.wallets.map(\.id), [next.id])
        let shown = EventLog()
        let watches = watch(manager, into: shown)
        openEnds.open()
        let result = await switching.result

        XCTAssertThrowsError(try result.get(), "The first switch lost its wallet")
        XCTAssertFalse(manager.moneroWallet === removedWallet, "The removed wallet never binds")
        XCTAssertNotEqual(manager.primaryAddress, "address-of-removed", "Receive never shows the removed wallet's address")
        XCTAssertTrue(manager.isSwitchingWallet, "The wallet list takes no tap while the second switch runs")
        await removedWalletSendsNews(removedWallet)
        XCTAssertEqual(removedValues(in: shown), [], "No value of the removed wallet showed under Next: \(shown.items)")

        try await waitUntil { manager.moneroWallet === nextWallet }
        await removedWalletSendsNews(removedWallet)
        watches.forEach { $0.cancel() }

        XCTAssertEqual(events.items, ["open removed", "removed stop", "removed stopped", "open next"],
                       "The removed wallet stops, and Next opens once")
        XCTAssertTrue(manager.moneroWallet === nextWallet, "The second switch opens Next")
        XCTAssertTrue(manager.isUnlocked)
        XCTAssertFalse(manager.isSwitchingWallet)
        XCTAssertEqual(manager.activeWallet?.id, next.id)
        XCTAssertEqual(manager.primaryAddress, "address-of-next")
        XCTAssertEqual(manager.address, "address-of-next")
        XCTAssertEqual(manager.balance, 3)
        XCTAssertEqual(manager.unlockedBalance, 3)
        XCTAssertEqual(manager.transactions.map(\.id), ["next-1"])
        XCTAssertEqual(removedValues(in: shown), [], "No value of the removed wallet showed under Next: \(shown.items)")
        XCTAssertEqual(manager.restoreHeight, nextRestoreHeight)
        XCTAssertEqual(store.loadWallets().first { $0.id == next.id }?.restoreHeight, nextRestoreHeight,
                       "Next keeps its own restore height")
        manager.lock()
    }

    /// The same delete, but the open of "Removed" ends only after the second
    /// switch has opened "Next". The late wallet stops and "Next" stays.
    func testAnOpenThatEndsAfterTheNextWalletOpenedStopsItsWallet() async throws {
        let (manager, removed, next) = try await managerUnlockedOnNext(removedIsViewOnly: false, running: SpyWallet())
        let events = EventLog()
        let opening = Gate()
        let openEnds = Gate()
        let removedWallet = removedSpy(events)
        let nextWallet = nextSpy(events)
        manager.openWalletForTesting = { id in
            guard id == removed.id else {
                events.add("open next")
                return nextWallet
            }
            events.add("open removed")
            opening.open()
            await openEnds.wait()
            return removedWallet
        }

        let first = try XCTUnwrap(manager.prepareSwitchToWallet(id: removed.id))
        let switching = Task { try await manager.completeSwitchToWallet(target: first.target, persistPrevious: first.previous) }
        await opening.wait()
        manager.deleteWallet(id: removed.id)
        try await waitUntil { manager.moneroWallet === nextWallet }
        XCTAssertEqual(manager.primaryAddress, "address-of-next")
        let shown = EventLog()
        let watches = watch(manager, into: shown)
        openEnds.open()
        let result = await switching.result
        await removedWalletSendsNews(removedWallet)
        watches.forEach { $0.cancel() }

        XCTAssertThrowsError(try result.get(), "The first switch lost its wallet")
        XCTAssertEqual(events.items, ["open removed", "open next", "removed stop", "removed stopped"],
                       "The removed wallet stops, and Next keeps running")
        XCTAssertTrue(manager.moneroWallet === nextWallet, "Next stays the bound wallet")
        XCTAssertTrue(manager.isUnlocked)
        XCTAssertFalse(manager.isSwitchingWallet)
        XCTAssertEqual(manager.activeWallet?.id, next.id)
        XCTAssertEqual(manager.primaryAddress, "address-of-next")
        XCTAssertEqual(manager.address, "address-of-next")
        XCTAssertEqual(manager.balance, 3)
        XCTAssertEqual(manager.transactions.map(\.id), ["next-1"])
        XCTAssertEqual(removedValues(in: shown), [], "No value of the removed wallet showed under Next: \(shown.items)")
        XCTAssertEqual(store.loadWallets().first { $0.id == next.id }?.restoreHeight, nextRestoreHeight,
                       "Next keeps its own restore height")

        // Next's own news still shows: its bindings are in place.
        nextWallet.balance = 4
        await mainQueueDrained()
        XCTAssertEqual(manager.balance, 4)
        manager.lock()
    }

    /// The delete lands before the first switch reads the keys of "Removed".
    /// That switch opens no wallet. The wallet list stays shut for taps until
    /// the second switch has opened "Next".
    func testASwitchThatLostItsWalletLeavesTheListShutUntilTheNextWalletOpened() async throws {
        let (manager, removed, next) = try await managerUnlockedOnNext(removedIsViewOnly: false, running: SpyWallet())
        let events = EventLog()
        let nextOpening = Gate()
        let nextOpenEnds = Gate()
        let nextWallet = nextSpy(events)
        manager.openWalletForTesting = { id in
            guard id == next.id else {
                events.add("open removed")
                return SpyWallet()
            }
            events.add("open next")
            nextOpening.open()
            await nextOpenEnds.wait()
            return nextWallet
        }

        let first = try XCTUnwrap(manager.prepareSwitchToWallet(id: removed.id))
        let switching = Task { try await manager.completeSwitchToWallet(target: first.target, persistPrevious: first.previous) }
        manager.deleteWallet(id: removed.id)
        let result = await switching.result
        await nextOpening.wait()

        XCTAssertThrowsError(try result.get(), "The first switch lost its wallet")
        XCTAssertTrue(manager.isSwitchingWallet, "The second switch still opens Next")
        XCTAssertNil(manager.moneroWallet)

        nextOpenEnds.open()
        try await waitUntil { manager.moneroWallet === nextWallet }

        XCTAssertEqual(events.items, ["open next"], "The removed wallet never opens, and Next opens once")
        XCTAssertFalse(manager.isSwitchingWallet)
        XCTAssertTrue(manager.isUnlocked)
        XCTAssertEqual(manager.activeWallet?.id, next.id)
        XCTAssertEqual(manager.primaryAddress, "address-of-next")
        manager.lock()
    }

    // MARK: Remove All during a wallet open (IK8-R)

    /// Remove All on the lock screen lands while the unlock still opens the
    /// wallet. The opened wallet stops. The app stays locked and shows no
    /// value of the removed wallet behind the Welcome screen.
    func testRemoveAllDuringAnOpenShowsNoWallet() async throws {
        let manager = WalletManager()
        try manager.addWallet(name: "Removed", mnemonic: manager.generatePolyseed(), pin: pin)
        let events = EventLog()
        let opening = Gate()
        let openEnds = Gate()
        let removedWallet = removedSpy(events)
        manager.openWalletForTesting = { _ in
            opening.open()
            await openEnds.wait()
            return removedWallet
        }

        let unlocking = Task { try await manager.unlock(pin: pin) }
        await opening.wait()
        manager.deleteAllWallets()
        XCTAssertNil(manager.activeWallet)
        let shown = EventLog()
        let watches = watch(manager, into: shown)
        openEnds.open()
        let result = await unlocking.result
        await removedWalletSendsNews(removedWallet)
        watches.forEach { $0.cancel() }

        XCTAssertThrowsError(try result.get(), "The unlock lost its wallet")
        XCTAssertEqual(events.items, ["removed stop", "removed stopped"], "The removed wallet stops")
        XCTAssertNil(manager.moneroWallet, "The removed wallet never binds")
        XCTAssertFalse(manager.isUnlocked, "The app stays locked")
        XCTAssertEqual(manager.primaryAddress, "")
        XCTAssertEqual(removedValues(in: shown), [], "No value of the removed wallet showed: \(shown.items)")
    }

    // MARK: A wallet switch during the restart after a payment link (IK8-E)

    /// A payment-link screen stopped the open wallet "Linked". The screen
    /// closes and "Linked" starts again. The user taps "Tapped" in the
    /// wallet list while it starts. The open of "Linked" ends before the
    /// switch opens "Tapped".
    func testASwitchDuringTheRestartAfterAPaymentLinkNeverShowsThePreviousWallet() async throws {
        try await checkASwitchDuringTheRestart(restartEndsFirst: true)
    }

    /// The same tap, but the open of "Linked" ends only after the switch has
    /// opened "Tapped". The late wallet stops and "Tapped" stays.
    func testARestartThatEndsAfterTheSwitchStopsItsWallet() async throws {
        try await checkASwitchDuringTheRestart(restartEndsFirst: false)
    }

    private func checkASwitchDuringTheRestart(restartEndsFirst: Bool) async throws {
        let savedLogin = NodeCredentialStore.load(isTestnet: false)
        defer { NodeCredentialStore.save(login: savedLogin.login, password: savedLogin.password, isTestnet: false) }
        // No wallet is deleted here: "Removed" is the wallet the user taps,
        // "Next" is the wallet with the payment link.
        let (manager, tapped, _) = try await managerUnlockedOnNext(removedIsViewOnly: false, running: SpyWallet())
        let wordsOfTapped = try words(of: tapped)
        let suspended = await manager.suspendActiveWalletForEnvelope()
        XCTAssertTrue(suspended)
        let events = EventLog()
        let restarting = Gate()
        let restartEnds = Gate()
        let linkedWallet = spy("linked", balance: 9, events)
        let tappedWallet = spy("tapped", balance: 3, events)
        var opens = 0
        manager.openWalletForTesting = { _ in
            opens += 1
            guard opens == 1 else {
                events.add("open tapped")
                return tappedWallet
            }
            events.add("open linked")
            restarting.open()
            await restartEnds.wait()
            return linkedWallet
        }

        let restart = Task { try await manager.resumeActiveWalletAfterEnvelope() }
        await restarting.wait()
        let tap = try XCTUnwrap(manager.prepareSwitchToWallet(id: tapped.id))
        let screens = manager.walletSessionId
        let shown = EventLog()
        let watches = watch(manager, into: shown)
        let switching = Task { try await manager.completeSwitchToWallet(target: tap.target, persistPrevious: tap.previous) }
        if restartEndsFirst {
            restartEnds.open()
            _ = await restart.result
            XCTAssertFalse(manager.moneroWallet === linkedWallet, "The previous wallet never binds")
            XCTAssertTrue(manager.isSwitchingWallet, "The switch still runs")
        }
        try await switching.value
        if !restartEndsFirst {
            XCTAssertTrue(manager.moneroWallet === tappedWallet)
            restartEnds.open()
        }
        let restarted = await restart.result
        await sendsNews(linkedWallet, "linked")
        watches.forEach { $0.cancel() }

        XCTAssertNoThrow(try restarted.get(), "The restart ends with no error, so the app does not lock")
        XCTAssertEqual(events.items, restartEndsFirst
                       ? ["open linked", "linked stop", "linked stopped", "open tapped"]
                       : ["open linked", "open tapped", "linked stop", "linked stopped"],
                       "The previous wallet stops, and the tapped wallet opens once")
        XCTAssertTrue(manager.moneroWallet === tappedWallet, "The tapped wallet is the bound wallet")
        XCTAssertTrue(manager.isUnlocked)
        XCTAssertFalse(manager.isSwitchingWallet)
        XCTAssertEqual(manager.activeWallet?.id, tapped.id)
        XCTAssertEqual(manager.primaryAddress, "address-of-tapped")
        XCTAssertEqual(manager.address, "address-of-tapped")
        XCTAssertEqual(manager.balance, 3)
        XCTAssertEqual(manager.transactions.map(\.id), ["tapped-1"])
        XCTAssertEqual(values(of: "linked", in: shown), [], "No value of the previous wallet showed under the tapped wallet: \(shown.items)")
        XCTAssertEqual(manager.walletSessionId, screens, "The screens build once for the switch")
        XCTAssertEqual(store.loadWallets().first { $0.id == tapped.id }?.restoreHeight, 0,
                       "The tapped wallet keeps its own restore height")

        // A node change restarts the tapped wallet from its own words.
        let restartKeys = EventLog()
        manager.openRestartedWalletForTesting = { keys in
            restartKeys.add(keys == .seed(wordsOfTapped) ? "the words of tapped" : "other keys")
            return tappedWallet
        }
        manager.setNode(url: "http://localhost:2")
        await manager.restartTask?.value
        XCTAssertEqual(restartKeys.items, ["the words of tapped"])
        manager.lock()
    }

    // MARK: A restart just after Add Wallet (IK8-S)

    /// Add Wallet saves the new wallet and makes it the open wallet about
    /// 0.5 s before its unlock opens it. A node, login or proxy change in
    /// that time restarts the open wallet. The restart never opens the
    /// previous wallet's words under the new wallet.
    func testARestartJustAfterAddWalletNeverOpensThePreviousWalletsWords() async throws {
        let savedLogin = NodeCredentialStore.load(isTestnet: false)
        defer { NodeCredentialStore.save(login: savedLogin.login, password: savedLogin.password, isTestnet: false) }
        let events = EventLog()
        let (manager, _, previous) = try await managerUnlockedOnNext(removedIsViewOnly: false, running: spy("previous", balance: 9, events))
        let wordsOfPrevious = try words(of: previous)
        try manager.addWallet(name: "New", mnemonic: manager.generatePolyseed(), pin: pin)
        let new = try XCTUnwrap(manager.activeWallet)
        XCTAssertNotEqual(new.id, previous.id)
        let wordsOfNew = try words(of: new)
        let restartKeys = EventLog()
        let restarted = spy("previous", balance: 9, events)
        manager.openRestartedWalletForTesting = { keys in
            switch keys {
            case .seed(wordsOfPrevious): restartKeys.add("the words of previous")
            case .seed(wordsOfNew): restartKeys.add("the words of new")
            default: restartKeys.add("other keys")
            }
            return restarted
        }

        manager.setNode(url: "http://localhost:2")
        await manager.restartTask?.value

        XCTAssertEqual(restartKeys.items, [], "No restart opens a wallet before the new wallet's unlock")
        XCTAssertFalse(manager.moneroWallet === restarted)

        // The unlock of the Add Wallet screen opens the new wallet. A node
        // change then restarts it from its own words.
        let newWallet = spy("new", balance: 3, events)
        manager.openWalletForTesting = { _ in newWallet }
        try await manager.unlock(pin: pin)
        XCTAssertTrue(manager.moneroWallet === newWallet)
        XCTAssertEqual(manager.primaryAddress, "address-of-new")
        manager.setNode(url: "http://localhost:3")
        await manager.restartTask?.value
        XCTAssertEqual(restartKeys.items, ["the words of new"])
        manager.lock()
    }

    // MARK: The live wallet's keys just after Add Wallet

    /// Backup Seed's other formats and Export View Key read the live wallet.
    /// From the save of Add Wallet to its unlock the live wallet is still
    /// the previous wallet's. Its words and its view key show only for the
    /// wallet it was opened for.
    func testTheLiveWalletsKeysShowOnlyForItsOwnWallet() async throws {
        let running = SpyWallet()
        running.mainAddress = fundAddress
        running.legacyWords = ["legacy", "of", "previous"]
        running.polyseedWords = ["polyseed", "of", "previous"]
        running.viewKey = String(repeating: "ab", count: 32)
        let (manager, _, previous) = try await managerUnlockedOnNext(removedIsViewOnly: false, running: running)
        XCTAssertEqual(manager.getLegacySeed(), ["legacy", "of", "previous"])
        XCTAssertEqual(manager.getPolyseed(), ["polyseed", "of", "previous"])
        XCTAssertEqual(manager.currentViewKey, running.viewKey)
        XCTAssertEqual(manager.exportViewKeyData(expectedWalletId: previous.id)?.viewKey, running.viewKey)

        try manager.addWallet(name: "New", mnemonic: manager.generatePolyseed(), pin: pin)
        let new = try XCTUnwrap(manager.activeWallet)
        XCTAssertTrue(manager.moneroWallet === running, "The previous wallet runs until the new wallet's unlock")

        XCTAssertNil(manager.getLegacySeed(), "Backup Seed shows no words of the previous wallet for the new wallet")
        XCTAssertNil(manager.getPolyseed(), "Backup Seed shows no words of the previous wallet for the new wallet")
        XCTAssertNil(manager.currentViewKey, "No view key of the previous wallet for the new wallet")
        XCTAssertNil(manager.exportViewKeyData(expectedWalletId: new.id)?.viewKey, "Export View Key gives no key of the previous wallet")

        // The unlock of the Add Wallet screen opens the new wallet: its
        // own keys show.
        let newWallet = SpyWallet()
        newWallet.mainAddress = fundAddress
        newWallet.legacyWords = ["legacy", "of", "new"]
        newWallet.viewKey = String(repeating: "cd", count: 32)
        manager.openWalletForTesting = { _ in newWallet }
        try await manager.unlock(pin: pin)
        XCTAssertEqual(manager.getLegacySeed(), ["legacy", "of", "new"])
        XCTAssertEqual(manager.exportViewKeyData(expectedWalletId: new.id)?.viewKey, newWallet.viewKey)
        manager.lock()
    }
}

// MARK: - State on a wallet switch

/// A wallet switch shows only the next wallet's history, balance and receive
/// address, at no moment the previous wallet's. No wallet2 runs.
@MainActor
final class SwitchHistoryTests: XCTestCase {

    private let pin = "123456"
    private let activeIdKey = "one.monero.walletStore.activeWalletId"
    private let keychain = KeychainStorage()
    private var savedSettings: SavedNodeSettings!
    private var savedActiveId: String?
    private var keychainWalletIds: [UUID] = []

    override func setUp() async throws {
        savedSettings = SavedNodeSettings()
        savedActiveId = UserDefaults.standard.string(forKey: activeIdKey)
        ["selectedNodeURL", "customNodes", "isTestnet"].forEach { UserDefaults.standard.removeObject(forKey: $0) }
        UserDefaults.standard.set("http://localhost:1", forKey: "selectedNodeURL")
    }

    override func tearDown() async throws {
        for id in keychainWalletIds {
            keychain.deleteSeed(walletId: id)
        }
        UserDefaults.standard.set(savedActiveId, forKey: activeIdKey)
        savedSettings.restore()
    }

    private func wallet(_ source: WalletSource, name: String) -> WalletInfo {
        WalletInfo(id: UUID(), name: name, source: source, createdAt: Date(), restoreHeight: 0, syncResetCount: 0,
                   userCreatedSubaddressIndices: [], cachedPrimaryAddress: nil, cachedBalance: nil)
    }

    private func row(_ id: String) -> MoneroTransaction {
        MoneroTransaction(id: id, type: .incoming, amount: 1, fee: 0, address: "", timestamp: Date(),
                          confirmations: 20, status: .confirmed, memo: nil, blockHeight: 3_000_000)
    }

    /// Lets the main queue run what it holds, as `receive(on:)` sends there.
    private func mainQueueDrained() async {
        await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }
    }

    /// An unlocked manager with `running` open on the wallet "From", and a
    /// target wallet whose seed is in the Keychain under the test PIN.
    private func managerRunning(_ running: SpyWallet) async throws -> (WalletManager, WalletInfo) {
        let from = wallet(.viewOnly, name: "From")
        let target = wallet(.seed(.polyseed), name: "Target")
        keychainWalletIds.append(target.id)
        try keychain.saveSeed("target seed words", pin: pin, walletId: target.id)

        let manager = WalletManager()
        manager.wallets = [from, target]
        manager.activeWallet = from
        manager.isUnlocked = true
        manager.setCurrentPinForTesting(pin)
        manager.openRestartedWalletForTesting = { _ in running }
        XCTAssertTrue(manager.restartActiveWallet(with: .viewKeys(walletId: from.id, pin: pin)))
        await manager.restartTask?.value
        await mainQueueDrained()
        return (manager, target)
    }

    // MARK: Payment-link leases

    private let fromAddress = "421Vsiy2LPfQ6ysDPS3vMyg5HTxDQvYjVKBmG4zVknn11Ah4TRuyqYrHLN1Y4x5ymM3UWzRBXamadcUwwM5ZRLpRR2Xf3US"
    private let targetAddress = "44brnfse17hd22wHkBmwXh7wBsXwGKV3y4FXgGCPkipADWbjEv4eQMpY3G7gYg7s1H6aAWdbTXJjR1yvUuHbk3uqLyd5rSw"

    /// An unlocked manager on the wallet "From" with its main address, and
    /// a second wallet "Target". No wallet runs and no PIN is kept, so the
    /// link runtime stops and starts nothing. The teardown locks, which
    /// resets the runtime.
    private func managerForLinkLeases() -> (manager: WalletManager, from: WalletInfo, target: WalletInfo) {
        let from = wallet(.seed(.polyseed), name: "From")
        let target = wallet(.seed(.polyseed), name: "Target")
        let manager = WalletManager()
        manager.wallets = [from, target]
        manager.activeWallet = from
        manager.isUnlocked = true
        manager.primaryAddress = fromAddress
        addTeardownBlock { @MainActor in
            manager.isUnlocked = false
            await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }
        }
        return (manager, from, target)
    }

    /// A link check holds the wallet "From" (a check runs on after the
    /// wallet list opens). The user switches to "Target" and taps Claim.
    /// That screen's lease must not come with "From" as the claim
    /// destination: it gets no lease, the check keeps its own, and the next
    /// lease reads the open wallet.
    func testALinkLeaseAfterASwitchDoesNotClaimToTheWalletFromBefore() async throws {
        let (manager, from, target) = managerForLinkLeases()
        let runtime = EnvelopeRuntime.shared
        XCTAssertFalse(runtime.holdsActiveWallet, "The runtime starts free")

        try await runtime.acquire(manager)
        XCTAssertEqual(runtime.destination, .init(address: fromAddress, walletName: "From", walletId: from.id))
        XCTAssertTrue(runtime.holdsOpenWalletsDestination(manager))

        XCTAssertNotNil(manager.prepareSwitchToWallet(id: target.id))
        XCTAssertEqual(manager.activeWallet?.id, target.id)
        XCTAssertFalse(runtime.holdsOpenWalletsDestination(manager), "A claim sends nothing now")
        do {
            try await runtime.acquire(manager)
            XCTFail("A claim on Target got a lease that pays \(runtime.destination?.walletName ?? "no wallet")")
            runtime.release()
        } catch {
            XCTAssertEqual(error as? EnvelopeRuntime.RuntimeError, .walletBusy)
        }
        XCTAssertTrue(runtime.holdsActiveWallet, "The running check keeps its lease")

        // The check ends and the wallet comes back. The next lease reads
        // the open wallet.
        runtime.release()
        await runtime.waitForActiveWallet()
        XCTAssertFalse(runtime.holdsActiveWallet)
        XCTAssertNil(runtime.destination)
        XCTAssertFalse(runtime.holdsOpenWalletsDestination(manager), "No destination, no claim")
        manager.primaryAddress = targetAddress
        try await runtime.acquire(manager)
        XCTAssertEqual(runtime.destination, .init(address: targetAddress, walletName: "Target", walletId: target.id))
        XCTAssertTrue(runtime.holdsOpenWalletsDestination(manager))
        runtime.release()
        await runtime.waitForActiveWallet()
    }

    /// The same when the check has ended and the wallet's restart only
    /// waits its short delay: the refused lease must not leave the wallet
    /// stopped.
    func testARefusedLinkLeaseStillGivesTheWalletBack() async throws {
        let (manager, _, target) = managerForLinkLeases()
        let runtime = EnvelopeRuntime.shared
        try await runtime.acquire(manager)
        runtime.release()
        XCTAssertTrue(runtime.holdsActiveWallet, "The restart waits its delay")

        XCTAssertNotNil(manager.prepareSwitchToWallet(id: target.id))
        do {
            try await runtime.acquire(manager)
            XCTFail("A claim on Target got a lease that pays \(runtime.destination?.walletName ?? "no wallet")")
            runtime.release()
        } catch {
            XCTAssertEqual(error as? EnvelopeRuntime.RuntimeError, .walletBusy)
        }
        await runtime.waitForActiveWallet()
        XCTAssertFalse(runtime.holdsActiveWallet, "The wallet is given back")
        XCTAssertNil(runtime.destination)
    }

    /// With no switch, a second screen joins the first screen's lease.
    func testASecondLinkLeaseOnTheSameWalletJoins() async throws {
        let (manager, from, _) = managerForLinkLeases()
        let runtime = EnvelopeRuntime.shared
        try await runtime.acquire(manager)
        try await runtime.acquire(manager)
        XCTAssertEqual(runtime.destination?.walletId, from.id)
        runtime.release()
        XCTAssertTrue(runtime.holdsActiveWallet)
        runtime.release()
        await runtime.waitForActiveWallet()
        XCTAssertFalse(runtime.holdsActiveWallet)
    }

    func testALinkLeaseKeepsItsDestinationOnlyForTheOpenWallet() {
        let open = UUID()
        XCTAssertTrue(EnvelopeRuntime.destinationIsCurrent(heldFor: open, activeWalletId: open))
        XCTAssertFalse(EnvelopeRuntime.destinationIsCurrent(heldFor: open, activeWalletId: UUID()))
        XCTAssertFalse(EnvelopeRuntime.destinationIsCurrent(heldFor: open, activeWalletId: nil))
        XCTAssertFalse(EnvelopeRuntime.destinationIsCurrent(heldFor: nil, activeWalletId: open))
        XCTAssertTrue(EnvelopeRuntime.destinationIsCurrent(heldFor: nil, activeWalletId: nil), "No wallet list: nothing to switch")
    }

    // MARK: Payment links and the Tor route

    private let linkAddress = "44brnfse17hd22wHkBmwXh7wBsXwGKV3y4FXgGCPkipADWbjEv4eQMpY3G7gYg7s1H6aAWdbTXJjR1yvUuHbk3uqLyd5rSw"
    private let torProxy = "127.0.0.1:9150"

    private var torRouteSaved = false

    /// Sets the Tor route, and puts the old one back after the test. Nil
    /// is Tor off. `notReadyProxyText` is Tor on with tor not ready. A
    /// `host:port` is Tor on with tor ready there.
    private func setTorRoute(_ text: String?) {
        let key = TorNetwork.enabledKey
        // One restore for each test, of the route from before the test.
        if !torRouteSaved {
            torRouteSaved = true
            let saved = UserDefaults.standard.object(forKey: key)
            let savedLive = TorNetwork.liveProxy
            addTeardownBlock {
                if let saved {
                    UserDefaults.standard.set(saved, forKey: key)
                } else {
                    UserDefaults.standard.removeObject(forKey: key)
                }
                TorNetwork.setLiveProxy(savedLive)
            }
        }
        UserDefaults.standard.set(text != nil, forKey: key)
        TorNetwork.setLiveProxy(text.flatMap { TorNetwork.parseProxy($0) })
    }

    /// The wallets the link runtime opened, first one first.
    @MainActor
    private final class OpenedWallets {
        var all: [SpyWallet] = []
        var torIsReady = true
    }

    /// The link runtime with a lease on the wallet "From". Its envelope
    /// wallets have no wallet2 behind them: each one keeps the Tor route of
    /// its open, as a real wallet does, and one opened while tor is not
    /// ready reports the kit's timeout. No tor starts.
    private func linkRuntime() async throws -> (EnvelopeRuntime, OpenedWallets) {
        let (manager, _, _) = managerForLinkLeases()
        let runtime = EnvelopeRuntime.shared
        let opened = OpenedWallets()
        let address = linkAddress
        runtime.torReadyForTesting = { opened.torIsReady }
        runtime.openEnvelopeForTesting = { _ in
            let wallet = SpyWallet()
            wallet.routeText = TorNetwork.proxyText()
            wallet.mainAddress = address
            wallet.daemonHeight = 3_000_100
            wallet.unlockedBalance = 1
            wallet.syncState = wallet.routeText == TorNetwork.notReadyProxyText ? .error("Connection timed out") : .synced
            opened.all.append(wallet)
            return wallet
        }
        addTeardownBlock { @MainActor in
            await runtime.closeEnvelope()
            runtime.openEnvelopeForTesting = nil
            runtime.torReadyForTesting = nil
        }
        try await runtime.acquire(manager)
        return (runtime, opened)
    }

    private var testLink: EnvelopeLink {
        EnvelopeLink(words: ["abandon", "ability", "able", "about"], restoreHeight: 3_000_000, amount: 0, expiry: 0,
                     id: "00000000000000d3")
    }

    func testAWalletKeepsAnOldRouteOnlyWhenItsProxyDiffers() {
        let notReady = TorNetwork.notReadyProxyText
        XCTAssertFalse(EnvelopeRuntime.keepsOldRoute(used: nil, now: ""), "No wallet is open")
        XCTAssertFalse(EnvelopeRuntime.keepsOldRoute(used: nil, now: torProxy))
        XCTAssertFalse(EnvelopeRuntime.keepsOldRoute(used: "", now: ""))
        XCTAssertFalse(EnvelopeRuntime.keepsOldRoute(used: torProxy, now: torProxy))
        XCTAssertTrue(EnvelopeRuntime.keepsOldRoute(used: notReady, now: torProxy), "Opened before tor was ready")
        XCTAssertTrue(EnvelopeRuntime.keepsOldRoute(used: "", now: torProxy), "Use Tor went on")
        XCTAssertTrue(EnvelopeRuntime.keepsOldRoute(used: "", now: notReady))
        XCTAssertTrue(EnvelopeRuntime.keepsOldRoute(used: torProxy, now: ""), "Use Tor went off")
        XCTAssertTrue(EnvelopeRuntime.keepsOldRoute(used: torProxy, now: notReady), "tor stopped")
    }

    /// Use Tor is on and a claim link opens while tor still starts. The
    /// check opens no wallet on the route that connects nowhere, and Retry
    /// passes once tor is ready.
    func testALinkCheckBeforeTorIsReadyOpensNoWalletAndRetryPasses() async throws {
        setTorRoute(TorNetwork.notReadyProxyText)
        let (runtime, opened) = try await linkRuntime()
        opened.torIsReady = false

        do {
            _ = try await runtime.check(link: testLink, address: linkAddress)
            XCTFail("The check passed with no route")
        } catch {
            XCTAssertEqual(error as? EnvelopeRuntime.RuntimeError, .nodeUnreachable(""))
        }
        XCTAssertTrue(opened.all.isEmpty, "No wallet opens while tor is not ready")
        XCTAssertNil(runtime.openEnvelopeId)

        // tor is ready, and the user taps Retry.
        setTorRoute(torProxy)
        opened.torIsReady = true
        _ = try await runtime.check(link: testLink, address: linkAddress)
        XCTAssertEqual(opened.all.map(\.routeText), [TorNetwork.proxyText()])
        XCTAssertEqual(TorNetwork.proxyText(), torProxy)

        runtime.release()
        await runtime.waitForActiveWallet()
    }

    /// A link's wallet that opened on another route than the route of now
    /// sends nothing and signs nothing. The next check opens it again on
    /// the route of now, and a check on the same route keeps it.
    func testALinkWalletOnAnOldRouteOpensAgain() async throws {
        setTorRoute(nil)
        let (runtime, opened) = try await linkRuntime()
        _ = try await runtime.check(link: testLink, address: linkAddress)
        XCTAssertEqual(opened.all.map(\.routeText), [""])
        let first = try XCTUnwrap(opened.all.first)
        let events = EventLog()
        first.log = { events.add($0) }

        // Use Tor goes on, and tor is ready.
        setTorRoute(torProxy)
        let polled = try await runtime.poll(envelopeId: testLink.id)
        XCTAssertNil(polled, "No look for blocks on the route from before")
        do {
            _ = try await runtime.sweep(envelopeId: testLink.id, envelopeAddress: linkAddress, to: fromAddress) { _ in
                XCTFail("A claim was signed on the route from before")
            }
            XCTFail("A claim went out on the route from before")
        } catch {
            XCTAssertEqual(error as? EnvelopeRuntime.RuntimeError, .walletBusy)
        }
        XCTAssertEqual(events.items, [], "The wallet from before connects no more")

        _ = try await runtime.check(link: testLink, address: linkAddress)
        XCTAssertEqual(opened.all.map(\.routeText), ["", torProxy])
        XCTAssertEqual(events.items, ["stop", "stopped"], "The wallet from before closed")

        _ = try await runtime.check(link: testLink, address: linkAddress)
        XCTAssertEqual(opened.all.count, 2, "The same route keeps the open wallet")

        runtime.release()
        await runtime.waitForActiveWallet()
    }

    /// The active wallet restarts (tor became ready) and a link screen
    /// takes the wallet meanwhile. The restart ends first, so its wallet
    /// never runs beside the link's wallet.
    func testALinkLeaseEndsAWalletRestartInFlight() async throws {
        let running = SpyWallet()
        let (manager, _) = try await managerRunning(running)
        let fromId = try XCTUnwrap(manager.activeWallet?.id)
        let events = EventLog()
        let late = SpyWallet()
        late.log = { events.add("late \($0)") }
        manager.openRestartedWalletForTesting = { _ in
            events.add("open")
            try? await Task.sleep(for: .milliseconds(300))
            return late
        }
        XCTAssertTrue(manager.restartActiveWallet(with: .viewKeys(walletId: fromId, pin: pin)))
        for _ in 0..<1000 where !events.items.contains("open") { await Task.yield() }
        XCTAssertEqual(events.items, ["open"], "The restart opens its wallet")

        let suspended = await manager.suspendActiveWalletForEnvelope()

        XCTAssertTrue(suspended)
        XCTAssertEqual(events.items, ["open", "late stop", "late stopped"], "The restart ended before the link's wallet opens")
        await manager.restartTask?.value
        XCTAssertNil(manager.moneroWallet, "No wallet runs beside the link's wallet")
    }

    /// Needs Restore compares a phrase in another format by its address,
    /// read from a throwaway wallet2. The active wallet restarts meanwhile
    /// (tor became ready). The check waits for the restart: its wallet
    /// stops for the check and starts again after it, like a running
    /// wallet. Before, the restart's wallet opened beside the throwaway
    /// wallet.
    func testTheAddressCheckOfAPhraseWaitsForAWalletRestartInFlight() async throws {
        // "Active" has its seed in the Keychain. "Lost" has no keys and
        // kept its address: only the address can prove a phrase is its own.
        let active = wallet(.seed(.polyseed), name: "Active")
        keychainWalletIds.append(active.id)
        try keychain.saveSeed("active seed words", pin: pin, walletId: active.id)
        var lost = wallet(.seed(.polyseed), name: "Lost")
        lost.cachedPrimaryAddress = targetAddress

        let manager = WalletManager()
        manager.wallets = [active, lost]
        manager.activeWallet = active
        manager.isUnlocked = true
        manager.setCurrentPinForTesting(pin)
        manager.refreshWalletsNeedingRestore()
        XCTAssertEqual(manager.walletsNeedingRestore, [lost.id])

        let events = EventLog()
        let late = SpyWallet()
        late.log = { events.add("late \($0)") }
        manager.openRestartedWalletForTesting = { _ in
            events.add("open")
            try? await Task.sleep(for: .milliseconds(300))
            return late
        }
        let again = SpyWallet()
        manager.openWalletForTesting = { _ in
            events.add("open again")
            return again
        }
        XCTAssertTrue(manager.restartActiveWallet(with: .seed(["active", "seed", "words"])))
        for _ in 0..<1000 where !events.items.contains("open") { await Task.yield() }
        XCTAssertEqual(events.items, ["open"], "The restart opens its wallet")

        do {
            _ = try await manager.matchWalletNeedingRestore(mnemonic: manager.generatePolyseed())
            XCTFail("The phrase is no wallet's")
        } catch WalletError.phraseMatchesNoWallet {}

        XCTAssertEqual(events.items, ["open", "late stop", "late stopped", "open again"],
                       "The restart's wallet stopped before the throwaway wallet opened")
        await manager.restartTask?.value
        XCTAssertTrue(manager.moneroWallet === again, "The wallet runs again after the check")
        XCTAssertEqual(manager.activeWallet?.id, active.id)
        manager.lock()
    }

    /// R-IE5: the app is in the background (sync paused) when the address
    /// check of a phrase starts the wallet again. The wallet that opens is
    /// paused too, as after a restart: wallet2 must not sync until iOS
    /// suspends the app in the middle of a request.
    func testTheAddressCheckOfAPhraseKeepsTheBackgroundPause() async throws {
        let active = wallet(.seed(.polyseed), name: "Active")
        keychainWalletIds.append(active.id)
        try keychain.saveSeed("active seed words", pin: pin, walletId: active.id)
        var lost = wallet(.seed(.polyseed), name: "Lost")
        lost.cachedPrimaryAddress = targetAddress

        let manager = WalletManager()
        manager.wallets = [active, lost]
        manager.activeWallet = active
        let running = SpyWallet()
        let again = SpyWallet()
        var opens = 0
        manager.openWalletForTesting = { _ in
            opens += 1
            return opens == 1 ? running : again
        }
        try await manager.unlock(pin: pin)
        manager.refreshWalletsNeedingRestore()
        XCTAssertEqual(manager.walletsNeedingRestore, [lost.id])
        XCTAssertTrue(manager.moneroWallet === running)

        // The app goes to the background.
        await manager.pauseSyncAsync()
        do {
            _ = try await manager.matchWalletNeedingRestore(mnemonic: manager.generatePolyseed())
            XCTFail("The phrase is no wallet's")
        } catch WalletError.phraseMatchesNoWallet {}

        XCTAssertTrue(manager.moneroWallet === again, "The wallet runs again after the check")
        XCTAssertTrue(manager.isSyncBlocked)
        XCTAssertEqual(again.pauseCount, 1, "The wallet that the check opened again is paused")
        manager.lock()
    }

    func testASwitchShowsOnlyTheNextWalletsRows() async throws {
        let running = SpyWallet()
        running.transactions = [row("from-1")]
        let (manager, target) = try await managerRunning(running)
        XCTAssertEqual(manager.transactions.map(\.id), ["from-1"])

        // The next wallet opens with its stored rows.
        let opened = SpyWallet()
        opened.transactions = [row("target-1")]
        manager.openWalletForTesting = { id in
            XCTAssertEqual(id, target.id)
            return opened
        }

        XCTAssertNotNil(manager.prepareSwitchToWallet(id: target.id))
        let shown = EventLog()
        let watch = manager.$transactions.sink { rows in shown.add(rows.map(\.id).joined(separator: ",")) }
        // A refresh of the previous wallet lands after the switch began.
        running.transactions = [row("from-2"), row("from-1")]
        await mainQueueDrained()
        XCTAssertEqual(manager.transactions, [], "The previous wallet's rows stay off")

        try await manager.completeSwitchToWallet(target: target)
        await mainQueueDrained()
        watch.cancel()

        XCTAssertTrue(manager.moneroWallet === opened)
        XCTAssertEqual(manager.transactions.map(\.id), ["target-1"], "The list holds only the next wallet's rows")
        XCTAssertFalse(shown.items.contains { $0.contains("from") }, "No previous wallet row showed: \(shown.items)")
    }

    func testASwitchShowsOnlyTheNextWalletsBalanceAndAddress() async throws {
        let running = SpyWallet()
        running.balance = 5
        running.unlockedBalance = 5
        running.address = "from-address-1"
        let (manager, target) = try await managerRunning(running)
        XCTAssertEqual(manager.balance, 5)
        XCTAssertEqual(manager.address, "from-address-1")

        // The next wallet opens with its stored balance and receive address.
        let opened = SpyWallet()
        opened.balance = 3
        opened.unlockedBalance = 2
        opened.address = "target-address"
        manager.openWalletForTesting = { _ in opened }

        XCTAssertNotNil(manager.prepareSwitchToWallet(id: target.id))
        let shown = EventLog()
        let watches = [
            manager.$balance.sink { shown.add("balance \($0)") },
            manager.$unlockedBalance.sink { shown.add("unlocked \($0)") },
            manager.$address.sink { shown.add("address \($0)") },
        ]
        // A refresh of the previous wallet lands after the switch began.
        running.balance = 7
        running.unlockedBalance = 7
        running.address = "from-address-2"
        await mainQueueDrained()
        XCTAssertEqual(manager.balance, 0, "The next wallet has no cached balance yet")
        XCTAssertEqual(manager.address, "")

        try await manager.completeSwitchToWallet(target: target)
        await mainQueueDrained()
        watches.forEach { $0.cancel() }

        XCTAssertTrue(manager.moneroWallet === opened)
        XCTAssertEqual(manager.balance, 3)
        XCTAssertEqual(manager.unlockedBalance, 2)
        XCTAssertEqual(manager.address, "target-address")
        // The switch leaves the unlocked balance as it was until the next
        // wallet binds, so only the late value counts there.
        let previous = shown.items.filter { ["balance 5", "balance 7", "unlocked 7"].contains($0) || $0.contains("from") }
        XCTAssertEqual(previous, [], "No previous wallet value showed: \(shown.items)")
    }
}

// MARK: - Digest Auth

final class HTTPDigestTests: XCTestCase {

    // RFC 2617 section 3.5 worked example.
    private let rfcChallenge = "Digest realm=\"testrealm@host.com\", qop=\"auth,auth-int\", "
        + "nonce=\"dcd98b7102dd2f0e8b11d0f600bfb0c093\", opaque=\"5ccc069c403ebaf9f0171e9517f40e41\""

    private func response(in header: String) -> String? {
        HTTPDigest.parameters(of: header)?["response"]
    }

    func testRFC2617Example() throws {
        let header = try XCTUnwrap(HTTPDigest.authorization(
            challenge: rfcChallenge, method: "GET", uri: "/dir/index.html",
            credentials: NodeCredentials(login: "Mufasa", password: "Circle Of Life"),
            cnonce: "0a4f113b", nonceCount: 1
        ))

        XCTAssertTrue(header.hasPrefix("Digest username=\"Mufasa\""))
        for part in ["response=\"6629fae49393a05397450978507c4ef1\"", "realm=\"testrealm@host.com\"",
                     "nonce=\"dcd98b7102dd2f0e8b11d0f600bfb0c093\"", "uri=\"/dir/index.html\"", "qop=auth",
                     "nc=00000001", "cnonce=\"0a4f113b\"", "opaque=\"5ccc069c403ebaf9f0171e9517f40e41\"",
                     "algorithm=MD5"] {
            XCTAssertTrue(header.contains(part), part)
        }
    }

    func testMonerodChallenge() throws {
        // The shape epee sends for --rpc-login.
        let challenge = "Digest qop=\"auth\",algorithm=MD5,realm=\"monero-rpc\",nonce=\"AbCd\",stale=false"
        let parameters = try XCTUnwrap(HTTPDigest.parameters(of: challenge))
        XCTAssertEqual(parameters, ["qop": "auth", "algorithm": "MD5", "realm": "monero-rpc", "nonce": "AbCd", "stale": "false"])

        let header = try XCTUnwrap(HTTPDigest.authorization(
            challenge: challenge, method: "GET", uri: "/get_info",
            credentials: NodeCredentials(login: "u", password: "p"), cnonce: "c"
        ))
        XCTAssertTrue(header.contains("realm=\"monero-rpc\""))
        XCTAssertTrue(header.contains("uri=\"/get_info\""))
    }

    func testMD5SessAndNoQopGiveOtherResponses() throws {
        let credentials = NodeCredentials(login: "u", password: "p")
        let plain = try XCTUnwrap(HTTPDigest.authorization(challenge: rfcChallenge, method: "GET", uri: "/x",
                                                           credentials: credentials, cnonce: "c"))
        let sess = try XCTUnwrap(HTTPDigest.authorization(
            challenge: rfcChallenge.replacingOccurrences(of: "Digest ", with: "Digest algorithm=MD5-sess, "),
            method: "GET", uri: "/x", credentials: credentials, cnonce: "c"))
        let noQop = try XCTUnwrap(HTTPDigest.authorization(challenge: "Digest realm=\"r\", nonce=\"n\"", method: "GET",
                                                           uri: "/x", credentials: credentials, cnonce: "c"))

        let responses = [plain, sess, noQop].compactMap(response(in:))
        XCTAssertEqual(responses.count, 3)
        XCTAssertEqual(Set(responses).count, 3)
        XCTAssertTrue(sess.contains("algorithm=MD5-sess"))
        XCTAssertFalse(noQop.contains("qop="))
        XCTAssertFalse(noQop.contains("cnonce="))
    }

    func testUnsupportedChallengesGiveNil() {
        let credentials = NodeCredentials(login: "u", password: "p")
        for challenge in ["Basic realm=\"x\"",
                          "Digest realm=\"x\"",
                          "Digest realm=\"x\", nonce=\"n\", qop=\"auth-int\"",
                          "Digest realm=\"x\", nonce=\"n\", algorithm=SHA-256"] {
            XCTAssertNil(HTTPDigest.authorization(challenge: challenge, method: "GET", uri: "/", credentials: credentials),
                         challenge)
        }
    }

    func testQuotesInValuesAreEscaped() throws {
        let header = try XCTUnwrap(HTTPDigest.authorization(
            challenge: "Digest realm=\"r\\\"q\", nonce=\"n\"", method: "GET", uri: "/",
            credentials: NodeCredentials(login: "a\"b", password: "p")
        ))
        XCTAssertTrue(header.contains("username=\"a\\\"b\""))
        XCTAssertTrue(header.contains("realm=\"r\\\"q\""))
        XCTAssertEqual(HTTPDigest.parameters(of: header)?["username"], "a\"b")
    }
}

// MARK: - Login Check

/// A TCP server on the loopback interface. `reply` reads a session's input,
/// removes what it used and returns the bytes to send: nil waits for more
/// input, and empty data closes the connection.
private final class LoopbackServer: @unchecked Sendable {
    final class Session {
        var input = Data()
        var state: [String: String] = [:]
    }

    private let listener: NWListener
    private let queue = DispatchQueue(label: "one.monero.tests.loopback")
    private let reply: (Session) -> Data?
    private var sessions: [(connection: NWConnection, session: Session)] = []

    init(reply: @escaping (Session) -> Data?) throws {
        let parameters = NWParameters.tcp
        parameters.requiredInterfaceType = .loopback
        listener = try NWListener(using: parameters)
        self.reply = reply
    }

    var port: UInt16 { listener.port?.rawValue ?? 0 }
    var connectionCount: Int { queue.sync { sessions.count } }
    var states: [[String: String]] { queue.sync { sessions.map(\.session.state) } }

    private var started: CheckedContinuation<Void, Never>?

    func start() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            started = continuation
            listener.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                switch state {
                case .ready, .failed, .cancelled:
                    self.started?.resume()
                    self.started = nil
                default:
                    break
                }
            }
            listener.newConnectionHandler = { [weak self] connection in
                guard let self else { return }
                let session = Session()
                self.sessions.append((connection, session))
                connection.start(queue: self.queue)
                self.read(connection, session)
            }
            listener.start(queue: queue)
        }
    }

    private func read(_ connection: NWConnection, _ session: Session) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let data {
                session.input.append(data)
            }
            while let out = self.reply(session) {
                if out.isEmpty {
                    connection.cancel()
                    return
                }
                connection.send(content: out, completion: .idempotent)
            }
            if isComplete || error != nil {
                connection.cancel()
            } else {
                self.read(connection, session)
            }
        }
    }

    func stop() {
        queue.sync {
            listener.cancel()
            sessions.forEach { $0.connection.cancel() }
        }
    }
}

final class NodeLoginProbeTests: XCTestCase {

    private var servers: [LoopbackServer] = []

    override func tearDown() async throws {
        servers.forEach { $0.stop() }
        servers = []
    }

    private func start(_ reply: @escaping (LoopbackServer.Session) -> Data?) async throws -> LoopbackServer {
        let server = try LoopbackServer(reply: reply)
        servers.append(server)
        await server.start()
        XCTAssertNotEqual(server.port, 0)
        return server
    }

    private static func md5(_ text: String) -> String {
        Insecure.MD5.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private static func httpReply(_ status: String, headers: [String] = [], body: String) -> Data {
        let lines = ["HTTP/1.1 \(status)", "Content-Length: \(Data(body.utf8).count)"] + headers
        return Data((lines.joined(separator: "\r\n") + "\r\n\r\n" + body).utf8)
    }

    /// A node that asks for a login the way monerod's --rpc-login does. Each
    /// connection has its own nonce, so only an answer on the connection
    /// that got the challenge logs in, and the connection stays open after
    /// a 401.
    private static func monerod(login: String?, password: String?) -> (LoopbackServer.Session) -> Data? {
        { session in
            guard let headEnd = session.input.range(of: Data("\r\n\r\n".utf8)) else { return nil }
            let head = String(decoding: session.input[..<headEnd.lowerBound], as: UTF8.self)
            session.input.removeSubrange(..<headEnd.upperBound)
            session.state["requests", default: ""] += "x"

            let ok = httpReply("200 Ok", headers: ["Content-Type: application/json"], body: "{\"status\":\"OK\"}")
            guard let login, let password else { return ok }

            let nonce = session.state["nonce"] ?? UUID().uuidString
            session.state["nonce"] = nonce
            let answer = head.components(separatedBy: "\r\n").dropFirst()
                .first { $0.lowercased().hasPrefix("authorization:") }
                .flatMap { HTTPDigest.parameters(of: String($0.dropFirst("authorization:".count))) }
            if let answer, answer["nonce"] == nonce, answer["username"] == login,
               let uri = answer["uri"], let nc = answer["nc"], let cnonce = answer["cnonce"], answer["qop"] == "auth" {
                let ha1 = md5("\(login):monero-rpc:\(password)")
                let ha2 = md5("GET:\(uri)")
                if answer["response"] == md5("\(ha1):\(nonce):\(nc):\(cnonce):auth:\(ha2)") {
                    return ok
                }
            }
            let stale = answer != nil && answer?["nonce"] != nonce
            let body = "<html><head><title>Unauthorized Access</title></head><body><h1>401 Unauthorized</h1></body></html>"
            return httpReply("401 Unauthorized", headers: [
                "Server: Epee-based",
                "Content-Type: text/html",
                "WWW-authenticate: Digest qop=\"auth\",algorithm=MD5,realm=\"monero-rpc\",nonce=\"\(nonce)\",stale=\(stale)",
                "WWW-authenticate: Digest qop=\"auth\",algorithm=MD5-sess,realm=\"monero-rpc\",nonce=\"\(nonce)\",stale=\(stale)",
            ], body: body)
        }
    }

    private func check(_ server: LoopbackServer, _ credentials: NodeCredentials, proxy: String = "") async -> NodeLoginCheck {
        await NodeLoginProbe.check(url: "http://localhost:\(server.port)", credentials: credentials, proxy: proxy, timeout: 5)
    }

    func testRightLoginIsAcceptedOnOneConnection() async throws {
        let node = try await start(Self.monerod(login: "kc", password: "right"))

        let result = await check(node, NodeCredentials(login: "kc", password: "right"))

        XCTAssertEqual(result, .accepted)
        XCTAssertEqual(node.connectionCount, 1, "The answer to the challenge goes on the same connection")
        XCTAssertEqual(node.states.first?["requests"], "xx")
    }

    /// A 401 whose Content-Length does not fit made the check add past
    /// Int.max and trap. Such a reply is no answer.
    func testA401WithAContentLengthOutOfRangeIsInconclusive() async throws {
        for length in ["\(Int.max)", "1000000"] {
            let node = try await start { session in
                guard session.input.range(of: Data("\r\n\r\n".utf8)) != nil else { return nil }
                session.input.removeAll()
                let lines = ["HTTP/1.1 401 Unauthorized", "Content-Length: \(length)",
                             "WWW-authenticate: Digest qop=\"auth\",algorithm=MD5,realm=\"monero-rpc\",nonce=\"n1\",stale=false"]
                return Data((lines.joined(separator: "\r\n") + "\r\n\r\n").utf8)
            }
            let started = Date()
            let result = await check(node, NodeCredentials(login: "kc", password: "right"))
            XCTAssertEqual(result, .inconclusive, length)
            XCTAssertLessThan(Date().timeIntervalSince(started), 3, "The check ends at the reply, not at its time limit: \(length)")
        }
    }

    func testWrongPasswordIsRejected() async throws {
        let node = try await start(Self.monerod(login: "kc", password: "right"))

        let result = await check(node, NodeCredentials(login: "kc", password: "wrong"))

        XCTAssertEqual(result, .rejected)
    }

    func testNoLoginOnALoginNodeIsRejected() async throws {
        let node = try await start(Self.monerod(login: "kc", password: "right"))

        let result = await check(node, .none)

        XCTAssertEqual(result, .rejected)
        XCTAssertEqual(node.states.first?["requests"], "x", "With no login there is nothing to answer")
    }

    func testNodeWithoutLoginIsAccepted() async throws {
        let node = try await start(Self.monerod(login: nil, password: nil))

        let result = await check(node, NodeCredentials(login: "kc", password: "any"))

        XCTAssertEqual(result, .accepted)
    }

    func testOtherRepliesAreInconclusive() async throws {
        let node = try await start { session in
            guard let headEnd = session.input.range(of: Data("\r\n\r\n".utf8)) else { return nil }
            session.input.removeSubrange(..<headEnd.upperBound)
            return Self.httpReply("403 Forbidden", body: "")
        }

        let result = await check(node, NodeCredentials(login: "kc", password: "right"))

        XCTAssertEqual(result, .inconclusive)
    }

    func testNodeThatIsDownIsInconclusive() async throws {
        let node = try await start { _ in nil }
        let url = "http://localhost:\(node.port)"
        node.stop()

        let result = await NodeLoginProbe.check(url: url, credentials: .none, proxy: "", timeout: 5)

        XCTAssertEqual(result, .inconclusive)
    }

    /// With a proxy, the check asks the proxy for the node and never
    /// connects to the node itself, even when the proxy turns it down.
    /// A SOCKS5 proxy that records the port each client asks for, then
    /// reports that it cannot reach it.
    private static func refusingSocksProxy(_ session: LoopbackServer.Session) -> Data? {
        let bytes = [UInt8](session.input)
        switch session.state["step"] {
        case nil:
            // Greeting: version, method count, methods.
            guard bytes.count >= 2, bytes.count >= 2 + Int(bytes[1]) else { return nil }
            session.input.removeAll()
            session.state["step"] = "request"
            return Data([0x05, 0x00])
        case "request":
            // Version, command, reserved, address type, address, port.
            guard bytes.count >= 5 else { return nil }
            let portStart: Int
            switch bytes[3] {
            case 0x01: portStart = 8
            case 0x03: portStart = 5 + Int(bytes[4])
            case 0x04: portStart = 20
            default: return Data()
            }
            guard bytes.count >= portStart + 2 else { return nil }
            session.state["port"] = String(Int(bytes[portStart]) << 8 | Int(bytes[portStart + 1]))
            session.input.removeAll()
            session.state["step"] = "done"
            // Reply 5: connection refused.
            return Data([0x05, 0x05, 0x00, 0x01, 0, 0, 0, 0, 0, 0])
        default:
            return nil
        }
    }

    func testCheckGoesThroughTheProxyOnly() async throws {
        let node = try await start(Self.monerod(login: "kc", password: "right"))
        let proxy = try await start(Self.refusingSocksProxy)

        let result = await check(node, NodeCredentials(login: "kc", password: "right"), proxy: "localhost:\(proxy.port)")

        XCTAssertEqual(result, .inconclusive)
        XCTAssertEqual(node.connectionCount, 0, "The check never connects to the node directly")
        let ports = proxy.states.compactMap { $0["port"] }
        XCTAssertFalse(ports.isEmpty, "The check asked the proxy for the node")
        XCTAssertEqual(Set(ports), [String(node.port)])
    }

    /// Clears the node settings a NodeManager reads and writes, and puts them
    /// back after the test. Auto-select stays off, so no test switches nodes.
    private func isolateNodeSettings() {
        let saved = SavedNodeSettings()
        let savedLive = TorNetwork.liveProxy
        addTeardownBlock {
            saved.restore()
            TorNetwork.setLiveProxy(savedLive)
        }
        ["customNodes", "selectedNodeURL", "isTestnet", "torEnabled"].forEach {
            UserDefaults.standard.removeObject(forKey: $0)
        }
        TorNetwork.setLiveProxy(nil)
        UserDefaults.standard.set(false, forKey: "autoSelectNode")
    }

    /// The row check uses the wallet's proxy, built-in tor's SOCKS port,
    /// and never connects around it.
    @MainActor
    func testNodeRowCheckGoesThroughTheWalletProxy() async throws {
        isolateNodeSettings()
        let node = try await start(Self.monerod(login: "kc", password: "right"))
        let proxy = try await start(Self.refusingSocksProxy)
        let url = "http://localhost:\(node.port)"
        let fake = FakeNodeKeychain()
        let manager = NodeManager(keychain: fake.keychain)
        manager.addCustomNode(name: "Lab", url: url, login: "kc", password: "wrong")

        // With no proxy set, the check asks the node, which turns the login down.
        let rejectedDirectly = await manager.loginRejected(at: url, timeout: 5)
        XCTAssertTrue(rejectedDirectly)
        XCTAssertEqual(node.connectionCount, 1)

        UserDefaults.standard.set(true, forKey: TorNetwork.enabledKey)
        TorNetwork.setLiveProxy(TorNetwork.parseProxy("localhost:\(proxy.port)"))
        XCTAssertEqual(NodeManager.walletProxy, "localhost:\(proxy.port)")

        let rejectedThroughProxy = await manager.loginRejected(at: url, timeout: 5)

        XCTAssertFalse(rejectedThroughProxy, "The proxy cannot reach the node, so the check has no answer")
        XCTAssertEqual(node.connectionCount, 1, "The check never connects around the proxy")
        XCTAssertEqual(Set(proxy.states.compactMap { $0["port"] }), [String(node.port)])
    }

    /// With Tor on and tor not ready, the row check connects nowhere: no
    /// direct connection while tor bootstraps.
    @MainActor
    func testNodeRowCheckWaitsForTor() async throws {
        isolateNodeSettings()
        let node = try await start(Self.monerod(login: "kc", password: "right"))
        let url = "http://localhost:\(node.port)"
        let manager = NodeManager(keychain: FakeNodeKeychain().keychain)
        manager.addCustomNode(name: "Lab", url: url, login: "kc", password: "wrong")

        UserDefaults.standard.set(true, forKey: TorNetwork.enabledKey)
        XCTAssertEqual(NodeManager.walletProxy, TorNetwork.notReadyProxyText)

        let rejected = await manager.loginRejected(at: url, timeout: 5)
        XCTAssertFalse(rejected, "No answer before tor is ready")
        XCTAssertEqual(node.connectionCount, 0, "Nothing connects directly")
    }

    @MainActor
    func testNodeRowCheckSkipsBuiltInNodes() async throws {
        isolateNodeSettings()
        let manager = NodeManager(keychain: FakeNodeKeychain().keychain)

        for builtIn in NodeManager.defaultNodes {
            let rejected = await manager.loginRejected(at: builtIn.url, timeout: 5)
            XCTAssertFalse(rejected, builtIn.url)
        }
    }

    /// Network.framework connects to some local addresses directly even with
    /// a proxy set, so with a proxy the check skips a node at such an address.
    func testWithAProxyTheCheckSkipsANodeAtALocalAddress() async throws {
        let node = try await start(Self.monerod(login: "kc", password: "right"))
        let proxy = try await start(Self.refusingSocksProxy)
        let url = "http://127.0.0.1:\(node.port)"
        let wrong = NodeCredentials(login: "kc", password: "wrong")

        let direct = await NodeLoginProbe.check(url: url, credentials: wrong, proxy: "", timeout: 5)
        XCTAssertEqual(direct, .rejected, "With no proxy the check asks the node")
        XCTAssertEqual(node.connectionCount, 1)

        let skipped = await NodeLoginProbe.check(url: url, credentials: wrong, proxy: "localhost:\(proxy.port)", timeout: 5)

        XCTAssertEqual(skipped, .inconclusive)
        XCTAssertEqual(node.connectionCount, 1, "The check never connects around the proxy")
        XCTAssertEqual(proxy.connectionCount, 0, "The check is skipped")
    }

    func testWithAProxyTheCheckSkipsIPv6Loopback() async throws {
        try await assertSkippedWithAProxy(host: "[::1]")
    }

    func testWithAProxyTheCheckSkipsAnIPv4MappedLoopback() async throws {
        try await assertSkippedWithAProxy(host: "[::ffff:127.0.0.1]")
    }

    /// With no proxy the check reaches the node at `host`. With a proxy it
    /// has no answer, and it connects to neither the node nor the proxy.
    private func assertSkippedWithAProxy(host: String, line: UInt = #line) async throws {
        let node = try await start(Self.monerod(login: "kc", password: "right"))
        let proxy = try await start(Self.refusingSocksProxy)
        let url = "http://\(host):\(node.port)"
        let wrong = NodeCredentials(login: "kc", password: "wrong")

        let direct = await NodeLoginProbe.check(url: url, credentials: wrong, proxy: "", timeout: 5)
        XCTAssertEqual(direct, .rejected, "With no proxy the check asks the node", line: line)

        let skipped = await NodeLoginProbe.check(url: url, credentials: wrong, proxy: "localhost:\(proxy.port)", timeout: 5)

        XCTAssertEqual(skipped, .inconclusive, line: line)
        XCTAssertEqual(node.connectionCount, 1, "The check never connects around the proxy", line: line)
        XCTAssertEqual(proxy.connectionCount, 0, "The check is skipped", line: line)
    }

    func testWithAProxyTheCheckAsksTheProxyForAPublicAddress() async throws {
        let proxy = try await start(Self.refusingSocksProxy)

        // A documentation address (RFC 5737): the proxy turns it down.
        let result = await NodeLoginProbe.check(url: "http://192.0.2.1:18089", credentials: .none,
                                                proxy: "localhost:\(proxy.port)", timeout: 5)

        XCTAssertEqual(result, .inconclusive)
        XCTAssertEqual(proxy.states.compactMap { $0["port"] }, ["18089"], "The check asked the proxy for the node")
    }

    func testAddressesOutsidePublicUnicast() {
        let outside = [
            // 0/8, 10/8, 100.64/10, 127/8, 169.254/16, 172.16/12, 192.168/16, 224/4.
            "0.0.0.0", "0.255.255.255", "10.0.0.1", "10.255.255.255", "100.64.0.0", "100.127.255.255",
            "127.0.0.1", "127.255.255.254", "169.254.0.1", "169.254.255.255", "172.16.0.1", "172.31.255.255",
            "192.168.0.1", "192.168.255.255", "224.0.0.1", "239.255.255.255",
            // Spellings the connection reads as 127.0.0.1.
            "127.1", "2130706433", "0x7f000001", "0127.0.0.1", "::ffff:127.0.0.1", "::ffff:7f00:1",
            // ::, ::1, fe80::/10, fc00::/7, ff00::/8.
            "::", "::1", "fe80::1", "fe80::1%lo0", "febf:ffff::1", "fc00::1", "fdff::1", "ff02::1",
        ]
        let publicOrName = [
            // The addresses next to each range, and documentation addresses.
            "1.0.0.0", "9.255.255.255", "11.0.0.0", "100.63.255.255", "100.128.0.0", "126.255.255.255",
            "128.0.0.0", "169.253.255.255", "169.255.0.0", "172.15.255.255", "172.32.0.0", "192.167.255.255",
            "192.169.0.0", "223.255.255.255", "192.0.2.1", "198.51.100.1", "203.0.113.1",
            "2001:db8::1", "fe7f::1", "fbff::1", "::ffff:192.0.2.1",
            // Names go through the proxy.
            "localhost", "node.monero.one", "127.0.0.1.", "exampleonionnodeforthetest.onion", "999.1.1.1",
        ]

        for host in outside {
            XCTAssertTrue(NodeLoginProbe.isNonPublicAddress(host), host)
        }
        for host in publicOrName {
            XCTAssertFalse(NodeLoginProbe.isNonPublicAddress(host), host)
        }
    }

    func testProxyThatIsNotHostAndPortIsInconclusive() async {
        let result = await NodeLoginProbe.check(url: "http://localhost:18081", credentials: .none, proxy: "localhost", timeout: 5)

        XCTAssertEqual(result, .inconclusive)
    }

    func testOnionNodeWithoutProxyIsInconclusive() async {
        let result = await NodeLoginProbe.check(url: "http://exampleonionnodeforthetest.onion:18089", credentials: .none,
                                                proxy: "", timeout: 5)

        XCTAssertEqual(result, .inconclusive)
    }
}
