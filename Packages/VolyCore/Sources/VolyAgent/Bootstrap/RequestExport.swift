#if targetEnvironment(simulator) || os(macOS)
import Foundation
#if !VOLY_UNIFIED_BUILD
import VolyProtocol
#endif

/// Only the ticket travels with a task. Opt-in delegate chunks and bodies
/// awaiting redaction are charged against the capture budget. Neither is
/// readable from the trace, cURL or details.
/// All mutations use the inspector's lock, including the expiry callback.
struct RequestExport {
    private struct Entry {
        let ticket: UUID
        let host: String
        var event: Int?
        var pinned = false
        var summary: [String:Any]?
        var request: [String: Any] = [:]
        var response: [String: Any]?
        var pendingRequest: Data?
        var pendingResponse: Data?
        var pending: Bool { pendingRequest != nil || pendingResponse != nil }
        var chunks: Data?
        var received = 0
        var omission: String?
        var cost = RequestExport.entryCost
    }

    private static let entryCost = 3072 // fixed metadata, including the retained masked summary
    let captureID = UUID().uuidString
    let hosts: [String]
    var host: String { hosts[0] }
    let expiry: ContinuousClock.Instant
    let includeResponse: Bool
    let bodyLimit, capacity, perHost, budget: Int
    private var entries: [Entry] = []
    private(set) var evicted: [Int] = []
    private(set) var rejected = 0
    var retained: Int { entries.reduce(0) { $0 + $1.cost } }
    var pins: [Int] { entries.filter(\.pinned).compactMap(\.event) }

    init(host: String, seconds: Int, includeResponse: Bool = false, hosts: [String]? = nil,
         capacity: Int = 20, perHost: Int = 20, budget: Int = 16 << 20, bodyLimit: Int = 16 * 1024) {
        self.hosts = hosts ?? [host]
        self.includeResponse = includeResponse
        self.capacity = capacity
        self.perHost = perHost
        self.budget = budget
        self.bodyLimit = bodyLimit
        expiry = .now.advanced(by: .seconds(seconds))
    }

    private mutating func evict(_ index: Int) {
        if let id = entries.remove(at: index).event {
            evicted.append(id)
            if evicted.count > 512 { evicted.removeFirst() }
        } else { rejected += 1 }
    }

    private mutating func makeRoom(_ extra: Int, protecting ticket: UUID? = nil) -> Bool {
        var needed = retained + extra - budget
        guard needed > 0 else { return true }
        var victims = [Int]()
        for index in entries.indices where !entries[index].pinned && entries[index].ticket != ticket {
            needed -= entries[index].cost
            victims.append(index)
            if needed <= 0 { break }
        }
        guard needed <= 0 else { return false }
        for index in victims.reversed() { evict(index) }
        return true
    }

    mutating func reserve(for target: String) -> UUID? {
        guard hosts.contains(target), expiry > .now else { return nil }
        let full = entries.lazy.filter { $0.host == target }.count >= perHost
        if full || entries.count >= capacity {
            guard let index = entries.firstIndex(where: { !$0.pinned && (!full || $0.host == target) }) else {
                rejected += 1
                return nil
            }
            evict(index)
        }
        guard makeRoom(Self.entryCost) else { rejected += 1; return nil }
        let ticket = UUID()
        entries.append(Entry(ticket:ticket, host:target))
        return ticket
    }

    // Only keep a small masked summary once its slot leaves the independent
    // trace ring. Do not retain optional schemas or any HTTP details here.
    mutating func preserve(_ event: [String:Any]) {
        guard includeResponse, let id = event["id"] as? Int,
              let i = entries.firstIndex(where: { $0.event == id }) else { return }
        var summary = event
        summary["shape"] = nil
        entries[i].summary = summary
    }

    var retainedEvents: [[String:Any]] {
        entries.compactMap(\.summary).sorted { ($0["id"] as? Int ?? 0) < ($1["id"] as? Int ?? 0) }
    }

