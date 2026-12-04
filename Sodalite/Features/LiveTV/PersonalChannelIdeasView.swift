import SwiftUI

enum PersonalChannelIdea: String, CaseIterable, Identifiable, Hashable {
    case ratings, people, years, movies, shows, studios, services, genres

    var id: String { rawValue }
    var title: String {
        switch self {
        case .ratings: "Самые высоко оценённые"
        case .people: "Любимые актёры и режиссёры"
        case .years: "Любимые годы"
        case .movies: "Любимые фильмы"
        case .shows: "Любимые сериалы"
        case .studios: "Любимые киностудии"
        case .services: "Стриминговые сервисы"
        case .genres: "Любимые жанры"
        }
    }

    var symbol: String {
        switch self {
        case .ratings: "star.fill"
        case .people: "person.2.fill"
        case .years: "calendar"
        case .movies: "film"
        case .shows: "tv"
        case .studios: "film.stack"
        case .services: "play.rectangle.on.rectangle"
        case .genres: "theatermasks.fill"
        }
    }

    var color: Color {
        switch self {
        case .ratings: .orange
        case .people: .primary
        case .years: .indigo
        case .movies: .red
        case .shows: .purple
        case .studios: .pink
        case .services: .cyan
        case .genres: .mint
        }
    }

    var titleType: ItemType? {
        switch self {
        case .movies: .movie
        case .shows: .series
        default: nil
        }
    }
}

struct PersonalChannelIdeasView: View {
    @Binding var selected: Set<PersonalChannelIdea>
    let onContinue: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var seed = UInt64.random(in: .min ... .max)
    @State private var layout: PersonalChannelBubbleLayout?
    @State private var trajectory: PersonalChannelBubbleTrajectory?
    @State private var motionFrame = 0.0

    var body: some View {
        VStack(spacing: 0) {
            VStack(spacing: 5) {
                Text("Из чего собрать канал?").font(.title2.bold())
                Text("Выберите до трёх идей").foregroundStyle(.secondary)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)

            #if os(tvOS)
            televisionIdeas
            #else
            GeometryReader { area in
                let height = max(area.size.height, min(420, area.size.width * 1.04))
                let size = CGSize(width: area.size.width, height: height)
                ScrollView {
                    Group {
                        if let layout, layout.size == size {
                            cluster(layout: layout)
                        } else {
                            Color.clear
                        }
                    }
                    .frame(width: size.width, height: size.height)
                }
                .scrollDisabled(height <= area.size.height)
                .task(id: MotionConfiguration(size: size, reduceMotion: reduceMotion)) {
                    await startMotion(in: size)
                }
            }
            #endif

            PersonalChannelContinueButton(action: onContinue)
                .disabled(selected.isEmpty)
                .opacity(selected.isEmpty ? 0 : 1)
                .accessibilityHidden(selected.isEmpty)
                .accessibilityIdentifier("personalChannels.ideas.next")
                .padding(.vertical, 10)
        }
        .navigationTitle("Создать канал")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
    }

