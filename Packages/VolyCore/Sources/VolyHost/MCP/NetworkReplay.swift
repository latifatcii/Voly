import Foundation
import VolyProtocol

/// Repeat from the Mac in an isolated session. No cookie jar, credentials,
/// redirects, persistent cache or implicit follow-up to authentication challenges.
enum NetworkReplay {
    private final class Delegate: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            completionHandler(nil)
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                        completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
            let trust = challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust
            completionHandler(trust ? .performDefaultHandling : .rejectProtectionSpace, nil)
        }
    }

    static func draft(_ request: JSONValue, args: Arguments) throws -> JSONValue {
        let input = args.raw
        let method = (input["method"] ?? request["method"])?.stringValue?.uppercased() ?? ""
        guard ["GET","HEAD","POST","PATCH","PUT","DELETE","OPTIONS"].contains(method),
              let original = request["url"]?.stringValue.flatMap(URL.init(string:)),
              let url = (input["url"] ?? request["url"])?.stringValue, url.utf8.count <= 8192,
              let target = URL(string: url, encodingInvalidCharacters: false),
              let scheme = target.scheme?.lowercased(), ["http", "https"].contains(scheme),
              scheme == original.scheme?.lowercased(), let host = target.host(), !host.isEmpty,
              host.lowercased() == original.host()?.lowercased(), target.port == original.port,
              target.user() == nil, target.password() == nil, target.fragment() == nil else {
            throw ToolError("Choose a valid HTTP method and URL on the captured scheme, host and port, without credentials or fragment.")
        }
        let headers = try NetworkFields.map(input["headers"] ?? request["headers"], headers: true, request: true)
        var result: [String: JSONValue] = ["method": .string(method), "url": .string(url), "headers": .object(headers)]
        guard request["omitted"] == nil || input["body"]?.stringValue != nil else {
            throw ToolError("The original body was omitted. Specify the replacement body explicitly.")
        }
        if let value = input["body"] ?? request["body"] {
            guard let body = value.stringValue, body.utf8.count <= HTTPRedaction.maxBody, !body.contains("\0"),
                  body.isEmpty || !["GET", "HEAD"].contains(method) else {
                throw ToolError("Use a text body up to 5 MiB. GET and HEAD require an empty body.")
            }
            if !body.isEmpty { result["body"] = value }
        }
        return .object(result)
    }

    static func send(_ draft: JSONValue) async throws -> JSONValue {
        guard let address = draft["url"]?.stringValue, let url = URL(string: address), let host = url.host else {
            throw ToolError("Invalid URL.")
        }
        var request = URLRequest(url: url)
        request.httpMethod = draft["method"]?.stringValue
        request.httpBody = draft["body"]?.stringValue.map { Data($0.utf8) }
        for (key, value) in draft["headers"]?.objectValue ?? [:] { request.setValue(value.stringValue, forHTTPHeaderField: key) }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCredentialStorage = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        configuration.timeoutIntervalForResource = 15
        let session = URLSession(configuration: configuration, delegate: Delegate(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        do {
            try Task.checkCancellation()
            let (stream, response) = try await session.bytes(for: request)
            guard let http = response as? HTTPURLResponse else { throw ToolError("Non-HTTP response.") }
            var data = Data()
            for try await byte in stream {
                data.append(byte)
                if data.count > HTTPRedaction.maxBody { throw ToolError("Repeat response exceeds 5 MiB.") }
            }
            var fields = HTTPRedaction.response(http, host: host.lowercased(), data: data, status: http.statusCode, failed: false, bodyLimit:HTTPRedaction.maxBody, headerLimit:HTTPRedaction.detailHeaders)
            // Keep a large Unicode body out of the Foundation dictionary writer.
            let text = fields.removeValue(forKey:"body") as? String
            var result = try JSONValue.parse(JSONSerialization.data(withJSONObject:fields)).objectValue ?? [:]
            result["body"] = text.map(JSONValue.string)
            return .object(result)
        } catch let problem as ToolError { throw problem } catch {
            throw ToolError("Repeat failed (code \((error as NSError).code)). Check connectivity from this Mac before trying again.")
        }
    }
}