    mutating func pin(_ event: Int, _ pinned: Bool) -> Bool {
        guard includeResponse, expiry > .now, let i = entries.firstIndex(where: { $0.event == event }) else { return false }
        entries[i].pinned = pinned
        return true
    }

    // Charge actual retained UTF-8 bytes and header overhead, not wire lengths.
    private static func cost(_ message: [String: Any]) -> Int {
        var bytes = 0
        for value in message.values {
            if let value = value as? String { bytes += value.utf8.count }
            else if let dictionary = value as? [String:String] {
                for (k,v) in dictionary { bytes += 96 + k.utf8.count + v.utf8.count }
            }
        }
        return bytes
    }

    private mutating func store(_ message: [String:Any], ticket: UUID, request: Bool, source: Data? = nil) {
        guard expiry > .now, entries.contains(where: { $0.ticket == ticket }) else { return }
        var message = message
        var pending: Data?
        if message.removeValue(forKey: "pending_redaction") as? Bool == true {
            if includeResponse, let source, source.count <= bodyLimit, source.count == message["original_bytes"] as? Int {
                pending = source
            } else { message["omitted"] = "Body unavailable for redaction." }
        }
        var bytes = Self.cost(message) + (pending?.count ?? 0)
        if !makeRoom(bytes, protecting: ticket) {
            pending = nil
            message.removeValue(forKey: "body")
            message.removeValue(forKey: "body_bytes")
            message["omitted"] = "Capture memory budget of \(budget) bytes exhausted. Unpin entries or raise the budget."
            bytes = Self.cost(message)
            if !makeRoom(bytes, protecting:ticket) {
                message = ["omitted":"Capture memory budget exhausted."]
                bytes = 0 // charged in the fixed entry allowance
            }
        }
        guard let i = entries.firstIndex(where: { $0.ticket == ticket }) else { return }
        // Isolate the bytes from app-owned storage, including bridged
        // NSMutableData and slices backed by a larger allocation.
        let isolated = pending?.withUnsafeBytes { Data($0) }
        if request {
            entries[i].request = message
            entries[i].pendingRequest = isolated
        } else {
            entries[i].response = message
            entries[i].pendingResponse = isolated
        }
        entries[i].cost += bytes
    }

    mutating func stage(_ ticket: UUID, _ request: [String: Any], source: Data? = nil) {
        store(request, ticket: ticket, request: true, source: source)
    }

    struct Redaction {
        let ticket: UUID
        let request: Bool
        let data: Data
        let mime: String
        let limit: Int
    }

    // One consumer. Keep the bytes charged until commit, expiry or eviction.
    func nextRedaction() -> Redaction? {
        guard expiry > .now, let entry = entries.first(where: \.pending),
              let bytes = entry.pendingRequest ?? entry.pendingResponse else { return nil }
        let request = entry.pendingRequest != nil
        let metadata = request ? entry.request : entry.response
        return Redaction(ticket: entry.ticket, request: request, data: bytes,
                         mime: metadata?["mime"] as? String ?? "", limit: bodyLimit)
    }

    mutating func commit(_ job: Redaction, fields: [String: Any]) {
        guard expiry > .now, let i = entries.firstIndex(where: { $0.ticket == job.ticket }),
              let pending = job.request ? entries[i].pendingRequest : entries[i].pendingResponse,
              let metadata = job.request ? entries[i].request : entries[i].response else { return }
        entries[i].cost -= pending.count + Self.cost(metadata)
        store(metadata.merging(fields) { _, new in new }, ticket: job.ticket, request: job.request)
    }

    func acceptsResponse(_ ticket: UUID) -> Bool {
        includeResponse && expiry > .now && entries.contains { $0.ticket == ticket }
    }

