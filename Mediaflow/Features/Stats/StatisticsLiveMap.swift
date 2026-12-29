import Foundation
import simd

/// Only coarse areas leave the plugin. A missing area never implies a local connection.
nonisolated struct StatisticsGeoArea: Decodable, Equatable, Sendable {
    let state: String
    let region: String?
    let latitude: Double?
    let longitude: Double?
    let radiusKm: Int?
    var provider: String?

    struct Point: Hashable, Sendable {
        let latitude: Double
        let longitude: Double
    }

    var point: Point? {
        guard state == "region", let region, !region.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let latitude, (-90...90).contains(latitude), let longitude, (-180...180).contains(longitude),
              provider == "dbip" ? radiusKm == nil : radiusKm.map({ (25...20_008).contains($0) }) == true
        else { return nil }
        return .init(latitude: (latitude * 10).rounded() / 10, longitude: (longitude * 10).rounded() / 10)
    }

    var title: String {
        if let region, point != nil {
            // GeoIP can append a district to the city. Keep the original data for session matching.
            guard region.contains("(") else { return region }
            return region.replacingOccurrences(
                of: #"(?<=\S)\s+\([^()]+\)(?=,\s*[A-Za-z]{2}$|$)"#, with: "", options: .regularExpression
            )
        }
        if state == "vpn" { return "VPN" }
        if state == "local" { return String(localized: "stats.network.local") }
        return String(localized: "stats.network.noLocation")
    }

    var symbol: String {
        if point != nil { return "mappin.and.ellipse" }
        if state == "vpn" { return "lock.shield" }
        return state == "local" ? "network" : "location.slash"
    }
}

/// The part of MapKit's logarithmic zoom range where the horizon comes into view.
nonisolated enum StatisticsWorldZoom {
    static let mapSpan = 0.22
    static let globeSpan = 0.50

    static func progress(span: Double) -> Double {
        guard span > mapSpan else { return 0 }
        guard span < globeSpan else { return 1 }
        return log(span / mapSpan) / log(globeSpan / mapSpan)
    }

    static func blend(_ value: Double) -> Double {
        let t = min(1, max(0, value))
        return t * t * (3 - 2 * t)
    }

    static func focus(from: StatisticsGeoArea.Point, to: StatisticsGeoArea.Point, progress: Double) -> StatisticsGeoArea.Point {
        let t = blend(1 - progress)
        var delta = to.longitude - from.longitude
        delta -= 360 * (delta / 360).rounded()
        let lon = from.longitude + delta * t
        return .init(latitude: from.latitude + (to.latitude - from.latitude) * t,
                     longitude: lon - 360 * floor((lon + 180) / 360))
    }
}

