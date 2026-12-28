#if targetEnvironment(simulator) || os(macOS)
import Foundation
import ObjectiveC
import os

/// Installed by the simulator loader before main, never by the linked SDK.
/// Observe the app's own task so cookies, caching, redirects, delegates and TLS
/// remain URLSession's responsibility. Never open a second upstream connection.
enum NetworkTransport {
    private static let observer = OSAllocatedUnfairLock(initialState: false)
    /// A status probe must never trigger installation after the app started.
    static var observerInstalled: Bool { observer.withLock { $0 } }

    static func install() { _ = installation }

    private static let installation: Void = {
        let installed = installHooks(using: exchange)
        observer.withLock { $0 = installed }
    }()

    static func installHooks(using swap: (AnyClass, Selector, Selector) -> Bool) -> Bool {
        // Both resume and URLProtocol.canInit(with:) independently attach
        // an observer. Callback enrichment and delay support are optional.
        let resume = swap(URLSessionTask.self, #selector(URLSessionTask.resume), #selector(URLSessionTask.voly_resume))
        let protocols = swap(URLSessionConfiguration.self, #selector(getter: URLSessionConfiguration.protocolClasses),
                             #selector(URLSessionConfiguration.voly_protocolClasses))
        guard resume || protocols else { return false }
        if resume {
            _ = swap(URLSessionTask.self, #selector(URLSessionTask.suspend), #selector(URLSessionTask.voly_suspend))
        }
        _ = swap(URLProtocol.self, #selector(getter: URLProtocol.request), #selector(URLProtocol.voly_request))
        _ = swap(URLSession.self, NSSelectorFromString("dataTaskWithURL:"), #selector(URLSession.voly_delegateURL))
        _ = swap(URLSession.self, NSSelectorFromString("dataTaskWithRequest:"), #selector(URLSession.voly_delegateRequest))
        _ = swap(URLSession.self, NSSelectorFromString("dataTaskWithURL:completionHandler:"), #selector(URLSession.voly_dataURL))
        _ = swap(URLSession.self, NSSelectorFromString("dataTaskWithRequest:completionHandler:"), #selector(URLSession.voly_dataRequest))
        // Swift's async URLSession adapters can use delegate-bearing task
        // factories directly instead of calling the public callback factories.
        // These selectors are optional simulator implementation details.
        // Only exchange an exact ABI match; otherwise task KVO still works.
        _ = swap(URLSession.self, NSSelectorFromString("_dataTaskWithURL:delegate:completionHandler:"),
                 #selector(URLSession.voly_asyncDataURL))
        _ = swap(URLSession.self, NSSelectorFromString("_dataTaskWithRequest:delegate:completionHandler:"),
                 #selector(URLSession.voly_asyncDataRequest))
        return true
    }

    private static func exchange(_ type: AnyClass, _ original: Selector, _ wrapper: Selector) -> Bool {
        guard let first = class_getInstanceMethod(type, original),
              let second = class_getInstanceMethod(type, wrapper),
              let source = method_getTypeEncoding(first), let target = method_getTypeEncoding(second),
              strcmp(source, target) == 0 else { return false }
        let replacement = method_getImplementation(second)
        method_exchangeImplementations(first, second)
        return method_getImplementation(first) == replacement
    }
}

private final class VolyTaskObservation: NSObject, @unchecked Sendable {
    let start: NetworkInspector.Start
    private var observation: NSKeyValueObservation?
    private let lock = NSLock()
    private var completed = false
    private var forwarded = false
    private var delegateID: ObjectIdentifier?
    private var applied = false
    private var delayedResumeSuspended = false
    private var delayElapsed = false
    private var delayedTask: URLSessionTask?
    private var throttle = Wait()
    private var mockDelay = Wait()
    private var stub: NetworkInspector.Stub?

    /// Record actual waits, including scheduler latency and early cancellation.
    /// Accessed under the observation lock, independent of the current rule.
    private struct Wait {
        private var began: ContinuousClock.Instant?
        private var elapsed: Duration = .zero

        mutating func begin() { began = .now }
        mutating func stop(at end: ContinuousClock.Instant = .now) {
            guard let began else { return }
            elapsed += began.duration(to: end)
            self.began = nil
        }

        func duration(until end: ContinuousClock.Instant) -> Duration {
            elapsed + (began?.duration(to: end) ?? .zero)
        }
    }

    private static let attachLock = NSLock()
    nonisolated(unsafe) private static var key: UInt8 = 0
    nonisolated(unsafe) private static var setupKey: UInt8 = 0
    // URLProtocol middleware can forward one task through another session.
    // Only link explicit descendants, never coalesce by URL or timing.
    private static let forwardingKey = "dev.voly.agent.forwarding"
    nonisolated(unsafe) private static let forwarders = NSMapTable<NSString, VolyTaskObservation>.weakToWeakObjects()
    private var forwardingID: NSString?
    private weak var source: URLSessionTask?

    func markForwarding(_ request: NSMutableURLRequest) {
        let id = Self.attachLock.withLock {
            if let forwardingID { return forwardingID }
            let id = UUID().uuidString as NSString
            forwardingID = id
            Self.forwarders.setObject(self, forKey: id)
            return id
        }
        URLProtocol.setProperty(id, forKey: Self.forwardingKey, in: request)
    }

    private static func parent(of request: URLRequest) -> VolyTaskObservation? {
        guard let id = URLProtocol.property(forKey: forwardingKey, in: request) as? NSString,
              let parent = attachLock.withLock({ forwarders.object(forKey: id) }),
              let original = parent.source?.originalRequest, original.url == request.url,
              original.httpMethod == request.httpMethod, parent.lock.withLock({ !parent.completed }) else { return nil }
        return parent
    }

    private init(start: NetworkInspector.Start, source: URLSessionTask) {
        self.start = start
        self.source = source
    }

    static func existing(_ task: URLSessionTask) -> VolyTaskObservation? {
        // Publish and read the initialized Swift object under the same
        // short lock, including concurrent resume and delegate callbacks.
        attachLock.withLock { objc_getAssociatedObject(task, &key) as? VolyTaskObservation }
    }

    /// Serialize competing resume/protocol hooks only for this task. A large
    /// POST must not hold the process-wide lock while its body is filtered.
    private static func setupLock(for task: URLSessionTask) -> NSLock {
        attachLock.withLock {
            if let lock = objc_getAssociatedObject(task, &setupKey) as? NSLock { return lock }
            let lock = NSLock()
            objc_setAssociatedObject(task, &setupKey, lock, .OBJC_ASSOCIATION_RETAIN)
            return lock
        }
    }

    /// Attach at most once even after an app suspends and resumes its task.
    static func attach(_ task: URLSessionTask) -> VolyTaskObservation? {
        guard existing(task) == nil, let request = task.originalRequest ?? task.currentRequest else { return nil }
        let origin = NetworkInspector.Origin()
        let parent = parent(of: request)
        // Foundation turns an inline body into a stream before invoking a
        // protocol. Export the caller's original request without reading it.
        let source = request.httpBodyStream != nil ? parent?.source ?? task : task
        let original = source.originalRequest ?? request
        return setupLock(for: task).withLock {
            guard existing(task) == nil else { return nil }
            // An explicitly linked child, with identical method and URL, owns
            // the original start, wait and opaque capture ticket. Reserving a
            // second slot can evict an unrelated request or leak the first
            // into a new capture that started while the task was delayed.
            var inherited: (start: NetworkInspector.Start, throttle: Wait)?
            var alreadyDelayed = false
            if let parent {
                parent.lock.withLock {
                    guard !parent.completed else { return }
                    alreadyDelayed = parent.delayElapsed
                    guard !parent.forwarded else { return }
                    parent.forwarded = true
                    inherited = (parent.start, parent.throttle)
                }
            }
            // A retry gets its own record and clock, without a duplicate wait.
            let upload = task is URLSessionUploadTask || source is URLSessionUploadTask
            guard let start = inherited?.start ?? NetworkInspector.shared.begin(
                original, upload: upload, origin: origin, deferLargeBody: Thread.isMainThread)
                else { return nil }
            let item = VolyTaskObservation(start: start, source: source)
            item.delayElapsed = alreadyDelayed
            if let inherited { item.throttle = inherited.throttle }
            observe(task, with: item)
            attachLock.withLock {
                objc_setAssociatedObject(task, &key, item, .OBJC_ASSOCIATION_RETAIN)
                objc_setAssociatedObject(task, &setupKey, nil, .OBJC_ASSOCIATION_RETAIN)
            }
            return item
        }
    }

    private static func observe(_ task: URLSessionTask, with item: VolyTaskObservation) {
        if let completion = DataCompletion.take(from: task) {
            // CFNetwork may announce completion before it delivers the data.
            // In that case the callback owns the final result and JSON shape.
            completion.item = item
        } else if let ticket = item.start.ticket,
                  NetworkInspector.shared.acceptsDelegateData(ticket),
                  let delegate = DelegateDelivery.observe(task) {
            // Delegate callbacks can be queued behind KVO's .completed.
            // The final delegate callback owns completion in this case.
            item.lock.withLock { item.delegateID = ObjectIdentifier(delegate) }
        } else {
            // The KVO change dictionary can omit newValue even when the task
            // reached .completed (notably async/await). Read the property.
            item.observation = task.observe(\.state, options: []) { [weak item] task, _ in
                if task.state == .completed { item?.complete(task) }
            }
        }
    }

    /// A second resume during artificial latency must not bypass the timer.
    /// A suspension during the same interval must outlive the timer.
    func deferResume(_ task: URLSessionTask) -> Bool {
        guard start.delay > 0 else { return false }
        return lock.withLock {
            guard !completed, !delayElapsed else { return false }
            delayedResumeSuspended = false
            guard delayedTask == nil else { return true }
            delayedTask = task
            throttle.begin()
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + .milliseconds(start.delay)) { [weak self] in
                guard let self else { return }
                let resume = self.lock.withLock { () -> URLSessionTask? in
                    self.throttle.stop()
                    self.delayElapsed = true
                    defer { self.delayedTask = nil }
                    return !self.completed && !self.delayedResumeSuspended ? self.delayedTask : nil
                }
                if let resume, resume.state == .suspended { resume.voly_resume() }
            }
            return true
        }
    }

    func suspendDelay() -> Bool {
        lock.withLock {
            guard delayedTask != nil, !delayElapsed, !completed else { return false }
            delayedResumeSuspended = true
            return true
        }
    }

    func claim(_ request: URLRequest) -> Bool {
        lock.withLock {
            guard !completed else { return false }
            if stub == nil { stub = NetworkInspector.shared.claimStub(request, original: source?.originalRequest) }
            return stub != nil
        }
    }

    func pendingStub() -> NetworkInspector.Stub? {
        lock.withLock {
            guard !completed else { return nil }
            return stub
        }
    }

    func beginMockDelay() { lock.withLock { if !completed { mockDelay.begin() } } }
    func endMockDelay() { lock.withLock { mockDelay.stop() } }

    func ownsDelegate(_ receiver: AnyObject) -> Bool {
        lock.withLock { !completed && !forwarded && delegateID == ObjectIdentifier(receiver) }
    }

    func delivered() { lock.withLock { applied = true } }

    func complete(_ task: URLSessionTask?, data: Data? = nil, response: URLResponse? = nil, error: Error? = nil) {
        let timing = lock.withLock { () -> (ContinuousClock.Instant, Duration, Duration, NetworkInspector.Stub?)? in
            guard !completed else { return nil }
            let end = ContinuousClock.now
            completed = true
            delayedTask = nil
            defer { stub = nil }
            guard !forwarded else { return nil }
            return (end, throttle.duration(until: end), mockDelay.duration(until: end), applied ? stub : nil)
        }
        guard let (end, globalWait, mockWait, appliedStub) = timing else { return }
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
                                       error: code, shape: schema, ruleID: confirmed ? appliedStub?.id : nil,
                                       ruleInstance: appliedStub?.instance, response: http,
                                       data: data ?? (confirmed ? appliedStub?.data : nil),
                                       end: end, throttle: globalWait, mockDelay: mockWait,
                                       deferLargeBody: Thread.isMainThread)
    }
}

private extension URLProtocol {
    // This property is local to the request copy, never an HTTP header.
    @objc dynamic func voly_request() -> NSURLRequest {
        let original = voly_request()
        guard !(self is VolyResponseProtocol), let task, let item = VolyTaskObservation.existing(task),
              let copy = original.mutableCopy() as? NSMutableURLRequest else { return original }
        item.markForwarding(copy)
        return copy.copy() as? NSURLRequest ?? original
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

/// Capture app delegate data without replacing the delegate, changing its
/// optional methods, consuming streams or starting another request. A weak
/// link is needed because task.delegate is nil for a session-level delegate.
/// Only install on a concrete app class that implements *both* callbacks.
/// Unsupported proxies and system classes retain ordinary KVO observation.
private final class DelegateDelivery {
    private weak var delegate: AnyObject?
    private init(_ delegate: AnyObject) { self.delegate = delegate }
    nonisolated(unsafe) private static var key: UInt8 = 0
    private static let installed = OSAllocatedUnfairLock(initialState: Set<ObjectIdentifier>())

    static func remember(_ task: URLSessionDataTask, session: URLSession) -> URLSessionDataTask {
        if let delegate = session.delegate {
            objc_setAssociatedObject(task, &key, DelegateDelivery(delegate), .OBJC_ASSOCIATION_RETAIN)
        }
        return task
    }

    static func observe(_ task: URLSessionTask) -> AnyObject? {
        guard task is URLSessionDataTask else { return nil }
        let link = objc_getAssociatedObject(task, &key) as? DelegateDelivery
        guard let delegate = task.delegate ?? link?.delegate as? URLSessionTaskDelegate,
              delegate is URLSessionDataDelegate, let type = object_getClass(delegate),
              let image = class_getImageName(type).map({ String(cString: $0) }),
              !image.contains("/System/Library/"), !image.contains("/usr/lib/") else { return nil }
        let ready = installed.withLock { classes in
            let id = ObjectIdentifier(type)
            if classes.contains(id) { return true }
            guard install(type) else { return false }
            classes.insert(id)
            return true
        }
        return ready ? delegate : nil
    }

    private static func install(_ type: AnyClass) -> Bool {
        let received = NSSelectorFromString("URLSession:dataTask:didReceiveData:")
        let completed = NSSelectorFromString("URLSession:task:didCompleteWithError:")
        guard let receiveMethod = class_getInstanceMethod(type, received),
              let completeMethod = class_getInstanceMethod(type, completed),
              let receiveABI = method_getTypeEncoding(receiveMethod),
              let completeABI = method_getTypeEncoding(completeMethod),
              strcmp(receiveABI, "v40@0:8@16@24@32") == 0, strcmp(completeABI, receiveABI) == 0 else { return false }
        typealias Receive = @convention(c) (AnyObject, Selector, URLSession, URLSessionDataTask, NSData) -> Void
        typealias Complete = @convention(c) (AnyObject, Selector, URLSession, URLSessionTask, NSError?) -> Void
        let originalReceive = unsafeBitCast(method_getImplementation(receiveMethod), to: Receive.self)
        let originalComplete = unsafeBitCast(method_getImplementation(completeMethod), to: Complete.self)
        // class_replaceMethod installs a local override for inherited methods.
        // The identity guard prevents double-counting a call to super.
        let onData: @convention(block) (AnyObject, URLSession, URLSessionDataTask, NSData) -> Void = {
            receiver, session, task, bytes in
            if object_getClass(receiver) === type, let item = VolyTaskObservation.existing(task),
               item.ownsDelegate(receiver), let ticket = item.start.ticket {
                NetworkInspector.shared.receive(bytes, response: task.response as? HTTPURLResponse, ticket: ticket)
            }
            originalReceive(receiver, received, session, task, bytes)
        }
        let onComplete: @convention(block) (AnyObject, URLSession, URLSessionTask, NSError?) -> Void = {
            receiver, session, task, error in
            if object_getClass(receiver) === type, let item = VolyTaskObservation.existing(task),
               item.ownsDelegate(receiver) {
                item.complete(task, error: error)
            }
            originalComplete(receiver, completed, session, task, error)
        }
        class_replaceMethod(type, received, imp_implementationWithBlock(onData), receiveABI)
        class_replaceMethod(type, completed, imp_implementationWithBlock(onComplete), completeABI)
        return true
    }
}

private extension URLSession {
    @objc dynamic func voly_delegateURL(_ url: NSURL?) -> URLSessionDataTask {
        DelegateDelivery.remember(voly_delegateURL(url), session: self)
    }

    @objc dynamic func voly_delegateRequest(_ request: NSURLRequest?) -> URLSessionDataTask {
        DelegateDelivery.remember(voly_delegateRequest(request), session: self)
    }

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

    @objc dynamic func voly_asyncDataURL(_ url: NSURL?, delegate: AnyObject?,
                                         completionHandler: TaskCallback?) -> URLSessionDataTask {
        guard let completionHandler else { return voly_asyncDataURL(url, delegate: delegate, completionHandler: nil) }
        let box = DataCompletion(completionHandler)
        let task = voly_asyncDataURL(url, delegate: delegate, completionHandler: box.result)
        box.task = task
        return task
    }

    @objc dynamic func voly_asyncDataRequest(_ request: NSURLRequest?, delegate: AnyObject?,
                                             completionHandler: TaskCallback?) -> URLSessionDataTask {
        guard let completionHandler else { return voly_asyncDataRequest(request, delegate: delegate, completionHandler: nil) }
        let box = DataCompletion(completionHandler)
        let task = voly_asyncDataRequest(request, delegate: delegate, completionHandler: box.result)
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
        guard let task, let item = VolyTaskObservation.existing(task), let stub = item.pendingStub() else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotLoadFromNetwork))
            return
        }
        if stub.delay == 0 { deliver(stub) }
        else {
            item.beginMockDelay()
            // A cancelled timer must not keep the response payload alive.
            let delivery = DispatchWorkItem { [weak self, weak item] in
                guard let self, let item, let pending = item.pendingStub() else { return }
                item.endMockDelay()
                self.deliver(pending)
            }
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + .milliseconds(stub.delay),
                                                                execute: delivery)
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
            var headers = stub.headers
            for (name, value) in ["Content-Type": "application/json", "Cache-Control": "no-store"]
                where !headers.keys.contains(where: { $0.caseInsensitiveCompare(name) == .orderedSame }) {
                headers[name] = value
            }
            headers["Content-Length"] = String(stub.data.count)
            guard let url = request.url,
                  let response = HTTPURLResponse(url: url, statusCode: stub.status, httpVersion: "HTTP/1.1",
                                                 headerFields: headers) else {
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

    override func stopLoading() {
        cancellation.withLock {
            stopped = true
            if let task { VolyTaskObservation.existing(task)?.endMockDelay() }
        }
    }
}
#endif
