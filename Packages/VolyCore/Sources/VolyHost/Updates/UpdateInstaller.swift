#if os(macOS)
import CryptoKit
import Foundation
import Security

/// Replaces an installed copy of the app with the one in a downloaded disk
/// image, after checking that the download is the file the release named
/// and that what it holds is this app, at the version that was offered, with
/// an intact signature.
///
/// The app in place is only touched at the very end, by two renames that
/// are undone if the second fails, so a failure at any point leaves the
/// installed copy as it was.
public struct UpdateInstaller: Sendable {
    public enum Failure: Error, Equatable, LocalizedError {
        case sizeMismatch(expected: Int, actual: Int)
        case digestMismatch
        case diskImageUnreadable(String)
        case appMissingFromDiskImage
        case wrongApp(found: String)
        case wrongVersion(found: String, expected: String)
        case signatureInvalid(String)
        case notReplaceable(String)

        public var errorDescription: String? {
            switch self {
            case .sizeMismatch(let expected, let actual):
                "The download is \(actual) bytes, not the \(expected) the release lists."
            case .digestMismatch:
                "The download does not match the checksum the release lists."
            case .diskImageUnreadable(let detail):
                "The downloaded disk image could not be opened. \(detail)"
            case .appMissingFromDiskImage:
                "The downloaded disk image does not contain the app."
            case .wrongApp(let found):
                "The downloaded disk image holds a different app (\(found))."
            case .wrongVersion(let found, let expected):
                "The downloaded app is version \(found), not \(expected)."
            case .signatureInvalid(let detail):
                "The downloaded app's signature is not valid. \(detail)"
            case .notReplaceable(let detail):
                "The installed copy could not be replaced. \(detail)"
            }
        }
    }

    private let shell: any ShellExecutor
    /// Nil when the signature is intact, else what is wrong with it.
    private let signatureProblem: @Sendable (URL) async -> String?

    public init(shell: any ShellExecutor = SystemShellExecutor()) {
        self.shell = shell
        signatureProblem = { app in
            await Self.signatureProblem(for: app, shell: shell, requirement: Self.runningSignerRequirement)
        }
    }

