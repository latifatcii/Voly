import AppKit
import Foundation
import VolyHost

@MainActor
final class MenuBarController: NSObject, NSMenuDelegate {
    private let statusItem: NSStatusItem
    private let menu = NSMenu()
    private let showHideItem = NSMenuItem(title: "Show Inspector", action: nil, keyEquivalent: "")
    private let relaunchItem = NSMenuItem(title: "Relaunch Running App with Voly…", action: nil, keyEquivalent: "")
    private let integrationItem = NSMenuItem(title: "Runtime Integration", action: nil, keyEquivalent: "")
    private let integrationMenu = NSMenu()
    private let agentsItem = NSMenuItem(title: "AI Agents", action: nil, keyEquivalent: "")
    private let agentsMenu = NSMenu()
    private let updateItem = NSMenuItem(title: "Check for Updates…", action: nil, keyEquivalent: "")
    private let automaticUpdatesItem = NSMenuItem(
        title: "Check for Updates Automatically", action: nil, keyEquivalent: "")

    var onToggle: () -> Void
    var onQuit: () -> Void
    var onAbout: () -> Void
    var onRelaunchRunningApp: () -> Void
    /// Booted simulators, read each time the submenu opens.
    var simulatorsProvider: () -> [VolySimulatorManager.Simulator] = { [] }
    var onSetIntegration: (_ udid: String, _ enabled: Bool) -> Void = { _, _ in }
    /// Whether every booted simulator is integrated automatically.
    var integratesAllSimulatorsProvider: () -> Bool = { true }
    var onSetIntegratesAllSimulators: (Bool) -> Void = { _ in }
    /// What AI agents may do through Voly (MCP), read each time the submenu opens.
    var agentAccess: MCPService?
    /// Checking for and installing newer releases; its menu items follow it.
    var updates: UpdateController? {
        didSet {
            updates?.onChange = { [weak self] in self?.refreshUpdateItems() }
            refreshUpdateItems()
        }
    }

    var isInspectorVisible: Bool = false {
        didSet { showHideItem.title = isInspectorVisible ? "Hide Inspector" : "Show Inspector" }
    }

