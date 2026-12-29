import MapKit
import SwiftUI

private extension StatisticsGeoArea.Point {
    var coordinate: CLLocationCoordinate2D { .init(latitude: latitude, longitude: longitude) }

    func camera(radius: Int?) -> MapCameraPosition {
        // A city-scale viewport is just a camera setting. DB-IP supplies no accuracy circle.
        let span = radius.map { min(36_000_000, Double($0) * 3_300) } ?? 95_000
        return .region(MKCoordinateRegion(center: coordinate, latitudinalMeters: span, longitudinalMeters: span))
    }
}

extension View {
    @ViewBuilder func statisticsMapDestination<Content: View>(
        isPresented: Binding<Bool>, @ViewBuilder content: @escaping () -> Content
    ) -> some View {
        #if os(macOS)
        navigationDestination(isPresented: isPresented, destination: content)
        #else
        fullScreenCover(isPresented: isPresented) {
            NavigationStack {
                content()
                    #if os(iOS)
                    .toolbar(.hidden, for: .navigationBar)
                    #endif
            }
        }
        #endif
    }
}

private struct StatisticsWorldCamera {
    typealias Point = StatisticsGeoArea.Point
    enum Control { case map, globe, landing }
    var control = Control.map
    var center = Point(latitude: 0, longitude: 0)
    var destination: Point?
    var heading = 0.0
    var span = StatisticsWorldZoom.mapSpan
    var progress = 0.0

    var visible: Bool { progress > 0 || control != .map }
}

private struct StatisticsMapCanvas: View, @MainActor Equatable {
    let pins: [StatisticsLiveMap.Pin]
    let interactive: Bool
    let selection: StatisticsLiveMap.ID?
    var chooseViewer: ((StatisticsLiveMap.ViewerChoice) -> Void)? = nil
    let select: ((StatisticsLiveMap.ID?) -> Void)?

