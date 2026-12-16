import AppKit
import Foundation
import OSLog
import Security
import VolyHost

nonisolated(unsafe) private let log = Logger(subsystem: "com.latifatci.Voly", category: "Updates")

/// Looks for a newer release of Voly on GitHub, and installs one when asked:
/// downloads the release's disk image, checks it, puts the app in it in
/// place of this copy and opens that.
///
/// A check sends GitHub nothing but the request for the latest release. It
/// happens when the user asks, and once a day by itself unless that is
/// switched off in the menu.
final class UpdateController {
    private static let owner = "latifatcii"
    private static let repository = "Voly"
    private static let automaticKey = "voly.updates.automatic"
    private static let lastCheckKey = "voly.updates.lastCheck"
    private static let skippedKey = "voly.updates.skippedVersion"
    private static let checkInterval: TimeInterval = 24 * 60 * 60

    /// A release newer than this copy, once a check has found one.
    private(set) var available: AvailableRelease? {
        didSet { onChange() }
    }
    /// The menu shows what is available.
    var onChange: () -> Void = {}

    private let currentVersion = AppVersion(
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "") ?? AppVersion("0")!
    private let defaults = UserDefaults.standard
    private var isBusy = false
    private var schedule: Task<Void, Never>?

    var automaticChecks: Bool {
        get { defaults.object(forKey: Self.automaticKey) as? Bool ?? true }
        set { defaults.set(newValue, forKey: Self.automaticKey) }
    }

    var menuTitle: String {
        available.map { "Install Voly \($0.version)…" } ?? "Check for Updates…"
    }

    // MARK: Checking

    /// Starts the daily check. Not for scripted runs, nor for a build run
    /// from Xcode, which is not a copy anyone updates.
    func startAutomaticChecks() {
        #if DEBUG
        return
        #else
        schedule?.cancel()
        schedule = Task { [weak self] in
            // Let launch settle; nobody is waiting for this.
            try? await Task.sleep(for: .seconds(20))
            while !Task.isCancelled {
                guard let self else { return }
                if self.automaticChecks, self.isCheckDue { await self.check(manual: false) }
                try? await Task.sleep(for: .seconds(60 * 60))
            }
        }
        #endif
    }

    private var isCheckDue: Bool {
        guard let last = defaults.object(forKey: Self.lastCheckKey) as? Date else { return true }
        return Date().timeIntervalSince(last) >= Self.checkInterval || last > Date()
    }

    /// The menu item: installs what a check already found, else checks.
    func checkOrInstallSelected() {
        Task { [weak self] in
            guard let self else { return }
            if let available = self.available {
                await self.offer(available, manual: true)
            } else {
                await self.check(manual: true)
            }
        }
    }

    private func check(manual: Bool) async {
        guard !isBusy else { return }
        isBusy = true
        defer { isBusy = false }
        let release: AvailableRelease
        do {
            release = try await Self.latestRelease()
        } catch {
            log.error("check failed: \(String(describing: error), privacy: .public)")
            if manual {
                showAlert(title: "Voly could not check for updates", info: error.localizedDescription)
            }
            return
        }
        defaults.set(Date(), forKey: Self.lastCheckKey)
        log.notice("latest release is \(release.version.description, privacy: .public), this is \(self.currentVersion.description, privacy: .public)")

        guard release.version > currentVersion else {
            available = nil
            if manual {
                showAlert(
                    title: "Voly is up to date",
                    info: "Voly \(currentVersion) is the newest version.")
            }
            return
        }
        available = release
        if !manual {
            // Declined once, or something else is asking the user a question:
            // the menu still offers it.
            if defaults.string(forKey: Self.skippedKey) == release.version.description { return }
            if NSApp.modalWindow != nil { return }
        }
        isBusy = false
        await offer(release, manual: manual)
    }