    init(
        onToggle: @escaping () -> Void,
        onQuit: @escaping () -> Void,
        onAbout: @escaping () -> Void,
        onRelaunchRunningApp: @escaping () -> Void
    ) {
        self.statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        self.onToggle = onToggle
        self.onQuit = onQuit
        self.onAbout = onAbout
        self.onRelaunchRunningApp = onRelaunchRunningApp
        super.init()

        if let button = statusItem.button {
            button.image = NSImage(
                systemSymbolName: "viewfinder.rectangular",
                accessibilityDescription: "Voly"
            )
            button.image?.isTemplate = true
        }
        // Assigning the menu to the status item makes any click (left or right)
        // open the dropdown. Show/hide moves to the "Show Inspector" menu item
        // and the ⌃⌥⌘V global hotkey — standard macOS menu-bar app UX.
        statusItem.menu = menu

        showHideItem.target = self
        showHideItem.action = #selector(showHideSelected)
        // Shown as a hint; the working shortcut is the Simulator-scoped
        // hotkey (and ⌃⌥⌘V everywhere).
        showHideItem.keyEquivalent = "e"
        showHideItem.keyEquivalentModifierMask = [.command]
        menu.addItem(showHideItem)

        menu.addItem(.separator())

        // One entry per booted simulator; rebuilt whenever it opens.
        integrationMenu.delegate = self
        integrationItem.submenu = integrationMenu
        menu.addItem(integrationItem)

        relaunchItem.target = self
        relaunchItem.action = #selector(relaunchRunningAppSelected)
        relaunchItem.keyEquivalent = "r"
        relaunchItem.keyEquivalentModifierMask = [.command, .option]
        menu.addItem(relaunchItem)

        agentsMenu.delegate = self
        agentsItem.submenu = agentsMenu
        menu.addItem(agentsItem)

        menu.addItem(.separator())

        let aboutItem = NSMenuItem(title: "About Voly", action: #selector(aboutSelected), keyEquivalent: "")
        aboutItem.target = self
        menu.addItem(aboutItem)

        updateItem.target = self
        updateItem.action = #selector(updateSelected)
        menu.addItem(updateItem)
        automaticUpdatesItem.target = self
        automaticUpdatesItem.action = #selector(automaticUpdatesSelected(_:))
        automaticUpdatesItem.toolTip = "Ask GitHub once a day whether a newer Voly has been released. Nothing is installed without asking."
        menu.addItem(automaticUpdatesItem)

        menu.addItem(.separator())

        let quitItem = NSMenuItem(title: "Quit Voly", action: #selector(quitSelected), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)
    }

    // MARK: - NSMenuDelegate

    func menuNeedsUpdate(_ menu: NSMenu) {
        if menu === agentsMenu {
            rebuildAgentsMenu()
            return
        }
        guard menu === integrationMenu else { return }
        menu.removeAllItems()
        let allItem = NSMenuItem(
            title: "All Booted Simulators",
            action: #selector(allSimulatorsSelected(_:)),
            keyEquivalent: ""
        )
        allItem.target = self
        allItem.state = integratesAllSimulatorsProvider() ? .on : .off
        allItem.toolTip = "Load the Voly agent into apps launched in any booted simulator. Uncheck a simulator below to leave it alone."
        menu.addItem(allItem)
        menu.addItem(.separator())

        let simulators = simulatorsProvider()
        guard !simulators.isEmpty else {
            let empty = NSMenuItem(title: "No booted simulators", action: nil, keyEquivalent: "")
            empty.isEnabled = false
            menu.addItem(empty)
            return
        }
        for simulator in simulators {
            let item = NSMenuItem(
                title: "\(simulator.device.name) — \(simulator.runtimeName)",
                action: #selector(integrationSelected(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.representedObject = simulator.id
            item.state = simulator.integration.isActive ? .on : .off
            item.isEnabled = !simulator.isBusy
            if case .unsupported(let reason, _) = simulator.integration {
                item.toolTip = "Not supported on this runtime: \(reason)"
            } else {
                item.toolTip = "Load the Voly agent into apps launched in this simulator, without relaunching them. Applies to apps started after it is turned on."
            }
            menu.addItem(item)
        }
    }

    // MARK: - AI agents

    private struct PermissionChoice {
        let permission: MCPPermission
        let mode: MCPPermissionMode
    }

    @objc private func permissionSelected(_ sender: NSMenuItem) {
        guard let choice = sender.representedObject as? PermissionChoice else { return }
        agentAccess?.setMode(choice.mode, for: choice.permission)
    }

    private func permissionItem(_ permission: MCPPermission, access: MCPService) -> NSMenuItem {
        let current = access.mode(for: permission)
        let item = NSMenuItem(title: permission.title, action: nil, keyEquivalent: "")
        item.toolTip = permission.help
        let inactive = permission != .inspect && !access.isEnabled
        let summary = inactive ? "Inactive · \(current.title)" : current.title
        if #available(macOS 14.4, *) {
            item.subtitle = summary
        } else {
            item.title += " · \(summary)"
        }

        let choices = NSMenu(title: permission.title)
        for mode in MCPPermissionMode.allCases {
            let option = NSMenuItem(title: mode.title, action: #selector(permissionSelected(_:)), keyEquivalent: "")
            option.target = self
            option.representedObject = PermissionChoice(permission: permission, mode: mode)
            option.state = mode == current ? .on : .off
            choices.addItem(option)
        }
        item.submenu = choices
        return item
    }

    private func rebuildAgentsMenu() {
        agentsMenu.removeAllItems()
        guard let access = agentAccess else { return }

        agentsMenu.addItem(permissionItem(.inspect, access: access))
        agentsMenu.addItem(permissionItem(.edit, access: access))
        let temporary = NSMenuItem(title: "Allow Edits for Current Process Only",
                                   action: #selector(temporaryChanges(_:)), keyEquivalent: "")
        temporary.state = access.temporaryWriteTarget == nil ? .off : .on
        temporary.isEnabled = access.isEnabled && !access.allowsChanges && (access.activeTarget != nil || temporary.state == .on)
        temporary.target = temporary.isEnabled ? self : nil
        agentsMenu.addItem(temporary)
        agentsMenu.addItem(permissionItem(.preferences, access: access))
        let scopes = NSMenu()
        for permission in MCPPermission.diagnostics {
            scopes.addItem(permissionItem(permission, access: access))
        }
        let permissions = NSMenuItem(title: "Diagnostics", action: nil, keyEquivalent: "")
        permissions.submenu = scopes
        agentsMenu.addItem(permissions)

        agentsMenu.addItem(.separator())
        for (title, text) in [
            ("Copy Setup Command for Claude Code", MCPRelay.claudeCodeSetupCommand),
            ("Copy Setup Command for Codex", MCPRelay.codexSetupCommand),
            ("Copy Configuration for Other Agents", MCPRelay.genericConfiguration),
        ] {
            let item = NSMenuItem(title: title, action: #selector(copyAgentSetupSelected(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = text
            item.toolTip = text
            agentsMenu.addItem(item)
        }

        agentsMenu.addItem(.separator())
        let status = NSMenuItem(title: Self.describe(access), action: nil, keyEquivalent: "")
        status.isEnabled = false
        agentsMenu.addItem(status)
    }

    private static func describe(_ access: MCPService) -> String {
        if let error = access.listenError { return "Not available: \(error)" }
        guard let last = access.lastToolCall else { return "No agent has asked for anything yet" }
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .short
        let when = Date().timeIntervalSince(last.date) < 5
            ? "just now"
            : formatter.localizedString(for: last.date, relativeTo: Date())
        let count = access.toolCallCount
        return "Last request: \(last.name), \(when) (\(count) so far)"
    }

    @objc private func temporaryChanges(_ sender: NSMenuItem) {
        guard let access = agentAccess, access.isEnabled, !access.allowsChanges else { return }
        access.temporaryWriteTarget = sender.state == .on ? nil : access.activeTarget
    }

    @objc private func copyAgentSetupSelected(_ sender: NSMenuItem) {
        guard let text = sender.representedObject as? String else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    @objc private func integrationSelected(_ sender: NSMenuItem) {
        guard let udid = sender.representedObject as? String else { return }
        onSetIntegration(udid, sender.state != .on)
    }

    @objc private func allSimulatorsSelected(_ sender: NSMenuItem) {
        onSetIntegratesAllSimulators(sender.state != .on)
    }

    // MARK: - Updates

    private func refreshUpdateItems() {
        updateItem.title = updates?.menuTitle ?? "Check for Updates…"
        automaticUpdatesItem.state = updates?.automaticChecks == true ? .on : .off
    }

    @objc private func updateSelected() { updates?.checkOrInstallSelected() }

    @objc private func automaticUpdatesSelected(_ sender: NSMenuItem) {
        updates?.automaticChecks = sender.state != .on
        refreshUpdateItems()
    }

    @objc private func showHideSelected() { onToggle() }
    @objc private func aboutSelected() { onAbout() }
    @objc private func quitSelected() { onQuit() }
    @objc private func relaunchRunningAppSelected() { onRelaunchRunningApp() }
}