    #if os(tvOS)
    private var televisionIdeas: some View {
        ScrollView {
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 22), count: 4), spacing: 22) {
                ForEach(PersonalChannelIdea.allCases) { idea in
                    ideaButton(idea) { isSelected in
                        VStack(spacing: 12) {
                            Image(systemName: isSelected ? "checkmark.circle.fill" : idea.symbol)
                                .font(.title2.weight(.semibold))
                                .foregroundStyle(idea.color)
                            Text(idea.title)
                                .font(.callout.weight(.semibold))
                                .foregroundStyle(.primary)
                                .multilineTextAlignment(.center)
                                .lineLimit(2)
                        }
                        .padding(16)
                        .frame(maxWidth: .infinity, minHeight: 128)
                        .background(idea.color.opacity(isSelected ? 0.22 : 0.08), in: .rect(cornerRadius: 20))
                        .contentShape(.rect(cornerRadius: 20))
                    }
                    .buttonStyle(GhostTileButtonStyle(cornerRadius: 20))
                }
            }
            .padding(24)
            .frame(maxWidth: 1320)
            .frame(maxWidth: .infinity)
        }
        .focusSection()
    }
    #endif

    private struct MotionConfiguration: Equatable {
        let size: CGSize
        let reduceMotion: Bool
    }

    private func startMotion(in size: CGSize) async {
        let placement = layout.flatMap { $0.size == size ? $0 : nil }
            ?? PersonalChannelBubbleLayout(size: size, count: PersonalChannelIdea.allCases.count, seed: seed)
        var reset = Transaction(animation: nil)
        reset.disablesAnimations = true
        withTransaction(reset) {
            layout = placement
            trajectory = nil
            motionFrame = 0
        }
        guard !reduceMotion, placement.diameter > 0 else { return }

        let preparation = Task.detached(priority: .userInitiated) { PersonalChannelBubbleTrajectory(placement) }
        let path = await withTaskCancellationHandler {
            await preparation.value
        } onCancel: {
            preparation.cancel()
        }
        guard !Task.isCancelled, let path else { return }
        trajectory = path
        withAnimation(.linear(duration: PersonalChannelBubbleLayout.driftStartDuration)) {
            motionFrame = Double(PersonalChannelBubbleTrajectory.openingFrames)
        }
        do {
            try await Task.sleep(for: .seconds(PersonalChannelBubbleLayout.driftStartDuration))
        } catch { return }
        guard !Task.isCancelled else { return }
        withAnimation(.linear(duration: PersonalChannelBubbleLayout.driftPeriod).repeatForever(autoreverses: false)) {
            motionFrame = Double(PersonalChannelBubbleTrajectory.lastFrame)
        }
    }

    @ViewBuilder private func cluster(layout: PersonalChannelBubbleLayout) -> some View {
        #if os(iOS) || os(macOS)
        if #available(iOS 26.0, macOS 26.0, *) {
            GlassEffectContainer(spacing: 0) { bubbles(layout: layout) }
        } else {
            bubbles(layout: layout)
        }
        #else
        bubbles(layout: layout)
        #endif
    }

    private func bubbles(layout: PersonalChannelBubbleLayout) -> some View {
        ZStack {
            ForEach(Array(PersonalChannelIdea.allCases.enumerated()), id: \.element.id) { index, idea in
                bubble(idea, diameter: layout.diameter)
                    .modifier(BubbleOffset(samples: reduceMotion ? nil : trajectory?.offsets[index], frame: motionFrame))
                    .position(layout.centers[index])
            }
        }
    }

    private func bubble(_ idea: PersonalChannelIdea, diameter: CGFloat) -> some View {
        ideaButton(idea) { isSelected in
            let label = VStack(spacing: diameter * 0.034) {
                Image(systemName: isSelected ? "checkmark.circle.fill" : idea.symbol)
                    .font(.system(size: diameter * 0.18, weight: .semibold))
                    .foregroundStyle(idea.color)
                Text(idea.title)
                    .font(.system(size: diameter * 0.115, weight: .semibold, design: .rounded))
                    .multilineTextAlignment(.center)
                    .lineLimit(4)
                    .minimumScaleFactor(0.82)
            }
            .padding(.horizontal, diameter * 0.08)
            .frame(width: diameter, height: diameter)
            let surface = bubbleSurface(label, tint: idea.color, isSelected: isSelected)
            Group {
                if reduceMotion {
                    surface
                } else {
                    surface.keyframeAnimator(initialValue: CGFloat(1), trigger: isSelected) { bubble, scale in
                        bubble.scaleEffect(scale)
                    } keyframes: { _ in
                        CubicKeyframe(0.965, duration: 0.14, endVelocity: 0)
                        SpringKeyframe(1, spring: .init(duration: 0.48, bounce: 0))
                    }
                }
            }
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
    }

    private func ideaButton<Label: View>(_ idea: PersonalChannelIdea,
                                        @ViewBuilder label: (Bool) -> Label) -> some View {
        let isSelected = selected.contains(idea)
        return Button {
            if isSelected { selected.remove(idea) }
            else if selected.count < 3 { selected.insert(idea) }
        } label: {
            label(isSelected)
        }
        .disabled(!isSelected && selected.count == 3)
        .accessibilityLabel(idea.title)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityIdentifier("personalChannels.idea.\(idea.id)")
    }

    @ViewBuilder private func bubbleSurface(_ label: some View, tint: Color, isSelected: Bool) -> some View {
        #if os(iOS) || os(macOS)
        if #available(iOS 26.0, macOS 26.0, *) {
            label.glassEffect(.regular.tint(tint.opacity(isSelected ? 0.44 : 0.15)).interactive(!reduceMotion), in: Circle())
        } else {
            label.background(tint.opacity(isSelected ? 0.3 : 0.14), in: Circle())
        }
        #else
        label.background(tint.opacity(isSelected ? 0.34 : 0.18), in: Circle())
            .overlay(Circle().strokeBorder(tint.opacity(0.4), lineWidth: isSelected ? 3 : 1))
        #endif
    }
}

