import SwiftUI

/// `#` + A to Z down the grid's trailing edge (upstream #86). tvOS: its own focus section, a focus
/// change reports the letter, select or a move left commits. iOS: a drag reports the letter under
/// the finger.
struct AlphabetRail: View {
    let letters: [String]
    let highlighted: String?
    /// Bumped by the owner when a jump failed; shakes that letter.
    let rejected: (letter: String, attempt: Int)?
    let onLetter: (String) -> Void
    let onCommit: (String) -> Void

    #if os(tvOS)
    @FocusState private var focused: String?
    @State private var redirect: String?
    #else
    @State private var dragged: String?
    #endif

    var body: some View {
        #if os(tvOS)
        VStack(spacing: 2) {
            ForEach(letters, id: \.self) { letter in
                Button { onCommit(letter) } label: { label(letter, isActive: focused == letter) }
                    .buttonStyle(RailLetterButtonStyle())
                    .focused($focused, equals: letter)
            }
        }
        .focusSection()
        // Entering the rail lands on the grid's current letter and does not jump; only a move along
        // the rail does. The focus engine enters geometrically and ignores defaultFocus inside a
        // focus section, so the entry is redirected by hand.
        .onChange(of: focused) { previous, letter in
            guard let letter else { return }
            if previous == nil {
                if let highlighted, highlighted != letter, letters.contains(highlighted) {
                    redirect = highlighted
                    focused = highlighted
                }
                return
            }
            if letter == redirect {
                redirect = nil
                return
            }
            onLetter(letter)
        }
        .onMoveCommand { direction in
            if direction == .left, let focused { onCommit(focused) }
        }
        .accessibilityLabel(Text("library.alphabetRail.label"))
        #else
        GeometryReader { proxy in
            VStack(spacing: 0) {
                ForEach(letters, id: \.self) { letter in
                    label(letter, isActive: dragged == letter)
                        .frame(maxHeight: .infinity)
                }
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { value in
                    let slot = Int(value.location.y / max(1, proxy.size.height) * CGFloat(letters.count))
                    let letter = letters[min(max(slot, 0), letters.count - 1)]
                    guard letter != dragged else { return }
                    dragged = letter
                    onLetter(letter)
                }
                .onEnded { _ in
                    if let dragged { onCommit(dragged) }
                    dragged = nil
                })
            .sensoryFeedback(.selection, trigger: dragged)
        }
        .frame(width: 20)
        .accessibilityLabel(Text("library.alphabetRail.label"))
        #endif
    }

    private func label(_ letter: String, isActive: Bool) -> some View {
        Text(verbatim: letter)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(isActive || highlighted == letter ? AnyShapeStyle(.tint) : AnyShapeStyle(Color.Theme.quietLabel))
            .frame(minWidth: 28, minHeight: 24)
            .background {
                if isActive { Circle().fill(Color.Theme.focusFill) }
            }
            .scaleEffect(isActive ? 1.3 : 1)
            .modifier(ShakeEffect(shakes: rejected?.letter == letter ? CGFloat(rejected?.attempt ?? 0) : 0))
            .animation(.default, value: rejected?.attempt)
            .animation(.snappy(duration: 0.15), value: isActive)
    }
}

#if os(tvOS)
/// Resolve the grid in the overlay's coordinates so its visible top follows
/// the last filter out of view, without publishing every scroll offset as state.
struct TVLibraryGridBounds: PreferenceKey {
    static var defaultValue: Anchor<CGRect>? { nil }

    static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) {
        value = nextValue() ?? value
    }
}