/// One camera projects both coastlines and viewers, from a flat Mercator map to a hemisphere.
nonisolated struct StatisticsGlobeProjection {
    typealias Point = StatisticsGeoArea.Point
    let center: Point
    let origin: CGPoint
    let radius: Double
    private let basis: simd_double3x3
    private let flatCenter: SIMD2<Double>
    private let flatWeight: Double
    private let latitudeScale: Double
    private let rotation: SIMD2<Double>
    private let mapScale: Double

    struct Vertex {
        let vector: SIMD3<Double>
        let flat: SIMD2<Double>

        init(_ point: Point) {
            vector = StatisticsGlobeProjection.unit(point)
            let latitude = min(85.05113, max(-85.05113, point.latitude))
            flat = [point.longitude * .pi / 180, -asinh(tan(latitude * .pi / 180))]
        }
    }

    static func unit(_ point: Point) -> SIMD3<Double> {
        let lat = point.latitude * .pi / 180, lon = point.longitude * .pi / 180
        return [cos(lat) * sin(lon), sin(lat), cos(lat) * cos(lon)]
    }

    init(center: Point, size: CGSize, progress: Double = 1, heading: Double = 0,
         mapSpan: Double = StatisticsWorldZoom.mapSpan) {
        self.center = center
        origin = CGPoint(x: size.width / 2, y: size.height / 2)
        let t = max(0, min(1, progress))
        // Stay close to Mercator while both the native map and the coastline are visible.
        let curvature = StatisticsWorldZoom.blend(t * sqrt(t))
        let globeRadius = max(1, min(size.width, size.height) * 0.427)
        latitudeScale = max(0.085, cos(center.latitude * .pi / 180))
        // Match the native map's scale at the start, then gradually pull back past the horizon.
        let mapRadius = max(globeRadius, max(size.width, size.height) / (mapSpan * 2 * .pi * latitudeScale))
        mapScale = mapRadius / globeRadius
        radius = mapRadius * pow(globeRadius / mapRadius, curvature)
        flatCenter = Vertex(center).flat
        flatWeight = 1 - curvature
        let angle = -(heading > 180 ? heading - 360 : heading) * flatWeight * .pi / 180
        rotation = [cos(angle), sin(angle)]
        let forward = Self.unit(center)
        let lon = center.longitude * .pi / 180
        let east = SIMD3<Double>(cos(lon), 0, -sin(lon))
        basis = .init(rows: [east, -simd_cross(forward, east), forward])
    }

    /// Invert the radius interpolation and smoothstep so that pinching by 1.5x
    /// actually grows the sphere by 1.5x, regardless of latitude or aspect ratio.
    func progress(magnification: Double) -> Double {
        guard magnification > 1 else { return 1 }
        guard magnification < mapScale else { return 0 }
        let fraction = log(magnification) / log(mapScale)
        let inverse = 0.5 + sin(asin(1 - 2 * fraction) / 3)
        return pow(inverse, 2.0 / 3.0)
    }

    func project(_ vertex: Vertex) -> SIMD3<Double> { basis * vertex.vector }

    // Keep a whole coastline patch on the same side of the date line.
    func wrapOffset(for vertex: Vertex) -> Double {
        ((flatCenter.x - vertex.flat.x) / (2 * .pi)).rounded() * 2 * .pi
    }

    func position(_ vertex: Vertex, projected v: SIMD3<Double>, wrap: Double) -> CGPoint {
        let limb = v.z < 0 ? 1 / max(1e-10, sqrt(v.x * v.x + v.y * v.y)) : 1
        var plane = SIMD2(v.x, v.y) * limb
        if flatWeight > 0 {
            let offset = vertex.flat - flatCenter + SIMD2(wrap, 0)
            let flat = offset * latitudeScale
            plane += (flat - plane) * flatWeight
        }
        return CGPoint(x: origin.x + radius * (rotation.x * plane.x - rotation.y * plane.y),
                       y: origin.y + radius * (rotation.y * plane.x + rotation.x * plane.y))
    }

    func position(_ point: Point) -> CGPoint? {
        let vertex = Vertex(point)
        let v = project(vertex)
        guard v.z > 0 else { return nil }
        return position(vertex, projected: v, wrap: wrapOffset(for: vertex))
    }

    func location(at position: CGPoint) -> Point? {
        let x = (position.x - origin.x) / radius, y = (position.y - origin.y) / radius
        let depth = 1 - x * x - y * y
        guard depth >= 0 else { return nil }
        let v = basis.transpose * SIMD3(x, y, sqrt(depth))
        return .init(latitude: asin(max(-1, min(1, v.y))) * 180 / .pi,
                     longitude: atan2(v.x, v.z) * 180 / .pi)
    }

    func rotated(by drag: CGSize) -> Point {
        let degrees = 180 / (.pi * radius)
        let lon = center.longitude - drag.width * degrees
        return .init(latitude: max(-90, min(90, center.latitude + drag.height * degrees)),
                     longitude: lon - 360 * floor((lon + 180) / 360))
    }
}

nonisolated struct StatisticsMapReport: Decodable, Sendable {
    let serverId: String?
    let linked: Bool?
    let lookup: String
    let groups: [Group]

    struct Group: Decodable, Sendable {
        let area: StatisticsGeoArea
        let streams: Int
        let viewers: Int
        let targets: [StatisticsLivePlaybackTarget]?

        private enum CodingKeys: CodingKey { case streams, viewers, targets }

        init(from decoder: Decoder) throws {
            area = try StatisticsGeoArea(from: decoder)
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            streams = try fields.decode(Int.self, forKey: .streams)
            viewers = try fields.decode(Int.self, forKey: .viewers)
            targets = try fields.decodeIfPresent([StatisticsLivePlaybackTarget].self, forKey: .targets)
        }
    }
}

struct StatisticsLiveMap {
    enum Status { case ready, unavailable, needsPlugin, failed }
    enum ID: Hashable {
        case point(StatisticsGeoArea.Point)
        case local, vpn, unknown, missing
    }

    struct Viewer: Identifiable, Equatable {
        let id: String
        let name: String
        let avatarURL: URL?

        init?(_ stream: StatisticsLiveStream) {
            guard let key = stream.target.viewerKey, !key.isEmpty else { return nil }
            id = key
            let label = stream.userName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            name = label.isEmpty ? String(localized: "stats.user.unknown") : label
            avatarURL = stream.avatarURL
        }
    }

    struct ViewerChoice: Equatable {
        let point: StatisticsGeoArea.Point
        let viewerID: String
    }