    @State private var camera: MapCameraPosition = .automatic
    @State private var world = StatisticsWorldCamera()
    @State private var cityScale = false
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dismiss) private var dismiss

    // Callbacks update the parent's selection or resolve a viewer against the live model.
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.pins == rhs.pins && lhs.interactive == rhs.interactive && lhs.selection == rhs.selection
            && (lhs.select == nil) == (rhs.select == nil) && (lhs.chooseViewer == nil) == (rhs.chooseViewer == nil)
    }

    private var overview: MapCameraPosition {
        if pins.count == 1, let pin = pins.first { return pin.point.camera(radius: pin.radius) }
        return .automatic
    }

    private var focusedPin: StatisticsLiveMap.Pin? { pins.first { $0.id == selection } }

    private var separatesViewers: Bool {
        guard !world.visible else { return false }
        // A single DB-IP point and an explicitly selected group open at city scale.
        // MapKit can deliver its first camera callback before applying that initial region.
        if !camera.positionedByUser, camera.rect == nil, camera.camera == nil {
            if let focusedPin, focusedPin.viewers.count > 1 { return true }
            if pins.count == 1, pins.first?.radius == nil { return true }
        }
        return cityScale
    }

    var body: some View {
        let tint = StatisticsTint.blue.color(in: scheme)
        return Map(position: $camera, interactionModes: interactive ? .all : []) {
            ForEach(pins) { pin in
                if let radius = pin.radius {
                    MapCircle(center: pin.point.coordinate, radius: Double(radius) * 1_000)
                        .foregroundStyle(tint.opacity(pin.id == selection ? 0.26 : 0.12))
                        .stroke(tint.opacity(0.65), lineWidth: 1.5)
                }
                Annotation(pin.title, coordinate: pin.point.coordinate, anchor: .center) {
                    marker(pin)
                }
            }
        }
        .mapStyle(.standard(elevation: .realistic, pointsOfInterest: .excludingAll, showsTraffic: false))
        .mapControls {
            #if os(macOS)
            if interactive { MapZoomStepper() }
            #endif
            #if !os(tvOS)
            if interactive {
                MapCompass()
                MapScaleView()
            }
            #endif
        }
        .accessibilityIdentifier("statistics.live.map")
        .accessibilityHidden(world.control != .map)
        .allowsHitTesting(world.control == .map)
        #if !os(tvOS)
        .overlay {
            if interactive {
                StatisticsGlobe(progress: world.progress, world: world, pins: pins,
                                rotate: { world.center = $0 }, zoom: zoomFromGlobe, marker: marker)
                    .allowsHitTesting(world.control == .globe)
                    .accessibilityHidden(world.control != .globe)
            }
        }
        .onMapCameraChange(frequency: .onEnd, settleZoom)
        #endif
        .overlay(alignment: .topLeading) {
            if interactive { controls }
        }
        .onMapCameraChange(frequency: .continuous) { context in
            guard interactive, world.control == .map else { return }
            #if !os(tvOS)
            trackZoom(context)
            #endif
            guard chooseViewer != nil else { return }
            // Use the short dimension so the same gesture works in both orientations. Separate
            // thresholds prevent small relayouts or a slight pinch from toggling the badges twice.
            let rect = context.rect
            let metres = min(rect.width, rect.height) * MKMetersPerMapPointAtLatitude(context.region.center.latitude)
            guard metres.isFinite, metres > 0 else { return }
            let close = metres < (cityScale ? 155_000 : 125_000)
            if close != cityScale { animate { cityScale = close } }
        }
        .onChange(of: pins.map(\.point), initial: true) { _, _ in
            if !world.visible && !camera.positionedByUser && selection == nil { camera = overview }
        }
        .onChange(of: selection) { _, _ in
            if let pin = focusedPin { focus(pin.point.camera(radius: pin.viewers.count > 1 ? nil : pin.radius)) }
            else { focus(overview) }
        }
    }

    #if !os(tvOS)
    private func trackZoom(_ context: MapCameraUpdateContext) {
        guard camera.positionedByUser else { return }
        let span = max(context.rect.width, context.rect.height) / MKMapSize.world.width
        let progress = StatisticsWorldZoom.progress(span: span)
        guard progress > 0 || world.visible else { return }
        let center = context.camera.centerCoordinate
        world.center = .init(latitude: center.latitude, longitude: center.longitude)
        world.heading = context.camera.heading
        world.span = min(StatisticsWorldZoom.globeSpan, max(StatisticsWorldZoom.mapSpan, span))
        // A two-finger tap or a quick pinch can skip most of the camera range in one update.
        // Retarget the current animation instead of jumping to the next reported zoom level.
        withAnimation(.smooth(duration: reduceMotion ? 0.12 : 0.42)) {
            world.progress = progress
        }
    }

    private func settleZoom(_ context: MapCameraUpdateContext) {
        guard interactive, world.control == .map, camera.positionedByUser, world.progress > 0 else { return }
        if world.progress >= 0.5 {
            cityScale = false
            world.control = .globe
            withAnimation(.smooth(duration: reduceMotion ? 0.15 : 0.68)) { world.progress = 1 }
        } else {
            // Complete a short or reversed pinch back at the native edge of the range.
            let span = max(context.rect.width, context.rect.height) / MKMapSize.world.width
            var end = context.camera
            end.distance *= StatisticsWorldZoom.mapSpan / span
            land(on: .camera(end))
        }
    }

    private func zoomFromGlobe(_ point: StatisticsGeoArea.Point, size: CGSize, magnification: Double, ended: Bool) {
        guard world.control == .globe else { return }
        if world.destination == nil && magnification > 1 {
            // Position MapKit under the opaque globe before it is revealed, including after a spin.
            let length = max(1, max(size.width, size.height))
            let units = MKMapSize.world.width * StatisticsWorldZoom.mapSpan / length
            let width = size.width * units, height = size.height * units
            let center = MKMapPoint(point.coordinate)
            let y = min(MKMapSize.world.height - height / 2, max(height / 2, center.y))
            world.destination = .init(latitude: MKMapPoint(x: center.x, y: y).coordinate.latitude,
                                      longitude: point.longitude)
            world.heading = 0
            world.span = StatisticsWorldZoom.mapSpan
            camera = .rect(.init(x: center.x - width / 2, y: y - height / 2, width: width, height: height))
        }
        if !ended {
            let globe = StatisticsGlobeProjection(center: world.center, size: size)
            withAnimation(.smooth(duration: reduceMotion ? 0.12 : 0.3)) {
                world.progress = globe.progress(magnification: magnification)
            }
        } else if magnification > 1.15 {
            land()
        } else {
            withAnimation(.easeOut(duration: 0.25)) {
                world.progress = 1
            } completion: {
                if world.control == .globe, world.progress == 1 { world.destination = nil }
            }
        }
    }

    private func land(on position: MapCameraPosition? = nil) {
        world.control = .landing
        let duration = reduceMotion ? 0.15 : 0.42 + 0.36 * world.progress
        withAnimation(.smooth(duration: duration), completionCriteria: .removed) {
            if let position { camera = position }
            world.progress = 0
        } completion: {
            guard world.control == .landing else { return }
            world = StatisticsWorldCamera()
        }
    }
    #endif

    private func focus(_ position: MapCameraPosition) {
        #if !os(tvOS)
        if world.visible {
            land(on: position)
            return
        }
        #endif
        animate { camera = position }
    }

    private var controls: some View {
        HStack(spacing: 10) {
            #if !os(macOS)
            Button { dismiss() } label: { Label("common.close", systemImage: "xmark") }
                .accessibilityIdentifier("statistics.map.close")
            #endif
            Button {
                if selection != nil { select?(nil) }
                else { focus(overview) }
            } label: {
                Label("stats.live.mapFit", systemImage: "viewfinder")
            }
            .accessibilityIdentifier("statistics.map.fit")
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.glass)
        .buttonBorderShape(.circle)
        .controlSize(.large)
        .foregroundStyle(.primary)
        .padding()
    }

    @ViewBuilder private func marker(_ pin: StatisticsLiveMap.Pin) -> some View {
        let badge = StatisticsMapBadge(pin: pin, active: pin.id == selection)
        #if os(tvOS)
        badge
        #else
        if interactive, let chooseViewer, pin.viewers.count > 1, separatesViewers {
            StatisticsMapSpread(pin: pin, chooseViewer: chooseViewer)
        } else if interactive, let chooseViewer, pin.viewers.count == 1, let viewer = pin.viewers.first {
            Button { chooseViewer(.init(point: pin.point, viewerID: viewer.id)) } label: { badge }
                .buttonStyle(.plain)
                .accessibilityLabel([viewer.name, pin.title].joined(separator: ", "))
                .accessibilityHint(Text("stats.live.openSession"))
                .accessibilityIdentifier("statistics.map.viewer")
        } else if interactive, let select {
            Button {
                if selection == pin.id {
                    focus(pin.point.camera(radius: nil))
                }
                else { select(pin.id) }
            } label: { badge }
                .buttonStyle(.plain)
                .accessibilityLabel(([pin.title] + pin.viewers.prefix(3).map(\.name) + [pin.summary]).joined(separator: ", "))
                .accessibilityHint(pin.viewers.count > 1 ? Text("stats.live.mapSeparate") : Text("stats.live.mapChoose"))
                .accessibilityIdentifier("statistics.map.pin")
        } else {
            badge
        }
        #endif
    }

    private func animate(_ changes: () -> Void) {
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.35), changes)
    }
}


