import Foundation

/// Treat agent output as untrusted input even when the command will only be copied.
/// -q disables local curlrc, --globoff prevents extra transfers. --data-raw keeps
/// a leading @ literal. Header names must not allow curl's @filename syntax.
enum CurlCommand {
    static func render(_ request: JSONValue) throws -> String {
        func quote(_ value: String) -> String {
            "'" + value.replacingOccurrences(of: "'", with: "'\\''", options: .literal) + "'"
        }
        let invalid = ToolError("This request cannot be represented safely as cURL.")
        guard let method = request["method"]?.stringValue,
              method.range(of: #"^[A-Z]{1,16}\z"#, options: .regularExpression) != nil,
              let url = request["url"]?.stringValue,
              let parts = URLComponents(string: url), ["http", "https"].contains(parts.scheme?.lowercased()),
              parts.host?.isEmpty == false, parts.user == nil, parts.password == nil,
              url.rangeOfCharacter(from: .controlCharacters) == nil,
              let headers = request["headers"]?.objectValue else { throw invalid }
        var args = ["curl -q --globoff --path-as-is --proto '=http,https'", "--request " + quote(method), "--url " + quote(url)]
        for name in headers.keys.sorted() {
            guard name.range(of: #"^[a-zA-Z0-9!#$%&'*+.^_`|~-]+\z"#, options: .regularExpression) != nil,
                  let value = headers[name]?.stringValue, value.rangeOfCharacter(from: .controlCharacters) == nil else { throw invalid }
            args.append("--header " + quote(name + (value.isEmpty ? ";" : ": " + value)))
        }
        var pipe = ""
        if let body = request["body"]?.stringValue {
            guard !body.contains("\0") else { throw invalid }
            // A multi-megabyte command argument exceeds execve's argv limit.
            // The macOS shells provide printf as a builtin. The fixed format
            // leaves percent signs, leading @ and trailing newlines literal.
            if body.utf8.count > 64 * 1024 {
                pipe = "printf '%s' " + quote(body) + " | "
                args.append("--data-binary @-")
            } else { args.append("--data-raw " + quote(body)) }
        }
        return pipe + args.joined(separator: " \\\n  ")
    }
}
