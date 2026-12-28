#if canImport(UIKit)
import XCTest
import SwiftUI
import UIKit
import VolyModels
@testable import VolyAgent

/// Real UIKit controls using an isolated resource bundle whose default is
/// English, while the app renders its own Turkish copy.
final class LocalizationRestorationTests: XCTestCase {
    @MainActor
    private final class LoginScreen {
        static let translations = ["en": "Log in", "ar": "تسجيل الدخول", "tr": "Giriş Yap"]
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".bundle")
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 800))
        let root = UIViewController()
        let login = UILabel()
        let button = UIButton(type: .custom)
        let configured = UIButton(type: .system)
        let field = UITextField()
        let state = UILabel()
        let segment = UISegmentedControl(items: [""])
        let text = UITextView()
        let manager: VolyLocalizationManager

        init(initial: String = "tr") throws {
            for (language, value) in Self.translations {
                let url = folder.appendingPathComponent("\(language).lproj")
                try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
                let data = try PropertyListSerialization.data(fromPropertyList: ["login": value, "logout": "Logout"],
                                                               format: .binary, options: 0)
                try data.write(to: url.appendingPathComponent("Localizable.strings"))
            }
            let info = try PropertyListSerialization.data(fromPropertyList: ["CFBundleDevelopmentRegion":"en"],
                                                           format: .binary, options: 0)
            try info.write(to: folder.appendingPathComponent("Info.plist"))
            let bundle = try XCTUnwrap(Bundle(url: folder))
            manager = VolyLocalizationManager(bundle: bundle, window: window)
            window.rootViewController = root
            window.isHidden = false
            let initialText = Self.translations[initial]
            login.text = initialText
            button.setTitle(initialText, for: .normal)
            var configuration = UIButton.Configuration.plain()
            configuration.title = initialText
            configuration.subtitle = initialText
            configured.configuration = configuration
            field.placeholder = initialText
            field.text = "Giriş Yap"
            state.text = initialText
            segment.setTitle(initialText, forSegmentAt: 0)
            text.isEditable = false
            text.text = initialText
            root.title = initialText
            for (index, view) in [login, button, configured, field, state, segment, text].enumerated() {
                view.frame = CGRect(x: 10, y: 40 + index * 55, width: 340, height: 48)
                root.view.addSubview(view)
            }
            window.layoutIfNeeded()
        }

        func close() {
            window.isHidden = true
            try? FileManager.default.removeItem(at: folder)
        }

        func verify(_ language: String, file: StaticString = #filePath, line: UInt = #line) {
            let expected = Self.translations[language]
            XCTAssertEqual(login.text, expected, file: file, line: line)
            XCTAssertEqual(button.title(for: .normal), expected, file: file, line: line)
            XCTAssertEqual(configured.configuration?.title, expected, file: file, line: line)
            XCTAssertEqual(configured.configuration?.subtitle, expected, file: file, line: line)
            XCTAssertEqual(field.placeholder, expected, file: file, line: line)
            XCTAssertEqual(field.text, "Giriş Yap", file: file, line: line)
            XCTAssertEqual(segment.titleForSegment(at: 0), expected, file: file, line: line)
            XCTAssertEqual(text.text, expected, file: file, line: line)
            XCTAssertEqual(root.title, expected, file: file, line: line)
        }

        @discardableResult
        func change(_ language: String?, session: UUID? = nil, restoring: Bool = false,
                    direction: LayoutDirectionMode = .followLanguage) throws -> LocalizationState {
            var request = LocalizationOverrideRequest(language: language, layoutDirectionMode: direction, refreshUI: true)
            request.transactionID = session
            request.restoring = restoring
            return try manager.apply(request)
        }
    }

    @MainActor
    func testTurkishWithEnglishSystemRestoresAfterEnglishArabicAndMultipleVariants() throws {
        for languages in [["en"], ["ar"], ["tr","ar","en"]] {
            let app = try LoginScreen()
            defer { app.close() }
            let id = UUID()
            for language in languages {
                let state = try app.change(language, session: id)
                XCTAssertEqual(state.lastRefresh?.sourceLanguage, "tr")
                app.verify(language)
            }
            let end = try app.change(nil, session: id, restoring: true)
            XCTAssertNil(end.activeOverride)
            XCTAssertEqual(end.lastRefresh?.skippedOnRestore, 0)
            app.verify("tr")
        }
    }

    @MainActor
    func testEnglishToTurkishAndManualOverrideNestedWithMatrix() throws {
        let app = try LoginScreen(initial: "en")
        defer { app.close() }
        try app.change("tr")
        app.verify("tr")
        let session = UUID()
        try app.change("ar", session: session)
        app.verify("ar")
        try app.change("tr", session: session, restoring: true)
        app.verify("tr")
        try app.change(nil)
        app.verify("en")
    }

    @MainActor
    func testManualOverrideSurvivesMultipleTransitionsAndExplicitRefresh() throws {
        let app = try LoginScreen()
        defer { app.close() }
        for language in ["en", "ar", "tr", "en"] {
            try app.change(language)
            _ = app.manager.refresh()
            app.verify(language)
        }
        try app.change(nil)
        app.verify("tr")
    }

    @MainActor
    func testPreservesUnrelatedAppChangesAndRecreatedControls() throws {
        let app = try LoginScreen()
        defer { app.close() }
        let session = UUID()
        try app.change("ar", session: session)
        app.state.text = "Order paid"
        let replacement = UILabel()
        replacement.text = "Log in"
        app.login.removeFromSuperview()
        app.root.view.addSubview(replacement)
        try app.change("en", session: session)
        let end = try app.change(nil, session: session, restoring: true)
        XCTAssertEqual(app.state.text, "Order paid")
        XCTAssertEqual(replacement.text, "Log in")
        XCTAssertGreaterThan(end.lastRefresh?.skippedOnRestore ?? 0, 0)
    }

    @MainActor
    func testSupersededRestoreCannotOverwriteAnotherOverride() throws {
        let app = try LoginScreen()
        defer { app.close() }
        let id = UUID()
        try app.change("ar", session: id)
        try app.change("en")
        XCTAssertThrowsError(try app.change(nil, session: id, restoring: true))
        app.verify("en")
    }

    @MainActor
    func testWindowAndControllerAppearanceOverrideEvidence() throws {
        let app = try LoginScreen()
        defer { app.close() }
        XCTAssertNil(ScreenDescriber.traitSummary(of: app.root.view).windowStyleOverride)
        app.window.traitOverrides.userInterfaceStyle = .dark
        app.window.layoutIfNeeded()
        var observation = ScreenDescriber.traitSummary(of: app.root.view)
        XCTAssertEqual(observation.windowAppearance, "dark")
        XCTAssertEqual(app.root.view.traitCollection.userInterfaceStyle, .dark)
        XCTAssertEqual(observation.windowStyleOverride, "dark")
        XCTAssertNil(observation.controllerStyleOverride)
        app.window.traitOverrides.userInterfaceStyle = .light
        app.window.layoutIfNeeded()
        XCTAssertEqual(app.root.view.traitCollection.userInterfaceStyle, .light)
        app.window.traitOverrides.userInterfaceStyle = .dark
        app.root.overrideUserInterfaceStyle = .light
        app.window.layoutIfNeeded()
        observation = ScreenDescriber.traitSummary(of: app.root.view)
        XCTAssertEqual(observation.controllerStyleOverride, "light")
        XCTAssertEqual(app.root.view.traitCollection.userInterfaceStyle, .light)
        app.window.overrideUserInterfaceStyle = .light
        XCTAssertEqual(ScreenDescriber.traitSummary(of: app.root.view).windowStyleOverride, "light")
    }

    @MainActor
    func testForceLTRForceRTLChildAndRestoration() throws {
        let app = try LoginScreen()
        defer { app.close() }
        let root = app.root.view!
        let baseline = root.effectiveUserInterfaceLayoutDirection
        try app.change("ar")
        XCTAssertEqual(root.effectiveUserInterfaceLayoutDirection, .rightToLeft)
        try app.change(nil)
        XCTAssertEqual(root.effectiveUserInterfaceLayoutDirection, baseline)
        try app.change(nil, direction: .rightToLeft)
        XCTAssertEqual(root.effectiveUserInterfaceLayoutDirection, .rightToLeft)
        app.login.semanticContentAttribute = .forceLeftToRight
        let mixed = ScreenDescriber.traitSummary(of: root)
        XCTAssertEqual(mixed.rootDirection, "RTL")
        XCTAssertGreaterThanOrEqual(mixed.differentDirection, 1)
        XCTAssertGreaterThanOrEqual(mixed.forcedLTR, 1)
        root.semanticContentAttribute = .forceLeftToRight
        try app.change("ar")
        XCTAssertEqual(ScreenDescriber.traitSummary(of: root).rootDirection, "LTR")
        root.semanticContentAttribute = .forceRightToLeft
        try app.change("en")
        XCTAssertEqual(ScreenDescriber.traitSummary(of: root).rootDirection, "RTL")
        root.semanticContentAttribute = .unspecified
        try app.change(nil)
        XCTAssertEqual(root.effectiveUserInterfaceLayoutDirection, baseline)
    }

    @MainActor
    func testWindowDirectionTraitOwnedByAppIsLeftInPlace() throws {
        let app = try LoginScreen()
        defer { app.close() }
        app.window.traitOverrides.layoutDirection = .leftToRight
        try app.change("ar")
        XCTAssertEqual(app.root.view.effectiveUserInterfaceLayoutDirection, .leftToRight)
        try app.change(nil)
        XCTAssertTrue(app.window.traitOverrides.contains(UITraitLayoutDirection.self))
        XCTAssertEqual(app.window.traitOverrides.layoutDirection, .leftToRight)
    }

    @MainActor
    func testSwiftUIAndMixedHostingBoundary() throws {
        let app = try LoginScreen()
        defer { app.close() }
        let host = UIHostingController(rootView: Text("Giriş Yap").environment(\.layoutDirection, .leftToRight)
            .preferredColorScheme(.light))
        app.root.addChild(host)
        host.view.frame = CGRect(x: 0, y: 460, width: 280, height: 80)
        app.root.view.addSubview(host.view)
        host.didMove(toParent: app.root)
        try app.change("ar")
        XCTAssertTrue(ScreenDescriber.traitSummary(of: app.root.view).hasSwiftUIHost)
        XCTAssertTrue(ScreenDescriber.traitSummary(of: host.view).hasSwiftUIHost)
        try app.change(nil)
        app.verify("tr")
    }
}
#endif