/// The world view uses local coastlines, with no tile requests or viewer data in the asset.
#if !os(tvOS)
private struct StatisticsGlobe<Marker: View>: View, @MainActor Animatable {
    typealias Point = StatisticsGeoArea.Point
    var progress: Double
    let world: StatisticsWorldCamera
    let pins: [StatisticsLiveMap.Pin]
    let rotate: (Point) -> Void
    let zoom: (Point, CGSize, Double, Bool) -> Void
    let marker: (StatisticsLiveMap.Pin) -> Marker

    @GestureState private var drag = CGSize.zero
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var animatableData: Double {
        get { progress }
        set { progress = newValue }
    }

    var body: some View {
        if world.visible || progress > 0 {
            GeometryReader { proxy in
                let base = StatisticsGlobeProjection(center: world.center, size: proxy.size)
                let center = world.destination.map {
                    StatisticsWorldZoom.focus(from: world.center, to: $0, progress: progress)
                } ?? base.rotated(by: drag)
                let earth = StatisticsGlobeProjection(center: center, size: proxy.size,
                                                       progress: reduceMotion ? 1 : progress,
                                                       heading: world.heading, mapSpan: world.span)
                let opacity = StatisticsWorldZoom.blend(reduceMotion ? progress : progress / 0.30)
                ZStack {
                    Color.clear
                        .contentShape(.rect)
                        .onTapGesture(count: 2, coordinateSpace: .local) { location in
                            zoom(base.location(at: location) ?? world.center, proxy.size, 2, true)
                        }
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(Text("stats.live.map"))
                        .accessibilityIdentifier("statistics.map.earth")
                        .accessibilityAction { zoom(world.center, proxy.size, 2, true) }

                    ForEach(pins) { pin in
                        if let position = earth.position(pin.point) {
                            marker(pin).fixedSize().position(position)
                        }
                    }
                }
                .clipped()
                .contentShape(.rect)
                .background {
                    // Draw under the status bar too, without changing the map's focal point.
                    GeometryReader { canvas in
                        let frame = proxy.frame(in: .global)
                        let bounds = canvas.frame(in: .global)
                        Canvas { context, size in
                            context.fill(Path(CGRect(origin: .zero, size: size)),
                                         with: .color(Color(red: 0.008, green: 0.018, blue: 0.04)))
                            context.translateBy(x: frame.minX - bounds.minX, y: frame.minY - bounds.minY)
                            StatisticsEarth.draw(in: &context, size: frame.size, projection: earth)
                        }
                    }
                    .ignoresSafeArea()
                }
                // Crossfade the map and its markers together. Never hide a native annotation
                // early or leave a stale transparent view in MapKit after a reversed pinch.
                .compositingGroup()
                .opacity(opacity)
                .transaction { $0.animation = nil }
                .gesture(MagnifyGesture()
                    .onChanged { value in
                        zoom(base.location(at: value.startLocation) ?? world.center, proxy.size, value.magnification, false)
                    }
                    .onEnded { value in
                        zoom(base.location(at: value.startLocation) ?? world.center, proxy.size, value.magnification, true)
                    }
                    .exclusively(before: DragGesture(minimumDistance: 5)
                        .updating($drag) { value, state, _ in state = value.translation }
                        .onEnded { rotate(base.rotated(by: $0.translation)) }))
            }
        }
    }
}