    // Resolve against the latest authorized snapshot, never a playback captured by a map annotation.
    func sessions(for choice: ViewerChoice) -> [StatisticsLiveStream] {
        guard linked, let group = groups.first(where: { $0.id == .point(choice.point) }) else { return [] }
        return group.sessions.filter { $0.target.viewerKey == choice.viewerID }
    }

    /// Only visible marker data participates in MapKit updates. Playback ticks, timestamps and
    /// the order in which the server returned the sessions must not affect camera or annotation identity.
    struct Pin: Identifiable, Equatable {
        let point: StatisticsGeoArea.Point
        let title: String
        let radius: Int?
        let viewers: [Viewer]
        let viewerCount: Int?
        let streamCount: Int
        var id: ID { .point(point) }
    }

    struct Group: Identifiable {
        let id: ID
        var area: StatisticsGeoArea
        var sessions: [StatisticsLiveStream] = []
        var count = 0
        var viewerCount: Int?

        var title: String {
            id == .missing ? String(localized: "stats.live.mapNoReport") : area.title
        }

        var pin: Pin? {
            guard let point = area.point else { return nil }
            var seen = Set<String>()
            let viewers = sessions.compactMap(Viewer.init).filter { seen.insert($0.id).inserted }
                .sorted { ($0.name, $0.id) < ($1.name, $1.id) }
            return Pin(point: point, title: title, radius: area.radiusKm, viewers: viewers,
                       viewerCount: viewerCount, streamCount: count)
        }
    }

    let status: Status
    let linked: Bool
    let groups: [Group]
    let areas: [String: StatisticsGeoArea]
    var pins: [Pin] { groups.compactMap(\.pin) }

    static let failed = StatisticsLiveMap(status: .failed, linked: false, groups: [], areas: [:])
    static let needsPlugin = StatisticsLiveMap(status: .needsPlugin, linked: false, groups: [], areas: [:])

    /// /Sessions and the map are two separate snapshots. Never join on name, list order,
    /// device or transport alone, even if a single viewer is watching.
    static func resolve(_ report: StatisticsMapReport, streams: [StatisticsLiveStream]) throws -> Self {
        let linked = report.linked == true
        var groups: [ID: Group] = [:]
        var areas: [String: StatisticsGeoArea] = [:]
        let active = Dictionary(grouping: streams, by: \.id)
        var seen = Set<String>()

        for incoming in report.groups {
            let area = incoming.area
            let id: ID
            switch area.state {
            case "region":
                guard let point = area.point else { throw StatisticsServiceError.invalidReport }
                id = .point(point)
            case "local": id = .local
            case "vpn": id = .vpn
            default: id = .unknown
            }
            guard (1...1_000_000).contains(incoming.streams), (1...incoming.streams).contains(incoming.viewers)
            else { throw StatisticsServiceError.invalidReport }
            var group = groups[id] ?? Group(id: id, area: area)
            if linked {
                guard let targets = incoming.targets, targets.count == incoming.streams else { throw StatisticsServiceError.invalidReport }
                for target in targets {
                    guard seen.insert(target.sessionId).inserted else { throw StatisticsServiceError.invalidReport }
                    guard target.userId?.isEmpty == false, target.itemId?.isEmpty == false,
                          let matches = active[target.sessionId], matches.count == 1, let stream = matches.first,
                          stream.target.matches(target) else { continue }
                    group.sessions.append(stream)
                    areas[stream.id] = area
                }
                group.count = group.sessions.count
                group.viewerCount = Set(group.sessions.compactMap(\.target.viewerKey)).count
            } else {
                // Older plugin responses carry only aggregate counts, with no reliable session links.
                group.viewerCount = group.count == 0 ? incoming.viewers : nil
                group.count += incoming.streams
            }
            if (area.radiusKm ?? 0) > (group.area.radiusKm ?? 0) { group.area = area }
            if group.count > 0 { groups[id] = group }
        }
        if linked {
            let missing = streams.filter { areas[$0.id] == nil }
            if !missing.isEmpty {
                groups[.missing] = Group(id: .missing, area: .init(state: "unknown", region: nil,
                    latitude: nil, longitude: nil, radiusKm: nil), sessions: missing, count: missing.count)
            }
        }
        let sorted = groups.values.sorted {
            if ($0.area.point == nil) != ($1.area.point == nil) { return $0.area.point != nil }
            return ($0.title, $0.area.latitude ?? 0, $0.area.longitude ?? 0) < ($1.title, $1.area.latitude ?? 0, $1.area.longitude ?? 0)
        }
        return Self(status: report.lookup == "localDatabase" ? .ready : .unavailable, linked: linked, groups: sorted, areas: areas)
    }
}
