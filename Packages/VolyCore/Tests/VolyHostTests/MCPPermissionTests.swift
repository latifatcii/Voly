import XCTest
@testable import VolyHost

final class MCPPermissionTests: XCTestCase {
    private func freshSuite() -> String {
        let name = "voly-mcp-permission-tests-\(UUID().uuidString)"
        addTeardownBlock { UserDefaults(suiteName: name)?.removePersistentDomain(forName: name) }
        return name
    }

    private func launch(_ suite: String) -> MCPPermissionStore {
        MCPPermissionStore(defaults: UserDefaults(suiteName: suite)!)
    }

    func test_fresh_install_allows_only_inspection() {
        let store = launch(freshSuite())
        XCTAssertEqual(Set(store.modes.keys), [
            .inspect, .edit, .preferences, .network, .curl, .details, .filters, .simulation, .device, .performance, .console, .reports
        ])
        for permission in MCPPermission.allCases {
            XCTAssertEqual(store.mode(for: permission), permission == .inspect ? .always : .never)
            XCTAssertEqual(store.allows(permission), permission == .inspect)
        }
    }

    func test_upgrade_honors_legacy_switches_without_enabling_diagnostics() {
        let suite = freshSuite()
        let defaults = UserDefaults(suiteName: suite)!
        defaults.set(false, forKey: "voly.mcp.enabled")
        defaults.set(true, forKey: "voly.mcp.allowChanges")
        defaults.set(true, forKey: "voly.mcp.preferenceValues")

        let store = launch(suite)
        XCTAssertEqual(store.mode(for: .inspect), .never)
        XCTAssertEqual(store.mode(for: .edit), .always)
        XCTAssertEqual(store.mode(for: .preferences), .always)
        XCTAssertFalse(MCPPermission.allCases.contains(where: store.allows))
        store.setMode(.always, for: .inspect)
        XCTAssertTrue(store.allows(.edit))
        XCTAssertTrue(store.allows(.preferences))
        XCTAssertTrue(MCPPermission.diagnostics.allSatisfy { store.mode(for: $0) == .never })

        store.setMode(.never, for: .edit)
        store.setMode(.untilQuit, for: .preferences)
        XCTAssertTrue(defaults.bool(forKey: "voly.mcp.enabled"))
        XCTAssertFalse(defaults.bool(forKey: "voly.mcp.allowChanges"))
        XCTAssertFalse(defaults.bool(forKey: "voly.mcp.preferenceValues"))
    }

    func test_each_grant_survives_relaunch_only_when_always_is_selected() {
        for permission in MCPPermission.allCases {
            let suite = freshSuite()
            let store = launch(suite)
            store.setMode(.always, for: permission)
            let relaunched = launch(suite)
            XCTAssertEqual(relaunched.mode(for: permission), .always, permission.rawValue)
            XCTAssertTrue(relaunched.allows(permission), permission.rawValue)

            // Downgrading an existing grant must invalidate its saved value immediately.
            relaunched.setMode(.untilQuit, for: permission)
            XCTAssertEqual(relaunched.mode(for: permission), .untilQuit, permission.rawValue)
            XCTAssertTrue(relaunched.allows(permission), permission.rawValue)
            XCTAssertEqual(launch(suite).mode(for: permission), .never, permission.rawValue)

            relaunched.setMode(.never, for: permission)
            XCTAssertFalse(relaunched.allows(permission), permission.rawValue)
            relaunched.setMode(.always, for: permission)
            relaunched.setMode(.never, for: permission)
            XCTAssertFalse(launch(suite).allows(permission), permission.rawValue)
        }
    }

    func test_mixed_diagnostic_choices_are_independent_and_scoped_to_one_suite() {
        let suite = freshSuite()
        let store = launch(suite)
        store.setMode(.always, for: .network)
        store.setMode(.untilQuit, for: .curl)
        store.setMode(.always, for: .device)
        store.setMode(.never, for: .network)
        XCTAssertEqual(store.modes[.curl], .untilQuit)
        XCTAssertEqual(store.modes[.simulation], .never)
        XCTAssertEqual(store.modes[.edit], .never)
        XCTAssertTrue(UserDefaults(suiteName: suite)!.bool(forKey: "voly.mcp.diagnostics.device"))

        let relaunched = launch(suite)
        XCTAssertEqual(MCPPermission.diagnostics.filter { relaunched.allows($0) }, [.device])
        XCTAssertFalse(launch(freshSuite()).allows(.device))
    }

    func test_scripted_session_grants_leave_stored_preferences_unchanged() {
        let suite = freshSuite()
        let defaults = UserDefaults(suiteName: suite)!
        let original = launch(suite)
        original.setMode(.always, for: .network)
        original.setMode(.never, for: .inspect)
        let saved = defaults.persistentDomain(forName: suite) as? [String: Bool]

        let scripted = MCPPermissionStore(defaults: defaults, sessionGrants: Set(MCPPermission.allCases))
        XCTAssertTrue(MCPPermission.allCases.allSatisfy { scripted.mode(for: $0) == .untilQuit })
        XCTAssertEqual(defaults.persistentDomain(forName: suite) as? [String: Bool], saved)
        XCTAssertEqual(launch(suite).modes, original.modes)
    }

    func test_disabling_inspection_clears_temporary_access_and_blocks_saved_grants() {
        let suite = freshSuite()
        let store = launch(suite)
        store.setMode(.always, for: .network)
        store.setMode(.untilQuit, for: .preferences)
        store.setMode(.untilQuit, for: .curl)
        store.temporaryWriteTarget = "app-1"
        store.setMode(.never, for: .inspect)
        XCTAssertNil(store.temporaryWriteTarget)
        XCTAssertEqual(store.mode(for: .preferences), .never)
        XCTAssertEqual(store.mode(for: .curl), .never)
        XCTAssertEqual(store.mode(for: .network), .always)
        store.setMode(.always, for: .reports)
        XCTAssertFalse(MCPPermission.allCases.contains(where: store.allows))

        let relaunched = launch(suite)
        XCTAssertFalse(MCPPermission.allCases.contains(where: relaunched.allows))
        relaunched.setMode(.untilQuit, for: .inspect)
        XCTAssertTrue(relaunched.allows(.network))
        XCTAssertTrue(relaunched.allows(.reports))
        XCTAssertFalse(relaunched.allows(.curl))
        XCTAssertFalse(launch(suite).allows(.network))
    }

    func test_current_process_override_is_ephemeral_and_revoked_by_edit_policy() {
        let suite = freshSuite()
        let store = launch(suite)
        store.temporaryWriteTarget = "app-1"
        XCTAssertNil(launch(suite).temporaryWriteTarget)
        XCTAssertFalse(store.allows(.edit))
        store.setMode(.never, for: .edit)
        XCTAssertNil(store.temporaryWriteTarget)
        store.temporaryWriteTarget = "app-2"
        store.setMode(.untilQuit, for: .edit)
        XCTAssertNil(store.temporaryWriteTarget)
        XCTAssertFalse(launch(suite).allows(.edit))
    }
}