private enum StatisticsEarth {
    // Natural Earth 1:110m land, clipped to small patches so that no ring wraps behind the globe.
    static let land: [[StatisticsGlobeProjection.Vertex]] = {
        guard let data = NSDataAsset(name: "StatisticsLand")?.data,
              let patches = try? JSONDecoder().decode([[[Double]]].self, from: data) else { return [] }
        return patches.map { patch in
            patch.map { .init(.init(latitude: $0[1], longitude: $0[0])) }
        }
    }()

    static func draw(in context: inout GraphicsContext, size: CGSize, projection: StatisticsGlobeProjection) {
        let c = projection.origin, r = projection.radius
        let circle = Path(ellipseIn: CGRect(x: c.x - r, y: c.y - r, width: 2 * r, height: 2 * r))
        let light = CGPoint(x: c.x - 0.32 * r, y: c.y - 0.4 * r)
        for i in 1...150 {
            let x = (Double(i) * 0.618034).truncatingRemainder(dividingBy: 1) * size.width
            let y = (Double(i * i) * 0.414214).truncatingRemainder(dividingBy: 1) * size.height
            let diameter: CGFloat = i.isMultiple(of: 9) ? 1.5 : 0.8
            context.fill(Path(ellipseIn: CGRect(x: x, y: y, width: diameter, height: diameter)),
                         with: .color(.white.opacity(i.isMultiple(of: 7) ? 0.65 : 0.3)))
        }
        context.fill(Path(CGRect(origin: .zero, size: size)),
                     with: .radialGradient(Gradient(colors: [.cyan.opacity(0.26), .blue.opacity(0.08), .clear]),
                                           center: c, startRadius: r, endRadius: r * 1.18))
        context.fill(circle, with: .radialGradient(Gradient(colors: [
            Color(red: 0.09, green: 0.38, blue: 0.59), Color(red: 0.04, green: 0.18, blue: 0.38),
            Color(red: 0.01, green: 0.06, blue: 0.19)
        ]), center: light, startRadius: 0, endRadius: r * 1.5))

        var continents = Path()
        for patch in land {
            guard let first = patch.first, patch.contains(where: { projection.project($0).z >= 0 }) else { continue }
            let wrap = projection.wrapOffset(for: first)
            for (index, vertex) in patch.enumerated() {
                let p = projection.position(vertex, projected: projection.project(vertex), wrap: wrap)
                if index == 0 { continents.move(to: p) } else { continents.addLine(to: p) }
            }
            continents.closeSubpath()
        }
        // A flat coastline can extend outside the emerging horizon during the transition.
        context.clip(to: circle)
        context.fill(continents, with: .radialGradient(Gradient(colors: [
            Color(red: 0.45, green: 0.79, blue: 0.65), Color(red: 0.13, green: 0.54, blue: 0.47),
            Color(red: 0.03, green: 0.21, blue: 0.28)
        ]), center: light, startRadius: 0, endRadius: r * 1.47), style: FillStyle(eoFill: true))
        context.fill(circle, with: .radialGradient(Gradient(colors: [.clear, .black.opacity(0.32)]),
                                                   center: light, startRadius: r * 0.68, endRadius: r * 1.42))
        context.fill(circle, with: .radialGradient(Gradient(colors: [.clear, .cyan.opacity(0.14), .white.opacity(0.55)]),
                                                   center: c, startRadius: r * 0.91, endRadius: r * 1.015))
        context.stroke(circle, with: .color(.cyan.opacity(0.65)), lineWidth: 1)
    }
}
#endif