/// Scatter the anchors once per draft. Each bubble drifts gently around its anchor.
nonisolated struct PersonalChannelBubbleLayout: Sendable {
    static let driftStartDuration = 5.0
    static let driftPeriod = 200 * Double.pi
    let diameter: CGFloat
    let centers: [CGPoint]
    let size: CGSize
    private let phases: [CGPoint]

    init(size: CGSize, count: Int, seed: UInt64) {
        let count = max(1, count)
        let width = max(0, size.width), height = max(0, size.height)
        self.size = CGSize(width: width, height: height)
        var motion = SplitMix64(state: seed ^ 0xD1B54A32D192ED03)
        phases = (0..<count).map { _ in
            CGPoint(x: motion.unit() * 2 * .pi, y: motion.unit() * 2 * .pi)
        }
        let shortestSide = min(width, height)
        let gap = min(16, shortestSide * 0.035)
        var random = SplitMix64(state: seed)
        let target = min(shortestSide * 0.49, sqrt(width * height / CGFloat(count)) * 0.9)

        for step in 0..<14 {
            let diameter = target * (1 - 0.038 * CGFloat(step))
            let inset = diameter * 0.525 + min(9, shortestSide * 0.03)
            let separation = diameter + gap
            for _ in 0..<18 {
                var placed: [CGPoint] = []
                // Prefer a new random position over snapping to grid coordinates or a path.
                for _ in 0..<(count * 78) {
                    let x = inset + max(0, width - 2 * inset) * random.unit()
                    let y = inset + max(0, height - 2 * inset) * random.unit()
                    guard placed.allSatisfy({ hypot(x - $0.x, y - $0.y) >= separation }) else { continue }
                    placed.append(CGPoint(x: x, y: y))
                    if placed.count == count {
                        self.diameter = diameter
                        centers = placed
                        return
                    }
                }
            }
        }

        // Very small viewports still need distinct hit targets when the sheet is being resized.
        let columns = min(count, width < height ? 2 : 4)
        let rows = (count + columns - 1) / columns
        let cell = CGSize(width: width / CGFloat(columns), height: height / CGFloat(rows))
        diameter = min(cell.width, cell.height) * 0.67
        centers = (0..<count).map { index in
            CGPoint(x: cell.width * (CGFloat(index % columns) + 0.4 + 0.2 * random.unit()),
                    y: cell.height * (CGFloat(index / columns) + 0.4 + 0.2 * random.unit()))
        }.shuffled(using: &random)
    }

    func centers(at seconds: TimeInterval) -> [CGPoint] {
        guard seconds > 0 else { return centers }
        let progress = min(1, seconds / Self.driftStartDuration)
        let amplitude = min(9, diameter * 0.075) * progress * progress * (3 - 2 * progress)
        let angle = seconds * (2 * .pi / Self.driftPeriod)
        let proposed = zip(centers, phases).map { center, phase in
            CGPoint(x: center.x + amplitude * sin(angle * 13 + phase.x),
                    y: center.y + amplitude * sin(angle * 17 + phase.y))
        }
        return Self.resolvingContacts(proposed, diameter: diameter, in: size)
    }

    static func resolvingContacts(_ proposed: [CGPoint], diameter: CGFloat, in size: CGSize) -> [CGPoint] {
        guard diameter > 0 else { return proposed }
        let radius = diameter / 2
        let clearance = min(3, diameter * 0.03)
        let contactDistance = diameter + clearance
        let contactDistanceSquared = contactDistance * contactDistance

        // Blend into separation before contact so the correction has no sudden change in velocity.
        func correction(for overlap: CGFloat) -> CGFloat {
            if overlap >= clearance { return overlap }
            let approach = max(0, overlap + clearance)
            return approach * approach / (4 * clearance)
        }

        func inside(_ point: CGPoint) -> CGPoint {
            CGPoint(x: point.x + correction(for: radius - point.x) - correction(for: point.x - (size.width - radius)),
                    y: point.y + correction(for: radius - point.y) - correction(for: point.y - (size.height - radius)))
        }
        var positions = proposed.map(inside)
        // Share the displacement between nearby bubbles. Repeat for chains of contacts and edges.
        for _ in 0..<16 {
            var moved = false
            for first in positions.indices {
                for second in (first + 1)..<positions.count {
                    let dx = positions[second].x - positions[first].x
                    let dy = positions[second].y - positions[first].y
                    let distanceSquared = dx * dx + dy * dy
                    guard distanceSquared < contactDistanceSquared else { continue }
                    let distance = sqrt(distanceSquared)
                    let push = correction(for: diameter - distance) / 2
                    let x = distance > 0 ? dx / distance * push : push
                    let y = distance > 0 ? dy / distance * push : 0
                    positions[first] = inside(CGPoint(x: positions[first].x - x, y: positions[first].y - y))
                    positions[second] = inside(CGPoint(x: positions[second].x + x, y: positions[second].y + y))
                    moved = true
                }
            }
            if !moved { break }
        }
        return positions
    }

    private struct SplitMix64: RandomNumberGenerator {
        var state: UInt64

        mutating func next() -> UInt64 {
            state &+= 0x9E3779B97F4A7C15
            var value = state
            value = (value ^ (value >> 30)) &* 0xBF58476D1CE4E5B9
            value = (value ^ (value >> 27)) &* 0x94D049BB133111EB
            return value ^ (value >> 31)
        }

        mutating func unit() -> CGFloat {
            CGFloat(Double(next() >> 11) / 9_007_199_254_740_992)
        }
    }
}

