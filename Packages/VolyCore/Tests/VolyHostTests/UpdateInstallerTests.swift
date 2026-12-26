#if os(macOS)
import Security
import XCTest
@testable import VolyHost

/// Stands in for `hdiutil`: attaching copies a folder to the mount point and
/// detaching empties it. Making a real disk image takes seconds and now and
/// then never returns, which is no use in a unit test. Everything else the
/// installer runs (`ditto`, `codesign`) is the real thing.
private final class DiskImageStandIn: ShellExecutor, @unchecked Sendable {
    /// What the image holds; nil for a file that is no disk image.
    let contents: URL?
    private let lock = NSLock()
    private var _commands: [String] = []
    var commands: [String] { lock.withLock { _commands } }

    init(contents: URL?) { self.contents = contents }

    func run(executable: URL, arguments: [String], environment: [String: String]?) async throws -> ShellResult {
        guard executable.lastPathComponent == "hdiutil" else {
            return try await SystemShellExecutor().run(executable: executable, arguments: arguments, environment: environment)
        }
        lock.withLock { _commands.append(arguments.first ?? "") }
        let files = FileManager.default
        switch arguments.first {
        case "attach":
            guard let contents, let mountPoint = arguments.last else {
                return ShellResult(exitCode: 1, stdout: Data(), stderr: Data("hdiutil: attach failed - image not recognized\n".utf8))
            }
            for item in try files.contentsOfDirectory(atPath: contents.path) {
                try files.copyItem(
                    at: contents.appendingPathComponent(item), to: URL(fileURLWithPath: mountPoint).appendingPathComponent(item))
            }
        case "detach":
            let mountPoint = URL(fileURLWithPath: arguments[1])
            for item in try files.contentsOfDirectory(atPath: mountPoint.path) {
                try files.removeItem(at: mountPoint.appendingPathComponent(item))
            }
        default:
            XCTFail("unexpected hdiutil \(arguments)")
        }
        return ShellResult(exitCode: 0, stdout: Data(), stderr: Data())
    }
}

/// Runs the installer over stand-in apps: a bundle with an Info.plist and
/// one file.
final class UpdateInstallerTests: XCTestCase {
    private var scratch: URL!
    private let identifier = "com.example.Voly"

