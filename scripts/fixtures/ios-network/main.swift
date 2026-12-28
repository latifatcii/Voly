// Standalone iOS Simulator app. Intentionally no Voly dependency or setup.
import UIKit

@MainActor
private enum Requests {
    static var rows: [String] = []
    static weak var log: UILabel?

    static func url(_ name: String) -> URL {
        let port = Bundle.main.object(forInfoDictionaryKey: "LoopbackPort") as? Int ?? 53173
        return URL(string: "http://127.0.0.1:\(port)/\(name)?demo=example")!
    }

    static func record(_ name: String, status: Int) {
        rows.append("\(name)   \(status)")
        rows = Array(rows.suffix(12))
        log?.text = rows.joined(separator: "\n")
    }

    static func fetch(_ name: String, _ session: URLSession = .shared) {
        session.dataTask(with: url(name)) { _, response, error in
            let status = (response as? HTTPURLResponse)?.statusCode ?? (error as NSError?)?.code ?? 0
            DispatchQueue.main.async { record(name, status: status) }
        }.resume()
    }

    static func fetchAsync() async {
        do {
            let (_, response) = try await URLSession.shared.data(from: url("async"))
            record("async", status: (response as? HTTPURLResponse)?.statusCode ?? 0)
        } catch {
            record("async", status: (error as NSError).code)
        }
    }
}

@objc(VolyEarlyFixtureDelegate)
final class FixtureDelegate: UIResponder, UIApplicationDelegate {
    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions options: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
        Requests.fetch("launch", URLSession(configuration: .default))
        Requests.fetch("temporary", URLSession(configuration: .ephemeral))
        Task { await Requests.fetchAsync() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { Requests.fetch("ready") }
        return true
    }
}

@objc(VolyEarlyScene)
final class EarlyScene: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?

    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options: UIScene.ConnectionOptions) {
        guard let scene = scene as? UIWindowScene else { return }
        let window = UIWindow(windowScene: scene)
        let controller = UIViewController()
        if Bundle.main.object(forInfoDictionaryKey: "FixtureForceLight") as? Bool == true {
            controller.overrideUserInterfaceStyle = .light
        }
        controller.view.backgroundColor = .systemBackground
        let label = UILabel()
        label.accessibilityIdentifier = "network-log"
        label.text = Requests.rows.joined(separator: "\n")
        label.numberOfLines = 0
        label.font = .monospacedSystemFont(ofSize: 17, weight: .medium)
        Requests.log = label

        let button = UIButton(type: .system)
        button.accessibilityIdentifier = "request-orders"
        button.setTitle("Request /orders", for: .normal)
        button.addAction(UIAction { _ in Requests.fetch("orders") }, for: .touchUpInside)
        let post = UIButton(type: .system)
        post.accessibilityIdentifier = "post-orders"
        post.setTitle("POST /orders", for: .normal)
        post.addAction(UIAction { _ in
            var request = URLRequest(url: Requests.url("orders"))
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("fixture", forHTTPHeaderField: "X-Demo")
            request.setValue("Bearer dummy-value", forHTTPHeaderField: "Authorization")
            request.httpBody = Data(#"{"operationName":"MakeOrder","count":2,"name":"O'Brien","token":"dummy-value"}"#.utf8)
            URLSession.shared.dataTask(with: request) { _, response, _ in
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                DispatchQueue.main.async { Requests.record("post", status: status) }
            }.resume()
        }, for: .touchUpInside)
        let stack = UIStackView(arrangedSubviews: [label, button, post])
        stack.axis = .vertical
        stack.spacing = 22
        stack.translatesAutoresizingMaskIntoConstraints = false
        controller.view.addSubview(stack)
        NSLayoutConstraint.activate([
            label.heightAnchor.constraint(equalToConstant: 260),
            stack.centerXAnchor.constraint(equalTo: controller.view.centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: controller.view.centerYAnchor)
        ])
        self.window = window
        window.rootViewController = controller
        window.makeKeyAndVisible()
    }
}

// The request must already be visible by the time the agent's UI connects.
Requests.fetch("early")
UIApplicationMain(CommandLine.argc, CommandLine.unsafeArgv, nil, NSStringFromClass(FixtureDelegate.self))
