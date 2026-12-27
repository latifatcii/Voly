#if targetEnvironment(simulator) || os(macOS)
import Foundation
import ObjectiveC

/// Installed by the simulator loader before main, never by the linked SDK.
/// Observe the app's own task so cookies, caching, redirects, delegates and TLS
/// remain URLSession's responsibility. Never open a second upstream connection.
enum NetworkTransport {
    static func install() { _ = installation }

    private static let installation: Void = {
        exchange(URLSessionTask.self, #selector(URLSessionTask.resume), #selector(URLSessionTask.voly_resume))
        exchange(URLSessionTask.self, #selector(URLSessionTask.suspend), #selector(URLSessionTask.voly_suspend))
        exchange(URLSessionConfiguration.self, #selector(getter: URLSessionConfiguration.protocolClasses),
                 #selector(URLSessionConfiguration.voly_protocolClasses))
        exchange(URLSession.self, NSSelectorFromString("dataTaskWithURL:completionHandler:"), #selector(URLSession.voly_dataURL))
        exchange(URLSession.self, NSSelectorFromString("dataTaskWithRequest:completionHandler:"), #selector(URLSession.voly_dataRequest))
    }()

    private static func exchange(_ type: AnyClass, _ original: Selector, _ wrapper: Selector) {
        guard let first = class_getInstanceMethod(type, original),
              let second = class_getInstanceMethod(type, wrapper),
              let source = method_getTypeEncoding(first), let target = method_getTypeEncoding(second),
              strcmp(source, target) == 0 else { return }
        method_exchangeImplementations(first, second)
    }
}

private final class VolyTaskObservation: NSObject, @unchecked Sendable {
    let start: NetworkInspector.Start
    private var observation: NSKeyValueObservation?
    private let lock = NSLock()
    private var completed = false
    private var applied = false
    private var delayedResumePending = false
    private var delayedResumeSuspended = false
    private var delayElapsed = false
    private var stub: NetworkInspector.Stub?
    private static let attachLock = NSLock()
    nonisolated(unsafe) private static var key: UInt8 = 0

    private init(start: NetworkInspector.Start) { self.start = start }

    static func existing(_ task: URLSessionTask) -> VolyTaskObservation? {
        objc_getAssociatedObject(task, &key) as? VolyTaskObservation
    }

    /// Attach at most once even after an app suspends and resumes its task.
    static func attach(_ task: URLSessionTask) -> VolyTaskObservation? {
        guard existing(task) == nil, let request = task.currentRequest ?? task.originalRequest else { return nil }
        let item: VolyTaskObservation? = attachLock.withLock {
            guard existing(task) == nil, let start = NetworkInspector.shared.begin(request) else { return nil }
            let item = VolyTaskObservation(start: start)
            objc_setAssociatedObject(task, &key, item, .OBJC_ASSOCIATION_RETAIN)
            return item
        }
        if let item, let completion = DataCompletion.take(from: task) {
            // CFNetwork may announce completion before it delivers the data.
            // In that case the callback owns the final result and JSON shape.
            completion.item = item
        } else if let item {
            // The KVO change dictionary can omit newValue even when the task
            // reached .completed (notably async/await). Read the property.
            item.observation = task.observe(\.state, options: []) { [weak item] task, _ in
                if task.state == .completed { item?.complete(task) }
            }
        }
        return item
    }

    /// A second resume during artificial latency must not bypass the timer.
    /// A suspension during the same interval must outlive the timer.
    func deferResume(_ task: URLSessionTask) -> Bool {
        guard start.delay > 0 else { return false }
        return lock.withLock {
            guard !completed, !delayElapsed else { return false }
            delayedResumeSuspended = false
            guard !delayedResumePending else { return true }
            delayedResumePending = true
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + .milliseconds(start.delay)) { [self] in
                let resume = lock.withLock {
                    delayElapsed = true
                    return !completed && !delayedResumeSuspended
                }
                if resume && task.state == .suspended { task.voly_resume() }
            }
            return true
        }
    }

    func suspendDelay() -> Bool {
        lock.withLock {
            guard delayedResumePending, !delayElapsed, !completed else { return false }
            delayedResumeSuspended = true
            return true
        }
    }

    func claim(_ request: URLRequest) -> Bool {
        lock.withLock {
            guard !completed else { return false }
            if stub == nil { stub = NetworkInspector.shared.claimStub(request) }
            return stub != nil
        }
    }

    func pendingStub() -> NetworkInspector.Stub? {
        lock.withLock {
            guard !completed else { return nil }
            return stub
        }
    }

    func delivered() { lock.withLock { applied = true } }

    func complete(_ task: URLSessionTask?, data: Data? = nil, response: URLResponse? = nil, error: Error? = nil) {
        let (shouldFinish, appliedStub) = lock.withLock { () -> (Bool, NetworkInspector.Stub?) in
            guard !completed else { return (false, nil) }
            completed = true
            defer { stub = nil }
            return (true, applied ? stub : nil)
        }
        guard shouldFinish else { return }
        let http = (response ?? task?.response) as? HTTPURLResponse
        let code = (error ?? task?.error).map { ($0 as NSError).code }
        let confirmed = appliedStub.map {
            if let failure = $0.failure { return code == failure.rawValue }
            return code == nil && http?.statusCode == $0.status
        } ?? false
        let schema = NetworkInspector.shared.shouldInspectJSON(start)
            ? NetworkInspector.shape(data ?? appliedStub?.data, mime: http?.mimeType) : nil
        NetworkInspector.shared.finish(start, status: http?.statusCode ?? 0,
                                       bytes: max(task?.countOfBytesReceived ?? 0, Int64(data?.count ?? 0)),
                                       error: code, shape: schema, ruleID: confirmed ? appliedStub?.id : nil)
    }
}

private extension URLSessionTask {
    @objc dynamic func voly_resume() {
        let item = VolyTaskObservation.attach(self) ?? VolyTaskObservation.existing(self)
        if item?.deferResume(self) != true { voly_resume() }
    }

    @objc dynamic func voly_suspend() {
        if VolyTaskObservation.existing(self)?.suspendDelay() != true { voly_suspend() }
    }
}

private extension URLSessionConfiguration {
    @objc dynamic func voly_protocolClasses() -> [AnyClass]? {
        let original = voly_protocolClasses()
        guard identifier == nil,
              !(original ?? []).contains(where: { $0 == VolyResponseProtocol.self }) else { return original }
        return [VolyResponseProtocol.self] + (original ?? [])
    }
}

private typealias TaskCallback = @Sendable (Data?, URLResponse?, (any Error)?) -> Void

/// A task retains its completion block. Keep the reverse link weak.
private final class DataCompletion: @unchecked Sendable {
    nonisolated(unsafe) private static var key: UInt8 = 0
    var item: VolyTaskObservation?
    weak var task: URLSessionDataTask? {
        didSet {
            if let task { objc_setAssociatedObject(task, &Self.key, self, .OBJC_ASSOCIATION_RETAIN) }
        }
    }
    let callback: TaskCallback
    init(_ callback: @escaping TaskCallback) { self.callback = callback }

    static func take(from task: URLSessionTask) -> DataCompletion? {
        guard let box = objc_getAssociatedObject(task, &key) as? DataCompletion else { return nil }
        objc_setAssociatedObject(task, &key, nil, .OBJC_ASSOCIATION_RETAIN)
        return box
    }

    func result(_ data: Data?, _ response: URLResponse?, _ error: Error?) {
        item?.complete(task, data: data, response: response, error: error)
        callback(data, response, error)
    }
}

private extension URLSession {
    @objc dynamic func voly_dataURL(_ url: NSURL?, completionHandler: TaskCallback?) -> URLSessionDataTask {
        guard let completionHandler else { return voly_dataURL(url, completionHandler: nil) }
        let box = DataCompletion(completionHandler)
        let task = voly_dataURL(url, completionHandler: box.result)
        box.task = task
        return task
    }

    @objc dynamic func voly_dataRequest(_ request: NSURLRequest?, completionHandler: TaskCallback?) -> URLSessionDataTask {
        guard let completionHandler else { return voly_dataRequest(request, completionHandler: nil) }
        let box = DataCompletion(completionHandler)
        let task = voly_dataRequest(request, completionHandler: box.result)
        box.task = task
        return task
    }
}

/// URLProtocol only claims tasks explicitly selected for a synthetic result.
/// All other requests proceed through their original protocol stack untouched.
private final class VolyResponseProtocol: URLProtocol, @unchecked Sendable {
    private let cancellation = NSRecursiveLock()
    private var stopped = false

    override class func canInit(with request: URLRequest) -> Bool { false }

    override class func canInit(with task: URLSessionTask) -> Bool {
        let item = VolyTaskObservation.existing(task) ?? VolyTaskObservation.attach(task)
        guard let item, let request = task.currentRequest ?? task.originalRequest else { return false }
        return item.claim(request)
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let task, let stub = VolyTaskObservation.existing(task)?.pendingStub() else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotLoadFromNetwork))
            return
        }
        if stub.delay == 0 { deliver(stub) }
        else {
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + .milliseconds(stub.delay)) { [weak self] in
                self?.deliver(stub)
            }
        }
    }

    private func deliver(_ stub: NetworkInspector.Stub) {
        cancellation.withLock {
            guard !stopped else { return }
            if let failure = stub.failure {
                if let task { VolyTaskObservation.existing(task)?.delivered() }
                client?.urlProtocol(self, didFailWithError: URLError(failure))
                return
            }
            guard let url = request.url,
                  let response = HTTPURLResponse(url: url, statusCode: stub.status, httpVersion: "HTTP/1.1",
                                                 headerFields: ["Content-Type": "application/json",
                                                                "Content-Length": String(stub.data.count),
                                                                "Cache-Control": "no-store"]) else {
                client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
                return
            }
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            if !stopped && !stub.data.isEmpty { client?.urlProtocol(self, didLoad: stub.data) }
            if !stopped {
                if let task { VolyTaskObservation.existing(task)?.delivered() }
                client?.urlProtocolDidFinishLoading(self)
            }
        }
    }

    override func stopLoading() { cancellation.withLock { stopped = true } }
}
#endif