    mutating func append(_ data: NSData, response: HTTPURLResponse?, ticket: UUID) {
        guard includeResponse, expiry > .now,
              let i = entries.firstIndex(where: { $0.ticket == ticket && $0.event == nil }) else { return }
        entries[i].received += data.length
        guard entries[i].omission == nil else { return }
        let reason: String?
        let mime = response?.mimeType?.lowercased() ?? ""
        if response?.url?.host?.lowercased() != entries[i].host ||
            !(mime == "application/json" || mime.hasSuffix("+json") || mime == "text/plain" || mime == "application/x-www-form-urlencoded") {
            reason = "Unsupported or out-of-scope delegate response."
        } else if entries[i].received > bodyLimit { reason = "Body exceeds \(bodyLimit) bytes." }
        else if !makeRoom(data.length, protecting:ticket) { reason = "Capture budget of \(budget) bytes exhausted." }
        else { reason = nil }
        guard let index = entries.firstIndex(where: { $0.ticket == ticket }) else { return }
        if let reason {
            let released = entries[index].chunks?.count ?? 0
            entries[index].cost -= released
            entries[index].chunks = nil
            entries[index].omission = reason
        } else {
            if entries[index].chunks == nil { entries[index].chunks = Data() }
            entries[index].chunks?.append(data as Data)
            entries[index].cost += data.length
        }
    }

    mutating func takeChunks(_ ticket: UUID) -> (Data?, String?, Int, Int) {
        guard let i = entries.firstIndex(where: { $0.ticket == ticket }) else { return (nil,nil,0,0) }
        let data = entries[i].chunks
        entries[i].chunks = nil
        entries[i].cost -= data?.count ?? 0
        return (data,entries[i].omission,bodyLimit,entries[i].received)
    }

    mutating func complete(_ ticket: UUID, event: Int, response: [String: Any]?, source: Data? = nil,
                           cancelled: Bool = false) {
        guard expiry > .now, let index = entries.firstIndex(where: { $0.ticket == ticket }) else { return }
        entries[index].event = event
        if cancelled, let pending = entries[index].pendingRequest {
            let reason = "Request cancelled before redaction finished."
            entries[index].cost -= pending.count - reason.utf8.count
            entries[index].pendingRequest = nil
            entries[index].request["omitted"] = reason
        }
        if includeResponse, let response { store(response, ticket:ticket, request:false, source:source) }
    }

    mutating func discard(_ ticket: UUID) { entries.removeAll { $0.ticket == ticket } }
    mutating func discard(_ event: Int) { entries.removeAll { $0.event == event } }
    var ids: [Int] { entries.compactMap { $0.pending ? nil : $0.event } }
    var pendingIDs: [Int] { entries.compactMap { $0.pending ? $0.event : nil } }

    func request(_ id: Int) -> [String: Any]? {
        guard var request = entries.first(where: { $0.event == id && !$0.pending })?.request else { return nil }
        // Never offer a command that silently drops part of the request.
        if let omission = request["omitted"] as? String { return ["error": omission] }
        if request["mime"] as? String == "text/plain", request["body"] != nil {
            return ["error": "Only JSON and form request bodies can be exported."]
        }
        request.removeValue(forKey: "mime")
        return request
    }

    func details(_ id: Int) -> [String: Any]? {
        guard includeResponse, let entry = entries.first(where: { $0.event == id && !$0.pending }),
              let response = entry.response else { return nil }
        return ["id": id, "request": entry.request, "response": response]
    }

    static func sensitive(_ key: String) -> Bool { HTTPRedaction.sensitive(key) }
    static func sensitiveValue(_ value: String) -> Bool { HTTPRedaction.sensitiveValue(value) }

    static func sanitized(_ request: URLRequest, upload: Bool, includeResponse: Bool = false) -> [String: Any] {
        HTTPRedaction.sanitized(request, upload: upload, includeResponse: includeResponse)
    }

    static func response(_ http: HTTPURLResponse?, host: String, data: Data?, status: Int, failed: Bool) -> [String: Any] {
        HTTPRedaction.response(http, host: host, data: data, status: status, failed: failed)
    }
}
#endif
