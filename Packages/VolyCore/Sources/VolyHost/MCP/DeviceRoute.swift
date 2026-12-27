import Foundation

/// GPX import is shared by the Inspector and the RPC endpoint. Only coordinates
/// are extracted. Names, notes and external links are not sent to the device.
public enum DeviceRoute {
    public static func distanceInMeters(points: JSONValue) throws -> Double {
        let path = try LabCoordinate.route(Arguments(["points": points]))
        return zip(path, path.dropFirst()).reduce(0) { $0 + $1.0.distance(to: $1.1) }
    }

    public static func waypoints(gpx: Data) throws -> JSONValue {
        guard gpx.count <= 1_048_576, let text = String(data: gpx, encoding: .utf8), !text.contains("\0"),
              !text.contains("<!DOCTYPE"), !text.contains("<!ENTITY") else {
            throw GPXError("Choose a UTF-8 GPX file up to 1 MB without XML entities.")
        }
        let parser = XMLParser(data: gpx)
        let reader = GPXReader()
        parser.shouldProcessNamespaces = true
        parser.shouldResolveExternalEntities = false
        parser.externalEntityResolvingPolicy = .never
        parser.delegate = reader
        guard parser.parse(), parser.parserError == nil, reader.isGPX else {
            throw GPXError("Invalid GPX. Check the coordinates and use at most 500 track or route points.")
        }
        let points = reader.path.isEmpty ? reader.pins : reader.path
        guard points.count >= 2 else { throw GPXError("A route needs at least two points.") }
        return .array(points)
    }

    private struct GPXError: LocalizedError {
        let message: String
        init(_ message: String) { self.message = message }
        var errorDescription: String? { message }
    }

    private final class GPXReader: NSObject, XMLParserDelegate {
        var isGPX = false
        var path: [JSONValue] = []
        var pins: [JSONValue] = []

        func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?,
                    qualifiedName: String?, attributes: [String: String]) {
            if !isGPX {
                if name != "gpx" { parser.abortParsing() }
                isGPX = true
                return
            }
            guard ["trkpt", "rtept", "wpt"].contains(name) else { return }
            guard let lat = attributes["lat"].flatMap(Double.init), let lon = attributes["lon"].flatMap(Double.init),
                  (-90...90).contains(lat), (-180...180).contains(lon), path.count + pins.count < 500 else {
                parser.abortParsing()
                return
            }
            let point: JSONValue = [.double(lat), .double(lon)]
            if name == "wpt" { pins.append(point) } else { path.append(point) }
        }
    }
}

struct LabCoordinate: Sendable {
    let lat: Double
    let lon: Double

    init(_ lat: Double?, _ lon: Double?) throws {
        guard let lat, let lon, (-90...90).contains(lat), (-180...180).contains(lon) else {
            throw ToolError("Use latitude from −90 to 90 and longitude from −180 to 180.")
        }
        self.lat = lat
        self.lon = lon
    }

    var pair: String { "\(lat),\(lon)" }

    func distance(to other: Self) -> Double {
        let rad = Double.pi / 180
        let dx = (other.lon - lon).remainder(dividingBy: 360)
        let dy = other.lat - lat
        let h = pow(sin(dy * rad / 2), 2) + cos(lat * rad) * cos(other.lat * rad) * pow(sin(dx * rad / 2), 2)
        return 12_742_000 * asin(sqrt(min(1, max(0, h))))
    }

    static func route(_ input: Arguments) throws -> [Self] {
        var list = input.raw["points"]
        if let gpx = input.raw["gpx"] {
            guard list == nil, let text = gpx.stringValue else { throw ToolError("Use either points or a GPX string.") }
            do { list = try DeviceRoute.waypoints(gpx: Data(text.utf8)) }
            catch { throw ToolError(error.localizedDescription) }
        }
        guard let pairs = list?.arrayValue, (2...500).contains(pairs.count) else {
            throw ToolError("Supply 2–500 [latitude, longitude] pairs.")
        }
        return try pairs.map {
            guard let coords = $0.arrayValue, coords.count == 2 else { throw ToolError("Expected [latitude, longitude].") }
            return try Self(coords[0].doubleValue, coords[1].doubleValue)
        }
    }

    /// Plan equally spaced samples before starting playback so an invalid
    /// or excessively long route can never leave a partial location change.
    static func samples(_ points: [Self], metersPerSecond: Double) throws -> [(seconds: Double, point: Self)] {
        guard let start = points.first else { throw ToolError("The route is empty.") }
        var samples = [(0.0, start)]
        var elapsed = 0.0
        for (a, b) in zip(points, points.dropFirst()) {
            let dx = (b.lon - a.lon).remainder(dividingBy: 360)
            let dy = b.lat - a.lat
            let duration = a.distance(to: b) / metersPerSecond
            guard elapsed + duration <= 60 else {
                throw ToolError("Android playback is limited to 60 seconds. Shorten the route or increase speed.")
            }
            var t = (samples.last?.0 ?? 0) + 0.5
            while t < elapsed + duration {
                let progress = (t - elapsed) / duration
                let lon = (a.lon + progress * dx).remainder(dividingBy: 360)
                samples.append((t, try Self(a.lat + progress * dy, lon)))
                t += 0.5
            }
            elapsed += duration
        }
        if let end = points.last { samples.append((elapsed, end)) }
        return samples
    }
}
