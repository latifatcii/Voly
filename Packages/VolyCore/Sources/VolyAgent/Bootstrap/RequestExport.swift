#if targetEnvironment(simulator) || os(macOS)
import Foundation
#if !VOLY_UNIFIED_BUILD
import VolyProtocol
#endif

/// Only the ticket travels with a task. An opt-in delegate transfer may
/// temporarily accumulate bounded chunks until the complete body can be
/// sanitized. Pending chunks are never readable from the trace or details.
/// All mutations use the inspector's lock, including the expiry callback.
struct RequestExport {
    private struct Entry {
        let ticket: UUID
        var event: Int?
        var request: [String: Any] = [:]
        var response: [String: Any]?
        var chunks: Data?
        var omission: String?
    }

    let host: String
    let expiry: ContinuousClock.Instant
    let includeResponse: Bool
    private var entries: [Entry] = []

    init(host: String, seconds: Int, includeResponse: Bool = false) {
        self.host = host
        self.includeResponse = includeResponse
        expiry = .now.advanced(by: .seconds(seconds))
    }

    mutating func reserve(for target: String) -> UUID? {
        guard target == host, expiry > .now else { return nil }
        let ticket = UUID()
        if entries.count == 20 { entries.removeFirst() }
        entries.append(Entry(ticket: ticket))
        return ticket
    }

    mutating func stage(_ ticket: UUID, _ request: [String: Any]) {
        guard let index = entries.firstIndex(where: { $0.ticket == ticket }) else { return }
        entries[index].request = request
    }

    func acceptsResponse(_ ticket: UUID) -> Bool {
        includeResponse && expiry > .now && entries.contains { $0.ticket == ticket }
    }

    mutating func append(_ data: NSData, response: HTTPURLResponse?, ticket: UUID) {
        guard includeResponse, expiry > .now,
              let index = entries.firstIndex(where: { $0.ticket == ticket && $0.event == nil }),
              entries[index].omission == nil else { return }
        guard let response, response.url?.host?.lowercased() == host,
              let mime = response.mimeType?.lowercased(),
              mime == "application/json" || mime.hasSuffix("+json") || mime == "text/plain"
                || mime == "application/x-www-form-urlencoded" else {
            entries[index].chunks = nil
            entries[index].omission = "Unsupported or out-of-scope delegate response."
            return
        }
        let limit = 256 * 1024
        guard data.length <= limit - (entries[index].chunks?.count ?? 0) else {
            entries[index].chunks = nil
            entries[index].omission = "Body exceeds 256 KiB."
            return
        }
        if entries[index].chunks == nil { entries[index].chunks = Data() }
        entries[index].chunks?.append(data as Data)
    }

    mutating func takeChunks(_ ticket: UUID) -> (Data?, String?) {
        guard let index = entries.firstIndex(where: { $0.ticket == ticket }) else { return (nil, nil) }
        defer { entries[index].chunks = nil }
        return (entries[index].chunks, entries[index].omission)
    }

    mutating func complete(_ ticket: UUID, event: Int, response: [String: Any]?) {
        guard expiry > .now, let index = entries.firstIndex(where: { $0.ticket == ticket }) else { return }
        entries[index].chunks = nil
        entries[index].event = event
        if includeResponse { entries[index].response = response }
    }

    mutating func discard(_ ticket: UUID) { entries.removeAll { $0.ticket == ticket } }
    mutating func discard(_ event: Int) { entries.removeAll { $0.event == event } }
    var ids: [Int] { entries.compactMap(\.event) }

    func request(_ id: Int) -> [String: Any]? {
        guard var request = entries.first(where: { $0.event == id })?.request else { return nil }
        // Never offer a command that silently drops part of the request.
        if let omission = request["omitted"] as? String { return ["error": omission] }
        if request["mime"] as? String == "text/plain", request["body"] != nil {
            return ["error": "Only JSON and form request bodies can be exported."]
        }
        request.removeValue(forKey: "mime")
        return request
    }

    func details(_ id: Int) -> [String: Any]? {
        guard includeResponse, let entry = entries.first(where: { $0.event == id }),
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