private extension StatisticsLiveMap.Pin {
    var summary: String {
        if let viewerCount { return String(localized: "stats.live.mapCounts \(viewerCount) \(streamCount)") }
        return String(localized: "stats.live.mapStreams \(streamCount)")
    }
}

private struct StatisticsViewerAvatar: View {
    let viewer: StatisticsLiveMap.Viewer
    let size: CGFloat

    var body: some View {
        ProfileAvatar(name: viewer.name, url: viewer.avatarURL, diameter: size,
                      font: .system(size: size * 0.38, weight: .bold, design: .rounded),
                      fill: AnyShapeStyle(Color(red: 0.02, green: 0.33, blue: 0.47)),
                      textStyle: AnyShapeStyle(Color.white))
            .overlay { Circle().strokeBorder(.white, lineWidth: 2) }
    }
}

#if !os(tvOS)
/// Every button belongs to one MapKit annotation. Distances below are screen points, never GeoIP offsets.
private struct StatisticsMapSpread: View {
    let pin: StatisticsLiveMap.Pin
    let chooseViewer: (StatisticsLiveMap.ViewerChoice) -> Void

    private func choose(_ viewer: StatisticsLiveMap.Viewer) {
        chooseViewer(.init(point: pin.point, viewerID: viewer.id))
    }

    var body: some View {
        let count = min(pin.viewers.count, 6)
        let radius: CGFloat = count == 2 ? 55 : count <= 4 ? 64 : 84
        let start = count == 4 ? -135.0 : count.isMultiple(of: 2) ? 180.0 : -90.0
        ZStack {
            ForEach(0..<count, id: \.self) { index in
                let angle = Angle.degrees(start + 360 * Double(index) / Double(count))
                Capsule()
                    .fill(.cyan)
                    .frame(width: radius, height: 2.5)
                    .shadow(color: .black.opacity(0.5), radius: 1)
                    .offset(x: radius / 2)
                    .rotationEffect(angle)
                    .allowsHitTesting(false)
                avatar(at: index)
                    .offset(x: radius * cos(angle.radians), y: radius * sin(angle.radians))
            }
            Circle().fill(.cyan).frame(width: 12, height: 12)
                .overlay { Circle().strokeBorder(.white, lineWidth: 2) }
                .shadow(radius: 2)
                .allowsHitTesting(false)
        }
        .frame(width: 2 * radius + 78, height: count == 2 ? 98 : 2 * radius + 98)
        .fixedSize()
    }