    /// Read the running process, never a team ID supplied by a downloaded bundle or release.
    /// Only an explicitly ad-hoc build may accept another ad-hoc build.
    static func runningSignerRequirement() throws -> String? {
        var running: SecCode?
        var disk: SecStaticCode?
        var info: CFDictionary?
        guard SecCodeCopySelf([], &running) == errSecSuccess, let running,
              SecCodeCheckValidity(running, [], nil) == errSecSuccess,
              SecCodeCopyStaticCode(running, [], &disk) == errSecSuccess, let disk,
              SecCodeCopySigningInformation(disk, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let fields = info as? [String: Any],
              let flags = fields[kSecCodeInfoFlags as String] as? UInt32 else {
            throw Failure.signatureInvalid("Could not establish the running app's signing identity.")
        }
        if SecCodeSignatureFlags(rawValue: flags).contains(.adhoc) { return nil }
        return try developerIDRequirement(team: fields[kSecCodeInfoTeamIdentifier as String] as? String,
                                          identifier: fields[kSecCodeInfoIdentifier as String] as? String)
    }

    /// Developer ID Application policy, as documented in Apple TN3127. Bind both
    /// the signed identifier and the team, allowing certificate renewal.
    static func developerIDRequirement(team: String?, identifier: String?) throws -> String {
        guard let team, team.range(of: #"\A[A-Z0-9]{10}\z"#, options: .regularExpression) != nil,
              let identifier, identifier.range(of: #"\A[A-Za-z0-9.-]+\z"#, options: .regularExpression) != nil else {
            throw Failure.signatureInvalid("The running app lacks a valid team or signing identifier.")
        }
        return """
            anchor apple generic and identifier "\(identifier)" \
            and certificate 1[field.1.2.840.113635.100.6.2.6] \
            and certificate leaf[field.1.2.840.113635.100.6.1.13] \
            and certificate leaf[subject.OU] = "\(team)"
            """
    }

    static func signatureProblem(
        for app: URL, shell: any ShellExecutor, requirement: @Sendable () throws -> String?
    ) async -> String? {
        let codesign = URL(fileURLWithPath: "/usr/bin/codesign")
        do {
            let result = try await shell.run(
                executable: codesign,
                arguments: ["--verify", "--deep", "--strict", "--all-architectures", app.path], environment: nil)
            guard result.exitCode == 0 else {
                return String(decoding: result.stderr, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            }
            // Check the top-level identity separately. Nested code may have different identifiers.
            guard let policy = try requirement() else { return nil }
            let identity = try await shell.run(
                executable: codesign,
                arguments: ["--verify", "--strict", "--all-architectures", "-R=\(policy)", app.path], environment: nil)
            return identity.exitCode == 0 ? nil : "Expected a Developer ID Application signature from the same team."
        } catch {
            return error.localizedDescription
        }
    }

    /// For tests, whose stand-in apps are not signed.
    init(shell: any ShellExecutor = SystemShellExecutor(), signatureProblem: @escaping @Sendable (URL) async -> String?) {
        self.shell = shell
        self.signatureProblem = signatureProblem
    }

    // MARK: The download

    /// Checks a downloaded file against what the release says of it.
    public static func verify(downloaded file: URL, is download: AvailableRelease.Download) throws {
        let size = (try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? -1
        guard size == download.size else { throw Failure.sizeMismatch(expected: download.size, actual: size) }
        guard let expected = download.sha256 else { return }
        guard try sha256(of: file) == expected.lowercased() else { throw Failure.digestMismatch }
    }

    static func sha256(of file: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    // MARK: Where an app can be replaced

    /// Why the app at `app` cannot be replaced where it is, or nil if it can.
    public static func reasonNotReplaceable(_ app: URL) -> String? {
        let path = app.resolvingSymlinksInPath().path
        if path.contains("/AppTranslocation/") {
            return "macOS is running Voly from a temporary location. Move Voly to the Applications folder first."
        }
        if path.hasPrefix("/Volumes/") {
            return "Voly is running from a disk image. Move it to the Applications folder first."
        }
        let parent = app.deletingLastPathComponent().path
        guard FileManager.default.isWritableFile(atPath: parent), FileManager.default.isWritableFile(atPath: path) else {
            return "You do not have permission to change \(parent)."
        }
        return nil
    }

    // MARK: Installing

    /// - Parameters:
    ///   - diskImage: the downloaded release, already verified.
    ///   - app: the installed app to replace.
    ///   - bundleIdentifier: what the app in the image must be.
    ///   - version: the version that was offered; the image must hold exactly it.
    ///   - workDirectory: an empty scratch directory of the caller's.
    public func install(
        diskImage: URL, replacing app: URL, bundleIdentifier: String, version: AppVersion, workDirectory: URL
    ) async throws {
        if let reason = Self.reasonNotReplaceable(app) { throw Failure.notReplaceable(reason) }
        let files = FileManager.default
        let mountPoint = workDirectory.appendingPathComponent("image", isDirectory: true)
        try files.createDirectory(at: mountPoint, withIntermediateDirectories: true)

        let hdiutil = URL(fileURLWithPath: "/usr/bin/hdiutil")
        let attached = try await shell.run(
            executable: hdiutil,
            arguments: ["attach", diskImage.path, "-nobrowse", "-readonly", "-noautoopen", "-mountpoint", mountPoint.path],
            environment: nil)
        guard attached.exitCode == 0 else {
            throw Failure.diskImageUnreadable(
                String(decoding: attached.stderr, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
        }

        // Next to the installed app, so putting it in place is a rename.
        let parent = app.deletingLastPathComponent()
        let token = UUID().uuidString.prefix(8)
        let staged = parent.appendingPathComponent(".\(app.lastPathComponent).update-\(token)", isDirectory: true)
        let staging: Result<Void, any Error>
        do {
            let source = mountPoint.appendingPathComponent(app.lastPathComponent, isDirectory: true)
            let values = try? source.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard values?.isDirectory == true, values?.isSymbolicLink != true else { throw Failure.appMissingFromDiskImage }
            try Self.check(appAt: source, is: bundleIdentifier, version: version)

            let copied = try await shell.run(
                executable: URL(fileURLWithPath: "/usr/bin/ditto"), arguments: [source.path, staged.path], environment: nil)
            guard copied.exitCode == 0 else {
                throw Failure.notReplaceable(
                    String(decoding: copied.stderr, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
            }
            staging = .success(())
        } catch {
            staging = .failure(error)
        }
        _ = try? await shell.run(executable: hdiutil, arguments: ["detach", mountPoint.path, "-force"], environment: nil)
        do {
            try staging.get()
        } catch {
            try? files.removeItem(at: staged)
            throw error
        }

        do {
            // What gets installed is the copy, so that is what is checked.
            try Self.check(appAt: staged, is: bundleIdentifier, version: version)
            if let problem = await signatureProblem(staged) { throw Failure.signatureInvalid(problem) }
        } catch {
            try? files.removeItem(at: staged)
            throw error
        }

        let previous = parent.appendingPathComponent(".\(app.lastPathComponent).previous-\(token)", isDirectory: true)
        do {
            try files.moveItem(at: app, to: previous)
        } catch {
            try? files.removeItem(at: staged)
            throw Failure.notReplaceable(error.localizedDescription)
        }
        do {
            try files.moveItem(at: staged, to: app)
        } catch {
            try? files.moveItem(at: previous, to: app)
            try? files.removeItem(at: staged)
            throw Failure.notReplaceable(error.localizedDescription)
        }
        try? files.removeItem(at: previous)
    }

    private static func check(appAt app: URL, is bundleIdentifier: String, version: AppVersion) throws {
        let plist = app.appendingPathComponent("Contents/Info.plist")
        guard let data = try? Data(contentsOf: plist),
              let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        else { throw Failure.appMissingFromDiskImage }
        let foundIdentifier = info["CFBundleIdentifier"] as? String ?? ""
        guard foundIdentifier == bundleIdentifier else { throw Failure.wrongApp(found: foundIdentifier) }
        let foundVersion = info["CFBundleShortVersionString"] as? String ?? ""
        guard AppVersion(foundVersion) == version else {
            throw Failure.wrongVersion(found: foundVersion, expected: version.description)
        }
    }
}
#endif