/// Sample the joint path once, including contact corrections, so the view only interpolates transforms.
nonisolated struct PersonalChannelBubbleTrajectory: Sendable {
    private static let samplesPerSecond = 4.0
    static let openingFrames = Int(PersonalChannelBubbleLayout.driftStartDuration * samplesPerSecond)
    private static let loopFrames = Int(ceil(PersonalChannelBubbleLayout.driftPeriod * samplesPerSecond))
    static let lastFrame = openingFrames + loopFrames

    let offsets: [[CGPoint]]

    init?(_ layout: PersonalChannelBubbleLayout) {
        var paths = Array(repeating: [CGPoint](), count: layout.centers.count)
        // Include a neighbor before the opening and after the loop for cubic interpolation.
        for frame in -1...(Self.lastFrame + 2) {
            guard !Task.isCancelled else { return nil }
            let seconds = frame <= Self.openingFrames
                ? Double(frame) / Self.samplesPerSecond
                : PersonalChannelBubbleLayout.driftStartDuration
                    + Double(frame - Self.openingFrames) / Double(Self.loopFrames) * PersonalChannelBubbleLayout.driftPeriod
            for (index, point) in layout.centers(at: seconds).enumerated() {
                let anchor = layout.centers[index]
                paths[index].append(CGPoint(x: point.x - anchor.x, y: point.y - anchor.y))
            }
        }
        offsets = paths
    }

    static func offset(on path: [CGPoint], at frame: Double) -> CGPoint {
        let sample = min(Double(lastFrame), max(0, frame))
        let index = Int(sample) + 1
        let t = CGFloat(sample - Double(index - 1))
        let p0 = path[index - 1], p1 = path[index], p2 = path[index + 1], p3 = path[index + 2]
        func interpolate(_ a: CGFloat, _ b: CGFloat, _ c: CGFloat, _ d: CGFloat) -> CGFloat {
            let startTangent = (c - a) / 2
            let endTangent = (d - b) / 2
            let delta = c - b
            return b + t * (startTangent + t * (3 * delta - 2 * startTangent - endTangent
                + t * (startTangent + endTangent - 2 * delta)))
        }
        return CGPoint(x: interpolate(p0.x, p1.x, p2.x, p3.x), y: interpolate(p0.y, p1.y, p2.y, p3.y))
    }
}

private struct BubbleOffset: GeometryEffect {
    let samples: [CGPoint]?
    var frame: Double
    var animatableData: Double {
        get { frame }
        set { frame = newValue }
    }

    func effectValue(size: CGSize) -> ProjectionTransform {
        let offset = samples.map { PersonalChannelBubbleTrajectory.offset(on: $0, at: frame) } ?? .zero
        return ProjectionTransform(CGAffineTransform(translationX: offset.x, y: offset.y))
    }
}
