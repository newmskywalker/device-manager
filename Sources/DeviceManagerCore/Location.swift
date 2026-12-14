import Foundation

public struct LocationPreset: Identifiable, Hashable, Sendable {
    public var name: String
    public var coordinate: Coordinate
    public var id: String { name }

    /// The same city presets Device Hub offers.
    public static let all: [LocationPreset] = [
        .init(name: "Berlin, Germany", coordinate: .init(latitude: 52.5200, longitude: 13.4050)),
        .init(name: "Cupertino, CA, USA", coordinate: .init(latitude: 37.3349, longitude: -122.0090)),
        .init(name: "Hong Kong, China", coordinate: .init(latitude: 22.2793, longitude: 114.1628)),
        .init(name: "Johannesburg, South Africa", coordinate: .init(latitude: -26.2041, longitude: 28.0473)),
        .init(name: "London, England", coordinate: .init(latitude: 51.5074, longitude: -0.1278)),
        .init(name: "Mexico City, Mexico", coordinate: .init(latitude: 19.4326, longitude: -99.1332)),
        .init(name: "Mumbai, India", coordinate: .init(latitude: 19.0760, longitude: 72.8777)),
        .init(name: "New York, NY, USA", coordinate: .init(latitude: 40.7128, longitude: -74.0060)),
        .init(name: "Paris, France", coordinate: .init(latitude: 48.8566, longitude: 2.3522)),
        .init(name: "Rio de Janeiro, Brazil", coordinate: .init(latitude: -22.9068, longitude: -43.1729)),
        .init(name: "San Francisco, CA, USA", coordinate: .init(latitude: 37.7749, longitude: -122.4194)),
        .init(name: "Sydney, Australia", coordinate: .init(latitude: -33.8688, longitude: 151.2093)),
        .init(name: "Tokyo, Japan", coordinate: .init(latitude: 35.6762, longitude: 139.6503)),
        .init(name: "Warsaw, Poland", coordinate: .init(latitude: 52.2297, longitude: 21.0122)),
    ]
}

public struct RoutePoint: Hashable, Sendable {
    public var coordinate: Coordinate
    public var time: Date?
    public init(coordinate: Coordinate, time: Date? = nil) {
        self.coordinate = coordinate
        self.time = time
    }
}

/// Parses waypoints, route points and track points from GPX files.
public final class GPXParser: NSObject, XMLParserDelegate {
    private var points: [RoutePoint] = []
    private var current: Coordinate?
    private var currentTime: Date?
    private var text = ""
    private let dateFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()
    private let plainFormatter = ISO8601DateFormatter()

    public static func parse(_ data: Data) throws -> [RoutePoint] {
        let delegate = GPXParser()
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        guard parser.parse() else {
            throw DeviceManagerError("The GPX file couldn't be read.", recovery: parser.parserError?.localizedDescription)
        }
        guard !delegate.points.isEmpty else { throw DeviceManagerError("The GPX file doesn't contain any points.") }
        return delegate.points
    }

    public func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                       qualifiedName qName: String?, attributes: [String: String] = [:]) {
        text = ""
        if ["wpt", "rtept", "trkpt"].contains(elementName),
           let lat = attributes["lat"].flatMap(Double.init), let lon = attributes["lon"].flatMap(Double.init) {
            current = Coordinate(latitude: lat, longitude: lon)
            currentTime = nil
        }
    }

    public func parser(_ parser: XMLParser, foundCharacters string: String) { text += string }

    public func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?,
                       qualifiedName qName: String?) {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        switch elementName {
        case "ele": current?.altitude = Double(value)
        case "time": currentTime = dateFormatter.date(from: value) ?? plainFormatter.date(from: value)
        case "wpt", "rtept", "trkpt":
            if let current { points.append(RoutePoint(coordinate: current, time: currentTime)) }
            current = nil
        default: break
        }
    }
}

/// Plays a route by sending interpolated locations to a device about once a second.
public enum RoutePlayer {
    /// Delay before each point: from timestamps when present, otherwise by distance at `speed` m/s.
    public static func schedule(_ points: [RoutePoint], speed: Double = 13.9) -> [(RoutePoint, TimeInterval)] {
        var result: [(RoutePoint, TimeInterval)] = []
        for (index, point) in points.enumerated() {
            if index == 0 { result.append((point, 0)); continue }
            let previous = points[index - 1]
            if let t0 = previous.time, let t1 = point.time, t1 > t0 {
                result.append((point, min(t1.timeIntervalSince(t0), 30)))
            } else {
                let meters = distance(previous.coordinate, point.coordinate)
                result.append((point, max(0.2, min(meters / speed, 30))))
            }
        }
        return result
    }

    public static func play(_ points: [RoutePoint], loop: Bool = false,
                            send: @escaping @Sendable (Coordinate) async throws -> Void) async throws {
        repeat {
            for (point, delay) in schedule(points) {
                if delay > 0 { try await Task.sleep(for: .seconds(delay)) }
                try Task.checkCancellation()
                try await send(point.coordinate)
            }
        } while loop && !Task.isCancelled
    }

    /// Great-circle distance in meters.
    public static func distance(_ a: Coordinate, _ b: Coordinate) -> Double {
        let r = 6_371_000.0
        let dLat = (b.latitude - a.latitude) * .pi / 180
        let dLon = (b.longitude - a.longitude) * .pi / 180
        let lat1 = a.latitude * .pi / 180
        let lat2 = b.latitude * .pi / 180
        let h = sin(dLat / 2) * sin(dLat / 2) + cos(lat1) * cos(lat2) * sin(dLon / 2) * sin(dLon / 2)
        return 2 * r * asin(min(1, sqrt(h)))
    }
}