    @ViewBuilder private func avatar(at index: Int) -> some View {
        if index == 5 && pin.viewers.count > 6 {
            Menu {
                ForEach(pin.viewers.dropFirst(5)) { viewer in
                    Button(viewer.name) { choose(viewer) }
                }
            } label: {
                Text("+\((pin.viewers.count - 5).formatted())")
                    .font(.subheadline.bold()).foregroundStyle(.white)
                    .frame(minWidth: 48, minHeight: 48)
                    .background(.blue, in: Capsule())
                    .overlay { Capsule().strokeBorder(.white, lineWidth: 2) }
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .accessibilityIdentifier("statistics.map.moreViewers")
        } else {
            let viewer = pin.viewers[index]
            Button { choose(viewer) } label: {
                StatisticsViewerAvatar(viewer: viewer, size: 48)
                    .shadow(color: .black.opacity(0.3), radius: 4, y: 2)
                    .overlay(alignment: .bottom) {
                        Text(viewer.name)
                            .font(.caption.bold()).lineLimit(1).minimumScaleFactor(0.8)
                            .padding(.horizontal, 7).padding(.vertical, 3)
                            .background(.regularMaterial, in: Capsule())
                            .frame(width: 76)
                            .offset(y: 23)
                    }
                    .padding(.horizontal, 14).padding(.bottom, 24)
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .offset(y: 12) // Centre the photo on the spoke and include the name in the hit area.
            .accessibilityLabel([viewer.name, pin.title].joined(separator: ", "))
            .accessibilityHint(Text("stats.live.openSession"))
            .accessibilityIdentifier("statistics.map.viewer")
        }
    }
}
#endif

private struct StatisticsMapBadge: View {
    let pin: StatisticsLiveMap.Pin
    let active: Bool

    #if os(tvOS)
    private let size: CGFloat = 66
    #else
    private let size: CGFloat = 40
    #endif

    var body: some View {
        HStack(spacing: 3) {
            ForEach(pin.viewers.prefix(3)) { viewer in
                StatisticsViewerAvatar(viewer: viewer, size: size)
            }
            if pin.viewers.isEmpty {
                // Older plugins have counts only. There is no reliable user to ask for a photo.
                HStack(spacing: 5) {
                    Image(systemName: pin.viewerCount == nil ? "play.fill" : "person.fill")
                    Text((pin.viewerCount ?? pin.streamCount).formatted())
                }
                .padding(.horizontal, 12).frame(height: size)
                .background(.blue, in: Capsule())
            } else if let count = pin.viewerCount, count > 3 {
                Text("+\((count - 3).formatted())")
                    .padding(.horizontal, 8).frame(minWidth: size, minHeight: size)
                    .background(.blue, in: Capsule())
                    .overlay { Capsule().strokeBorder(.white, lineWidth: 2) }
            }
        }
        .font(.subheadline.bold()).foregroundStyle(.white)
        .fixedSize()
        .padding(2)
        .background(active ? Color.cyan : .clear, in: Capsule())
        .shadow(color: .black.opacity(0.38), radius: 4, y: 2)
        .contentShape(.rect)
    }
}

struct StatisticsLiveMapView: View {
    let snapshot: StatisticsLiveMap
    let posters: [String: URL]
    let openMap: (() -> Void)?
    var chooseViewer: ((StatisticsLiveMap.ViewerChoice) -> Void)? = nil
    let openSession: (StatisticsLivePlaybackTarget) -> Void

    @State private var selection: StatisticsLiveMap.ID?
    @Environment(\.colorScheme) private var scheme
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var widthClass
    @Environment(\.verticalSizeClass) private var heightClass
    #endif

    private var selected: StatisticsLiveMap.Group? {
        snapshot.groups.first { $0.id == selection }
    }
    private var usesDBIP: Bool {
        snapshot.groups.contains { $0.area.point != nil && $0.area.provider == "dbip" }
    }
    private var tint: Color { StatisticsTint.blue.color(in: scheme) }
    private var mapHeight: CGFloat {
        #if os(tvOS)
        420
        #else
        300
        #endif
    }

    var body: some View {
        Group {
            if let openMap {
                StatisticsPanel(title: String(localized: "stats.live.map"), symbol: "map", tint: .blue) {
                    if !snapshot.pins.isEmpty {
                        Button(action: openMap) {
                            canvas(interactive: false)
                                .frame(height: mapHeight)
                                .clipShape(.rect(cornerRadius: 16))
                                .allowsHitTesting(false)
                                .accessibilityHidden(true)
                                .contentShape(.rect)
                        }
                        #if os(tvOS)
                        .buttonStyle(.card)
                        #else
                        .buttonStyle(.plain)
                        #endif
                        .accessibilityLabel(Text("stats.live.mapExpand"))
                        .accessibilityIdentifier("statistics.map.preview")
                    }
                    if !snapshot.groups.isEmpty { regions }
                    if let selected { selectionDetails(selected) }
                    notice
                }
            } else { explorer }
        }
        .onChange(of: snapshot.groups.map(\.id)) { _, ids in
            if let selection, !ids.contains(selection) { self.selection = nil }
        }
    }

    private func canvas(interactive: Bool) -> some View {
        StatisticsMapCanvas(pins: snapshot.pins, interactive: interactive, selection: selection,
                            chooseViewer: chooseViewer, select: { selection = $0 })
            .equatable()
    }

    @ViewBuilder private var explorer: some View {
        #if os(iOS)
        if heightClass == .compact {
            HStack(spacing: 0) {
                canvas(interactive: true)
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        ForEach(snapshot.groups) { group in
                            region(group)
                            if group.id == selection { selectionDetails(group) }
                        }
                        if usesDBIP { StatisticsCityCredit() }
                    }
                    .padding()
                }
                .frame(width: 290)
            }
        } else { fullMap }
        #else
        fullMap
        #endif
    }