    private static func latestRelease() async throws -> AvailableRelease {
        var request = URLRequest(url: ReleaseFeed.latestReleaseURL(owner: owner, repository: repository))
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.cachePolicy = .reloadIgnoringLocalCacheData
        let session = UpdateDownload.session()
        defer { session.finishTasksAndInvalidate() }
        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if status == 403 || status == 429 { throw UpdateNetworkError.rateLimited }
        guard status == 200 else { throw UpdateNetworkError.status(status) }
        return try ReleaseFeed.release(fromLatestReleaseJSON: data)
    }

    // MARK: Offering

    private func offer(_ release: AvailableRelease, manual: Bool) async {
        guard !isBusy else { return }
        let app = Bundle.main.bundleURL
        let obstacle = Self.reasonNotInstallable(release, over: app)

        let alert = NSAlert()
        alert.messageText = "Voly \(release.version) is available"
        var text = "You have \(currentVersion). "
        if let obstacle {
            text += "This copy cannot update itself. \(obstacle) You can download the new version from its release page."
        } else {
            text += "Voly will download it from GitHub, replace this copy and open the new one."
            if Self.isAdHocSigned {
                text += " macOS will ask for the Accessibility permission again, because Voly's builds are not signed with a developer certificate."
            }
        }
        alert.informativeText = text
        if let notes = Self.notesView(release.notes) { alert.accessoryView = notes }
        alert.addButton(withTitle: obstacle == nil ? "Install and Relaunch" : "Open Release Page")
        alert.addButton(withTitle: "Later")
        if !manual { alert.addButton(withTitle: "Skip This Version") }

        NSApp.activate(ignoringOtherApps: true)
        switch alert.runModal() {
        case .alertFirstButtonReturn:
            if obstacle == nil {
                await install(release, over: app)
            } else {
                NSWorkspace.shared.open(release.page)
            }
        case .alertThirdButtonReturn:
            defaults.set(release.version.description, forKey: Self.skippedKey)
        default:
            break
        }
    }

    private static func reasonNotInstallable(_ release: AvailableRelease, over app: URL) -> String? {
        #if DEBUG
        return "It is a development build."
        #else
        if release.download == nil { return "The release has no disk image." }
        return UpdateInstaller.reasonNotReplaceable(app)
        #endif
    }

    /// The release's notes, scrollable. They are Markdown: headings become
    /// bold lines and inline styling is applied, the rest is kept as written.
    private static func notesView(_ markdown: String) -> NSView? {
        let trimmed = ReleaseNotes.forUpdatingInPlace(markdown)
        guard !trimmed.isEmpty else { return nil }
        let body = NSFont.systemFont(ofSize: NSFont.smallSystemFontSize)
        let heading = NSFont.boldSystemFont(ofSize: NSFont.systemFontSize)
        let text = NSMutableAttributedString()
        for line in trimmed.components(separatedBy: .newlines) {
            let isHeading = line.hasPrefix("#")
            let content = isHeading ? String(line.drop(while: { $0 == "#" || $0 == " " })) : line
            let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
            let styled = (try? NSAttributedString(AttributedString(markdown: content, options: options)))
                ?? NSAttributedString(string: content)
            let piece = NSMutableAttributedString(attributedString: styled)
            let whole = NSRange(location: 0, length: piece.length)
            piece.addAttribute(.foregroundColor, value: NSColor.labelColor, range: whole)
            // Keep bold and code from the Markdown, at this text's size.
            piece.enumerateAttribute(.font, in: whole) { value, range, _ in
                let traits = (value as? NSFont)?.fontDescriptor.symbolicTraits ?? []
                var font = isHeading ? heading : body
                if traits.contains(.monoSpace) {
                    font = .monospacedSystemFont(ofSize: font.pointSize, weight: .regular)
                } else if traits.contains(.bold) {
                    font = .boldSystemFont(ofSize: font.pointSize)
                }
                piece.addAttribute(.font, value: font, range: range)
            }
            // Links in notes are not followed from here; the release page has them.
            piece.removeAttribute(.link, range: whole)
            text.append(piece)
            text.append(NSAttributedString(string: "\n"))
        }

        let scroll = NSTextView.scrollableTextView()
        scroll.frame = NSRect(x: 0, y: 0, width: 460, height: 220)
        scroll.borderType = .bezelBorder
        scroll.hasHorizontalScroller = false
        if let view = scroll.documentView as? NSTextView {
            view.isEditable = false
            view.isSelectable = true
            view.drawsBackground = false
            view.textContainerInset = NSSize(width: 6, height: 8)
            view.textStorage?.setAttributedString(text)
            view.scroll(.zero)
        }
        return scroll
    }