nonisolated struct TVLibraryAlphabetLayout {
    static let step: CGFloat = 44
    static let padding: CGFloat = 10

    let frame: CGRect
    let visible: Range<Int>

    init(grid: CGRect, viewport: CGSize, count: Int, selection: Int) {
        let top = max(34, grid.minY)
        let bottom = min(viewport.height - 34, grid.maxY)
        let gutter = max(0, viewport.width - grid.maxX)
        let capacity = max(0, Int((bottom - top - 2 * Self.padding) / Self.step))
        let rows = min(count, capacity)
        guard rows > 0, gutter > 0 else {
            frame = .zero
            visible = 0..<0
            return
        }

        // Retain full-size letters. The window follows the current initial
        // through digits, Cyrillic and Latin, stopping at either end.
        let first = min(max(0, selection - rows / 2), count - rows)
        visible = first..<(first + rows)
        let height = CGFloat(rows) * Self.step + 2 * Self.padding
        let width = min(56, gutter)
        frame = CGRect(x: grid.maxX + (gutter - width) / 2, y: (top + bottom - height) / 2,
                       width: width, height: height)
    }
}

/// Keep vertical navigation inside the index. Each initial is a real focus
/// destination so that Up doesn't land on the tab bar above a single tall button.
struct TVLibraryAlphabetRail: View {
    let grid: CGRect
    let viewport: CGSize
    let letters: [String]
    let highlighted: String?
    let onLetter: (String) -> Void
    let onCommit: (String) -> Void

    @FocusState private var focused: String?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let index = (focused ?? highlighted).flatMap { letters.firstIndex(of: $0) } ?? 0
        let layout = TVLibraryAlphabetLayout(grid: grid, viewport: viewport, count: letters.count, selection: index)
        let step = TVLibraryAlphabetLayout.step
        if !layout.visible.isEmpty {
            VStack(spacing: 0) {
                ForEach(Array(letters.enumerated()), id: \.element) { offset, letter in
                    let active = offset == index
                    Button { onCommit(letter) } label: {
                        Text(verbatim: letter)
                            .font(.system(size: 31, weight: active ? .bold : .medium))
                            .foregroundStyle(active && focused != nil ? Color.black : Color.primary.opacity(active ? 1 : 0.76))
                            .lineLimit(1)
                            .minimumScaleFactor(0.7)
                            .frame(width: layout.frame.width, height: step)
                            .background {
                                if active {
                                    Circle().fill(focused != nil ? Color.white : Color.primary.opacity(0.20))
                                }
                            }
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(BareButtonStyle())
                    .focusEffectDisabled()
                    .focused($focused, equals: letter)
                    // Enter from any row without changing the selected initial.
                    .disabled(!layout.visible.contains(offset) || (focused == nil && !active))
                    .accessibilityHidden(!layout.visible.contains(offset))
                    .accessibilityLabel(Text("library.alphabetRail.label"))
                    .accessibilityValue(Text(verbatim: letter))
                    .accessibilityIdentifier("library.alphabet")
                    .onMoveCommand { direction in
                        // Capture this button's letter before the engine picks a nearby poster.
                        if direction == .left { onCommit(letter) }
                    }
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .offset(y: -CGFloat(layout.visible.lowerBound) * step)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: layout.visible.lowerBound)
            .frame(height: CGFloat(layout.visible.count) * step, alignment: .top)
            .clipped()
            .padding(.vertical, TVLibraryAlphabetLayout.padding)
            .background(.primary.opacity(focused != nil ? 0.13 : 0.06), in: .capsule)
            .focusSection()
            .onChange(of: focused) { previous, next in
                if previous != nil, let next { onLetter(next) }
            }
            .position(x: layout.frame.midX, y: layout.frame.midY)
        }
    }
}

/// The label draws its own focus state; the system lift would double it.
private struct RailLetterButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
    }
}
#endif

private struct ShakeEffect: GeometryEffect {
    var shakes: CGFloat
    var animatableData: CGFloat {
        get { shakes }
        set { shakes = newValue }
    }

    func effectValue(size: CGSize) -> ProjectionTransform {
        ProjectionTransform(CGAffineTransform(translationX: 6 * sin(shakes * .pi * 4), y: 0))
    }
}