    private var fullMap: some View {
        canvas(interactive: true)
            #if os(tvOS)
            .safeAreaInset(edge: .bottom, spacing: 0) { inspector }
            #else
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if selected != nil { inspector }
            }
            .overlay(alignment: .bottomTrailing) {
                if selected == nil {
                    VStack(alignment: .trailing, spacing: 8) {
                        Menu {
                            ForEach(snapshot.groups) { group in
                                Button { selection = group.id } label: {
                                    Label(group.title, systemImage: group.area.symbol)
                                    Text(summary(group))
                                }
                            }
                        } label: {
                            Label("stats.live.mapRegions", systemImage: "list.bullet")
                        }
                        .buttonStyle(.glass)
                        .foregroundStyle(.primary)
                        .accessibilityIdentifier("statistics.map.regions")
                        if usesDBIP {
                            StatisticsCityCredit()
                                .multilineTextAlignment(.trailing)
                                .frame(maxWidth: 150, alignment: .trailing)
                                .padding(8)
                                .background(.regularMaterial, in: .rect(cornerRadius: 12))
                        }
                    }
                    .padding()
                }
            }
            #endif
    }

    private var inspector: some View {
        VStack(alignment: .leading, spacing: 8) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 10) {
                    ForEach(snapshot.groups) { group in
                        region(group).frame(width: regionWidth)
                    }
                }
            }
            .scrollClipDisabled()
            if let selected {
                let rows = VStack(alignment: .leading, spacing: 8) { selectionDetails(selected) }
                ViewThatFits(in: .vertical) {
                    rows
                    ScrollView { rows }
                }
                .frame(maxHeight: detailsHeight)
                .id(selected.id)
            }
            if usesDBIP { StatisticsCityCredit() }
        }
        .padding(.horizontal)
        .padding(.vertical, 10)
        .background(.regularMaterial)
    }

    private var detailsHeight: CGFloat {
        #if os(tvOS)
        300
        #else
        192
        #endif
    }

    private var regions: some View {
        LazyVGrid(columns: [.init(.adaptive(minimum: regionWidth, maximum: 540), alignment: .leading)], spacing: 10) {
            ForEach(snapshot.groups) { group in
                region(group)
            }
        }
    }

    private func region(_ group: StatisticsLiveMap.Group) -> some View {
        Button { selection = selection == group.id ? nil : group.id } label: {
            HStack(spacing: 10) {
                StatisticsAccentIcon(symbol: group.area.symbol, tint: group.area.point == nil ? .neutral : .blue)
                VStack(alignment: .leading, spacing: 3) {
                    Text(group.title).font(.subheadline.bold()).multilineTextAlignment(.leading)
                    Text(summary(group)).font(.caption).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                Image(systemName: group.id == selection ? "chevron.up" : "chevron.down")
                    .font(.caption.weight(.semibold))
            }
            .padding(12)
            .background((group.id == selection ? tint : Color.primary).opacity(group.id == selection ? 0.15 : 0.05),
                        in: .rect(cornerRadius: 14))
            .contentShape(.rect)
        }
        #if os(tvOS)
        .buttonStyle(.card)
        #else
        .buttonStyle(.plain)
        #endif
        .accessibilityIdentifier("statistics.map.region")
    }

    private var regionWidth: CGFloat {
        #if os(tvOS)
        435
        #elseif os(iOS)
        widthClass == .compact ? 230 : 280
        #else
        280
        #endif
    }

    private func summary(_ group: StatisticsLiveMap.Group) -> String {
        if let viewers = group.viewerCount {
            return String(localized: "stats.live.mapCounts \(viewers) \(group.count)")
        }
        return String(localized: "stats.live.mapStreams \(group.count)")
    }

    @ViewBuilder private func selectionDetails(_ group: StatisticsLiveMap.Group) -> some View {
        #if os(tvOS)
        if let chooseViewer, let pin = group.pin, !pin.viewers.isEmpty {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 24) {
                    ForEach(pin.viewers) { viewer in
                        Button { chooseViewer(.init(point: pin.point, viewerID: viewer.id)) } label: {
                            HStack {
                                StatisticsViewerAvatar(viewer: viewer, size: 60)
                                Text(viewer.name).lineLimit(1)
                            }.padding(10)
                        }
                        .buttonStyle(.card)
                        .accessibilityIdentifier("statistics.map.viewer")
                    }
                }
            }
            .scrollClipDisabled()
            .focusSection()
        }
        #endif
        if group.area.point != nil, let radius = group.area.radiusKm {
            Label("stats.live.mapRadius \(radius)", systemImage: "circle.dashed")
                .font(.footnote).foregroundStyle(.secondary)
        }
        ForEach(group.sessions) { stream in
            Button { openSession(stream.target) } label: {
                HStack(spacing: 12) {
                    let key = stream.itemID.flatMap(JellyfinStatisticsService.posterItemKey)
                    StatisticsPoster(url: key.flatMap { posters[$0] }, width: 44)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(stream.userName ?? String(localized: "stats.user.unknown")).font(.headline)
                        Text(stream.title).font(.subheadline).lineLimit(2)
                        let client = [stream.client, stream.device].compactMap { $0 }.joined(separator: " · ")
                        if !client.isEmpty { Text(client).font(.caption).foregroundStyle(.secondary) }
                    }
                    .multilineTextAlignment(.leading)
                    Spacer(minLength: 0)
                    if let paused = stream.paused {
                        Image(systemName: paused ? "pause.fill" : "play.fill")
                            .foregroundStyle((paused ? StatisticsTint.amber : .mint).color(in: scheme))
                            .accessibilityLabel(Text(paused ? "stats.live.paused" : "stats.live.playing"))
                    }
                    Image(systemName: "chevron.forward").foregroundStyle(.secondary)
                }
                .padding(10)
                .background(.primary.opacity(0.05), in: .rect(cornerRadius: 14))
                .contentShape(.rect)
            }
            #if os(tvOS)
            .buttonStyle(.card)
            #else
            .buttonStyle(.plain)
            #endif
            .accessibilityHint(Text("stats.live.openSession"))
            .accessibilityIdentifier("statistics.map.session")
        }
    }

    @ViewBuilder private var notice: some View {
        switch snapshot.status {
        case .failed: StatisticsNotice(text: String(localized: "stats.live.mapFailed"), symbol: "exclamationmark.triangle")
        case .needsPlugin: StatisticsNotice(text: String(localized: "stats.live.mapNeedsPlugin"))
        case .ready, .unavailable:
            if snapshot.status == .unavailable {
                StatisticsNotice(text: String(localized: "stats.live.mapSetup"))
            } else if snapshot.pins.isEmpty {
                StatisticsNotice(text: String(localized: "stats.live.mapNoLocations"))
            } else if usesDBIP {
                StatisticsCityCredit()
            }
            if !snapshot.linked {
                StatisticsNotice(text: String(localized: "stats.live.mapLegacy"))
            }
        }
    }

}

