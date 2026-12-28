// Simulator-only fixture. Deliberately has no Voly imports or setup.
import UIKit

@objc(FixtureAppDelegate)
final class AppDelegate: UIResponder, UIApplicationDelegate {}

@objc(LoginScene)
final class LoginScene: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?

    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options: UIScene.ConnectionOptions) {
        guard let scene = scene as? UIWindowScene else { return }
        let window = UIWindow(windowScene: scene)
        let controller = UIViewController()
        if Bundle.main.bundleIdentifier?.hasSuffix(".forced") == true {
            controller.overrideUserInterfaceStyle = .light
            controller.view.semanticContentAttribute = .forceLeftToRight
        }
        // App preferences choose Turkish independently of the device language.
        let path = Bundle.main.path(forResource: "tr", ofType: "lproj")!
        let text = Bundle(path: path)!.localizedString(forKey: "login", value: nil, table: nil)
        let action = UILabel()
        action.text = text
        action.accessibilityIdentifier = "login.title"
        action.font = .preferredFont(forTextStyle: .headline)
        action.adjustsFontForContentSizeCategory = true
        action.textColor = .label
        action.translatesAutoresizingMaskIntoConstraints = false
        controller.view.backgroundColor = .systemBackground
        controller.view.addSubview(action)
        NSLayoutConstraint.activate([
            action.leadingAnchor.constraint(equalTo: controller.view.safeAreaLayoutGuide.leadingAnchor, constant: 32),
            action.centerYAnchor.constraint(equalTo: controller.view.centerYAnchor)
        ])
        window.rootViewController = controller
        self.window = window
        window.makeKeyAndVisible()
    }
}

UIApplicationMain(CommandLine.argc, CommandLine.unsafeArgv, nil, NSStringFromClass(AppDelegate.self))