    /// Whether this copy is signed ad hoc, as release builds are. macOS ties
    /// an Accessibility grant to such a build itself, not to its author, so
    /// the grant does not carry over to the next version.
    private static let isAdHocSigned: Bool = {
        var code: SecCode?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code else { return false }
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode else { return false }
        var information: CFDictionary?
        guard SecCodeCopySigningInformation(staticCode, [], &information) == errSecSuccess,
              let flags = (information as? [String: Any])?[kSecCodeInfoFlags as String] as? UInt32
        else { return false }
        return flags & SecCodeSignatureFlags.adhoc.rawValue != 0
    }()

    // MARK: Installing

    private func install(_ release: AvailableRelease, over app: URL) async {
        guard !isBusy, let download = release.download, let identifier = Bundle.main.bundleIdentifier else { return }
        isBusy = true
        defer { isBusy = false }

        let work = FileManager.default.temporaryDirectory
            .appendingPathComponent("voly-update-\(UUID().uuidString.prefix(8))", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: work) }

        let panel = UpdateProgressPanel()
        panel.show("Downloading Voly \(release.version)…")
        defer { panel.close() }

        do {
            try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
            let image = work.appendingPathComponent("Voly.dmg")
            let transfer = UpdateDownload(to: image, expectedSize: download.size) { fraction in
                Task { @MainActor in panel.setProgress(fraction) }
            }
            let downloading = Task { try await transfer.run(from: download.url) }
            panel.onCancel = { downloading.cancel() }
            try await downloading.value

            panel.showInstalling("Installing Voly \(release.version)…")
            try await Task.detached { try UpdateInstaller.verify(downloaded: image, is: download) }.value
            try await UpdateInstaller().install(
                diskImage: image, replacing: app, bundleIdentifier: identifier, version: release.version,
                workDirectory: work)
        } catch is CancellationError {
            return
        } catch let error as URLError where error.code == .cancelled {
            return
        } catch {
            log.error("install failed: \(String(describing: error), privacy: .public)")
            panel.close()
            let alert = NSAlert()
            alert.messageText = "Voly \(release.version) could not be installed"
            alert.informativeText = "\(error.localizedDescription)\n\nThis copy of Voly is unchanged. You can download the new version from its release page."
            alert.addButton(withTitle: "Open Release Page")
            alert.addButton(withTitle: "Cancel")
            if alert.runModal() == .alertFirstButtonReturn { NSWorkspace.shared.open(release.page) }
            return
        }

        log.notice("installed \(release.version.description, privacy: .public), relaunching")
        // Quitting does not come back here to run what was deferred.
        try? FileManager.default.removeItem(at: work)
        Self.openAfterThisProcessExits(app)
        NSApp.terminate(nil)
    }

    /// Voly refuses to run twice, so the new copy is opened only once this
    /// one is gone.
    private static func openAfterThisProcessExits(_ app: URL) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = [
            "-c", "while /bin/kill -0 \"$1\" 2>/dev/null; do /bin/sleep 0.2; done; /usr/bin/open \"$2\"",
            "sh", String(ProcessInfo.processInfo.processIdentifier), app.path,
        ]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            log.error("could not schedule the relaunch: \(String(describing: error), privacy: .public)")
        }
    }

    private func showAlert(title: String, info: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = info
        alert.addButton(withTitle: "OK")
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }
}