    override func setUpWithError() throws {
        scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("voly-update-tests-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scratch.path)
        try? FileManager.default.removeItem(at: scratch)
    }

    // MARK: Fixtures

    @discardableResult
    private func makeApp(in directory: URL, name: String = "Voly.app", identifier: String? = nil, version: String) throws -> URL {
        let app = directory.appendingPathComponent(name, isDirectory: true)
        let macOS = app.appendingPathComponent("Contents/MacOS", isDirectory: true)
        try FileManager.default.createDirectory(at: macOS, withIntermediateDirectories: true)
        let info: [String: Any] = [
            "CFBundleIdentifier": identifier ?? self.identifier, "CFBundleShortVersionString": version,
        ]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            .write(to: app.appendingPathComponent("Contents/Info.plist"))
        try Data("binary of \(version)".utf8).write(to: macOS.appendingPathComponent("Voly"))
        return app
    }

    /// A disk image laid out like a release: the app and an Applications link.
    private func makeDiskImage(fill: (URL) throws -> Void) throws -> DiskImageStandIn {
        let stage = scratch.appendingPathComponent("stage-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            at: stage.appendingPathComponent("Applications"), withDestinationURL: URL(fileURLWithPath: "/Applications"))
        try fill(stage)
        return DiskImageStandIn(contents: stage)
    }

    /// The downloaded file's path; the stand-in never reads it.
    private var downloaded: URL { scratch.appendingPathComponent("Voly-1.4.0.dmg") }

    private func installed(version: String) throws -> URL {
        let applications = scratch.appendingPathComponent("Applications", isDirectory: true)
        try FileManager.default.createDirectory(at: applications, withIntermediateDirectories: true)
        return try makeApp(in: applications, version: version)
    }

    private func workDirectory() throws -> URL {
        let work = scratch.appendingPathComponent("work-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        return work
    }

    private func installer(_ image: DiskImageStandIn, signatureProblem: String? = nil) -> UpdateInstaller {
        UpdateInstaller(shell: image, signatureProblem: { _ in signatureProblem })
    }

    private func version(of app: URL) throws -> String? {
        let data = try Data(contentsOf: app.appendingPathComponent("Contents/Info.plist"))
        let info = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        return info?["CFBundleShortVersionString"] as? String
    }

    private func assertUntouched(_ app: URL, file: StaticString = #filePath, line: UInt = #line) throws {
        XCTAssertEqual(try version(of: app), "1.3", "the installed copy", file: file, line: line)
        XCTAssertEqual(
            try String(contentsOf: app.appendingPathComponent("Contents/MacOS/Voly"), encoding: .utf8), "binary of 1.3",
            file: file, line: line)
        let siblings = try FileManager.default.contentsOfDirectory(atPath: app.deletingLastPathComponent().path)
        XCTAssertEqual(siblings, ["Voly.app"], "nothing left beside the app", file: file, line: line)
    }

    private func assertInstallFails(
        _ image: DiskImageStandIn, over app: URL, with expected: UpdateInstaller.Failure, signatureProblem: String? = nil,
        file: StaticString = #filePath, line: UInt = #line
    ) async throws {
        do {
            try await installer(image, signatureProblem: signatureProblem).install(
                diskImage: downloaded, replacing: app, bundleIdentifier: identifier, version: AppVersion("1.4")!,
                workDirectory: try workDirectory())
            XCTFail("installed", file: file, line: line)
        } catch let failure as UpdateInstaller.Failure {
            XCTAssertEqual(failure, expected, file: file, line: line)
        }
        try assertUntouched(app, file: file, line: line)
        if image.contents != nil {
            XCTAssertEqual(image.commands, ["attach", "detach"], "the image is not left mounted", file: file, line: line)
        }
    }

    // MARK: Installing

    func test_the_app_in_the_image_replaces_the_installed_one() async throws {
        let app = try installed(version: "1.3")
        let image = try makeDiskImage { try self.makeApp(in: $0, version: "1.4.0") }
        let work = try workDirectory()

        try await installer(image).install(
            diskImage: downloaded, replacing: app, bundleIdentifier: identifier, version: AppVersion("1.4")!,
            workDirectory: work)

        XCTAssertEqual(try version(of: app), "1.4.0")
        XCTAssertEqual(
            try String(contentsOf: app.appendingPathComponent("Contents/MacOS/Voly"), encoding: .utf8), "binary of 1.4.0")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: app.deletingLastPathComponent().path), ["Voly.app"])
        XCTAssertEqual(image.commands, ["attach", "detach"], "the image is not left mounted")
    }

    func test_a_different_app_is_not_installed() async throws {
        let app = try installed(version: "1.3")
        let image = try makeDiskImage { try self.makeApp(in: $0, identifier: "com.example.Other", version: "1.4") }
        try await assertInstallFails(image, over: app, with: .wrongApp(found: "com.example.Other"))
    }

    func test_a_version_other_than_the_one_offered_is_not_installed() async throws {
        let app = try installed(version: "1.3")
        let image = try makeDiskImage { try self.makeApp(in: $0, version: "1.2") }
        try await assertInstallFails(image, over: app, with: .wrongVersion(found: "1.2", expected: "1.4.0"))
    }

    func test_an_app_whose_signature_is_broken_is_not_installed() async throws {
        let app = try installed(version: "1.3")
        let image = try makeDiskImage { try self.makeApp(in: $0, version: "1.4") }
        try await assertInstallFails(
            image, over: app, with: .signatureInvalid("a sealed resource is missing or invalid"),
            signatureProblem: "a sealed resource is missing or invalid")
    }

    func test_an_unsigned_app_fails_the_real_signature_check() async throws {
        let app = try installed(version: "1.3")
        let image = try makeDiskImage { try self.makeApp(in: $0, version: "1.4") }
        do {
            try await UpdateInstaller(shell: image).install(
                diskImage: downloaded, replacing: app, bundleIdentifier: identifier, version: AppVersion("1.4")!,
                workDirectory: try workDirectory())
            XCTFail("installed an unsigned app")
        } catch UpdateInstaller.Failure.signatureInvalid(let detail) {
            XCTAssertTrue(detail.contains("not signed"), detail)
        }
        try assertUntouched(app)
    }

    func test_developer_id_policy_is_valid_and_bound_to_the_running_identity() throws {
        let policy = try UpdateInstaller.developerIDRequirement(team: "AB12CD34EF", identifier: identifier)
        var requirement: SecRequirement?
        XCTAssertEqual(SecRequirementCreateWithString(policy as CFString, [], &requirement), errSecSuccess)
        XCTAssertTrue(policy.contains("identifier \"\(identifier)\""))
        XCTAssertTrue(policy.contains("certificate leaf[subject.OU] = \"AB12CD34EF\""))
        XCTAssertThrowsError(try UpdateInstaller.developerIDRequirement(team: nil, identifier: identifier))
        XCTAssertThrowsError(try UpdateInstaller.developerIDRequirement(team: "AB12CD34EF", identifier: nil))
        XCTAssertThrowsError(try UpdateInstaller.developerIDRequirement(team: "ABC\n", identifier: identifier))
        XCTAssertThrowsError(try UpdateInstaller.developerIDRequirement(team: "AB12CD34EF", identifier: "\""))
    }

    func test_ad_hoc_update_is_allowed_only_for_an_ad_hoc_installation() async throws {
        let fixture = scratch.appendingPathComponent("fixture")
        try FileManager.default.copyItem(at: URL(fileURLWithPath: "/usr/bin/true"), to: fixture)
        let shell = SystemShellExecutor()
        let signed = try await shell.run(
            executable: URL(fileURLWithPath: "/usr/bin/codesign"),
            arguments: ["--force", "--sign", "-", "--identifier", identifier, fixture.path], environment: nil)
        XCTAssertEqual(signed.exitCode, 0, String(decoding: signed.stderr, as: UTF8.self))
        let legacy = await UpdateInstaller.signatureProblem(for: fixture, shell: shell, requirement: { nil })
        XCTAssertNil(legacy)
        let policy = try UpdateInstaller.developerIDRequirement(team: "AB12CD34EF", identifier: identifier)
        let problem = await UpdateInstaller.signatureProblem(for: fixture, shell: shell, requirement: { policy })
        XCTAssertTrue(problem?.contains("same team") == true, problem ?? "accepted ad-hoc update")
        let unknown = await UpdateInstaller.signatureProblem(for: fixture, shell: shell) {
            throw UpdateInstaller.Failure.signatureInvalid("No identity")
        }
        XCTAssertNotNil(unknown)
    }

    func test_an_image_without_the_app_installs_nothing() async throws {
        let app = try installed(version: "1.3")
        let image = try makeDiskImage { try self.makeApp(in: $0, name: "Other.app", version: "1.4") }
        try await assertInstallFails(image, over: app, with: .appMissingFromDiskImage)
    }

    func test_a_link_named_like_the_app_is_not_followed() async throws {
        let app = try installed(version: "1.3")
        let elsewhere = try makeApp(in: scratch, name: "Elsewhere.app", version: "1.4")
        let image = try makeDiskImage {
            try FileManager.default.createSymbolicLink(at: $0.appendingPathComponent("Voly.app"), withDestinationURL: elsewhere)
        }
        try await assertInstallFails(image, over: app, with: .appMissingFromDiskImage)
    }

    func test_a_file_that_is_not_a_disk_image_installs_nothing() async throws {
        let app = try installed(version: "1.3")
        try Data("<html>Not Found</html>".utf8).write(to: downloaded)
        try await assertInstallFails(
            DiskImageStandIn(contents: nil), over: app,
            with: .diskImageUnreadable("hdiutil: attach failed - image not recognized"))
    }

    // MARK: Where an app can be replaced

    func test_an_app_in_a_folder_that_cannot_be_written_is_left_alone() async throws {
        let app = try installed(version: "1.3")
        let parent = app.deletingLastPathComponent()
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: parent.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: parent.path) }
        XCTAssertNotNil(UpdateInstaller.reasonNotReplaceable(app))
        XCTAssertNil(UpdateInstaller.reasonNotReplaceable(try makeApp(in: scratch, version: "1.3")))
    }

    func test_an_app_run_from_a_disk_image_or_translocated_is_not_replaceable() {
        XCTAssertNotNil(UpdateInstaller.reasonNotReplaceable(URL(fileURLWithPath: "/Volumes/Voly 1.3.0/Voly.app")))
        XCTAssertNotNil(UpdateInstaller.reasonNotReplaceable(
            URL(fileURLWithPath: "/private/var/folders/ab/T/AppTranslocation/1234/d/Voly.app")))
    }

    // MARK: The download

    func test_a_download_is_checked_against_the_size_and_digest_the_release_lists() throws {
        let file = scratch.appendingPathComponent("download")
        try Data("abc".utf8).write(to: file)
        let url = URL(string: "https://github.com/example/Voly/releases/download/v1.4.0/Voly-1.4.0.dmg")!
        let sha = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
        func download(size: Int, sha256: String?) -> AvailableRelease.Download {
            .init(url: url, name: "Voly-1.4.0.dmg", size: size, sha256: sha256)
        }

        XCTAssertNoThrow(try UpdateInstaller.verify(downloaded: file, is: download(size: 3, sha256: sha)))
        XCTAssertNoThrow(try UpdateInstaller.verify(downloaded: file, is: download(size: 3, sha256: sha.uppercased())))
        XCTAssertNoThrow(try UpdateInstaller.verify(downloaded: file, is: download(size: 3, sha256: nil)))
        XCTAssertThrowsError(try UpdateInstaller.verify(downloaded: file, is: download(size: 4, sha256: sha))) {
            XCTAssertEqual($0 as? UpdateInstaller.Failure, .sizeMismatch(expected: 4, actual: 3))
        }
        XCTAssertThrowsError(try UpdateInstaller.verify(
            downloaded: file, is: download(size: 3, sha256: String(repeating: "0", count: 64)))
        ) {
            XCTAssertEqual($0 as? UpdateInstaller.Failure, .digestMismatch)
        }
        XCTAssertThrowsError(try UpdateInstaller.verify(
            downloaded: scratch.appendingPathComponent("missing"), is: download(size: 3, sha256: sha)))
    }
}
#endif