private struct StatisticsCityCredit: View {
    var body: some View {
        #if os(tvOS)
        Text(verbatim: "IP Geolocation by DB-IP · db-ip.com · CC BY 4.0")
            .font(.footnote).foregroundStyle(.secondary)
        #else
        Text("IP Geolocation by [DB-IP](https://db-ip.com/) · [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/)")
            .font(.footnote).foregroundStyle(.secondary)
        #endif
    }
}

struct StatisticsSessionMap: View {
    let area: StatisticsGeoArea
    let stream: StatisticsLiveStream
    let openMap: (() -> Void)?

    var body: some View {
        if let point = area.point {
            let group = StatisticsLiveMap.Group(id: .point(point), area: area, sessions: [stream],
                                                count: 1, viewerCount: 1)
            if let pin = group.pin {
                let canvas = StatisticsMapCanvas(pins: [pin], interactive: openMap == nil,
                                                 selection: nil, select: nil).equatable()
                if let openMap {
                    Button(action: openMap) {
                        canvas.frame(height: 190)
                            .clipShape(.rect(cornerRadius: 16))
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                            .contentShape(.rect)
                    }
                    #if os(tvOS)
                    .buttonStyle(.card)
                    #else
                    .buttonStyle(.plain)
                    #endif
                    .accessibilityLabel(Text("stats.live.mapExpand"))
                    .accessibilityIdentifier("statistics.session.map")
                    mapFooter
                } else {
                    canvas.safeAreaInset(edge: .bottom, spacing: 0) {
                        VStack(spacing: 6) {
                            Text(area.title).font(.headline)
                            mapFooter
                        }
                        .frame(maxWidth: .infinity).padding(.vertical, 10)
                        .background(.regularMaterial)
                    }
                }
            }
        }
    }

    @ViewBuilder private var mapFooter: some View {
        if let radius = area.radiusKm {
            Label("stats.live.mapRadius \(radius)", systemImage: "circle.dashed")
                .font(.footnote).foregroundStyle(.secondary)
        } else if area.provider == "dbip" {
            StatisticsCityCredit()
        }
    }
}
