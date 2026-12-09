import SwiftUI

enum YearRecapMode: Identifiable {
    case personal, demo
    var id: Self { self }
}

struct YearRecapView: View {
    let mode: YearRecapMode
    let isSessionCurrent: @MainActor () -> Bool
    @Environment(\.appState) private var appState
    @Environment(\.dependencies) private var dependencies
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.pageBackground) private var pageBackground
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var typeSize
    #if os(tvOS)
    @FocusState private var advanceFocused: Bool
    #endif
    @State private var model: YearRecapViewModel
    @State private var year: Int
    @State private var slide: YearRecapReport.Slide = .cover
    @State private var retry = 0
    @State private var seerrCount: (key: SeerrLoadKey, value: Int)?

    private struct LoadKey: Equatable {
        let year: Int
        let retry: Int
        let active: Bool
    }

    private struct SeerrLoadKey: Equatable {
        let report: LoadKey
        let serverID: String
        let userID: Int
        let sessionGeneration: UInt64
        let from: Date
        let until: Date
    }

    init(mode: YearRecapMode, source: any YearRecapProviding, isSessionCurrent: @escaping @MainActor () -> Bool) {
        self.mode = mode
        self.isSessionCurrent = isSessionCurrent
        _model = State(initialValue: YearRecapViewModel(source: source, isCurrent: isSessionCurrent))
        let current = YearRecapCalendar.year(at: .now)
        _year = State(initialValue: mode == .demo ? current - 1 : current)
    }

    var body: some View {
        let isCurrent = isSessionCurrent()
        let isActive = isCurrent && scenePhase == .active
        let key = LoadKey(year: year, retry: retry, active: isActive)
        let seerrKey = seerrLoad(for: key)
        let requestCount = seerrKey != nil && seerrCount?.key == seerrKey ? seerrCount?.value : nil
        Group {
            if isActive {
                if mode == .demo {
                    presentation(.report(.demo(year: year)), requestCount: 12)
                } else if case .report(let report) = model.state, report.year != year {
                    presentation(.loading, requestCount: nil)
                } else {
                    presentation(model.state, requestCount: requestCount)
                }
            } else {
                Color.clear.accessibilityHidden(true)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background { pageBackground.ignoresSafeArea() }
        .privacySensitive()
        .interactiveDismissDisabled()
        .onExitCommandCompat { close() }
        .onChange(of: isCurrent, initial: true) { _, current in
            if !current { close() }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active { clear() }
        }
        .onChange(of: seerrKey) { _, next in
            if seerrCount?.key != next { seerrCount = nil }
        }
        .onDisappear { clear() }
        .task(id: key) {
            guard mode == .personal, key.active else { return }
            clear()
            await model.refresh(year: key.year)
        }
        .task(id: seerrKey) {
            guard let seerrKey, accepts(seerrKey) else { return }
            let count = try? await dependencies.seerrRequestService.yearRecapRequestCount(
                userID: seerrKey.userID, from: seerrKey.from, until: seerrKey.until,
                sessionIsCurrent: { accepts(seerrKey) }
            )
            if let count, accepts(seerrKey) { seerrCount = (seerrKey, count) }
        }
    }

    private func seerrLoad(for key: LoadKey) -> SeerrLoadKey? {
        let client = dependencies.seerrClient
        guard mode == .personal, key.active, case .report(let report) = model.state, report.year == key.year,
              let userID = dependencies.myRequestsSeerrUserID, let serverID = client.serverID,
              serverID == appState.activeSeerrServer?.id, client.sessionCookie != nil else { return nil }
        return SeerrLoadKey(report: key, serverID: serverID, userID: userID, sessionGeneration: client.sessionGeneration,
                            from: YearRecapCalendar.date(report.fromUtcMs), until: YearRecapCalendar.date(report.untilUtcMs))
    }

    private func accepts(_ key: SeerrLoadKey) -> Bool {
        guard !Task.isCancelled, isSessionCurrent() else { return false }
        return seerrLoad(for: LoadKey(year: year, retry: retry, active: scenePhase == .active)) == key
    }

    private func presentation(_ state: YearRecapViewModel.State, requestCount: Int?) -> some View {
        let report: YearRecapReport? = if case .report(let snapshot) = state { snapshot } else { nil }
        let slides = report?.slides ?? []
        let step = slides.firstIndex(of: slide) ?? 0
        let currentSlide = slides.isEmpty ? nil : slides[step]
        return VStack(spacing: 0) {
            header(step: step, count: slides.count)
                .padding(.horizontal, horizontalInset)
                .padding(.top, 12)
                .focusSectionCompat()

            GeometryReader { proxy in
                ScrollView {
                    Group {
                        if let report, let currentSlide {
                            YearRecapSlideView(report: report, slide: currentSlide, isDemo: mode == .demo,
                                               wide: proxy.size.width >= 720 && !typeSize.isAccessibilitySize,
                                               requestCount: requestCount,
                                               poster: model.poster(for:))
                                .id(currentSlide)
                                .transition(.opacity)
                        } else {
                            status(state, requestCount: requestCount)
                        }
                    }
                    .padding(.horizontal, horizontalInset)
                    .padding(.vertical, 16)
                    .frame(maxWidth: 1120)
                    .frame(minHeight: proxy.size.height)
                    .frame(maxWidth: .infinity)
                }
                .scrollBounceBehavior(.basedOnSize)
                .id(currentSlide)
            }

            if !slides.isEmpty {
                navigation(step: step, slides: slides)
                    .padding(.horizontal, horizontalInset)
                    .padding(.vertical, 12)
                    .focusSectionCompat()
            }
        }
        #if os(tvOS)
        .defaultFocus($advanceFocused, true)
        .onChange(of: !slides.isEmpty, initial: true) { _, ready in
            if ready { advanceFocused = true }
        }
        #endif
        .onChange(of: currentSlide) { _, next in
            if let next { slide = next }
        }
    }

    private func header(step: Int, count: Int) -> some View {
        VStack(spacing: 12) {
            HStack(spacing: 12) {
                if mode == .demo {
                    Label("stats.recap.demo", systemImage: "sparkles")
                        .font(.subheadline.weight(.semibold))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(.primary.opacity(0.09), in: Capsule())
                        .accessibilityIdentifier("statistics.recap.demoBadge")
                } else {
                    Menu {
                        let current = YearRecapCalendar.year(at: .now)
                        ForEach([current, current - 1], id: \.self) { option in
                            yearOption(option)
                        }
                        if current - 2 >= YearRecapCalendar.firstSupportedYear {
                            Menu("stats.recap.earlierYears") {
                                ForEach((YearRecapCalendar.firstSupportedYear...(current - 2)).reversed(), id: \.self) { option in
                                    yearOption(option)
                                }
                            }
                        }
                    } label: {
                        Label(String(year), systemImage: "calendar")
                    }
                    .buttonStyle(.glass)
                    .foregroundStyle(.primary)
                    .accessibilityLabel("stats.recap.selectYear \(String(year))")
                }
                Spacer(minLength: 0)
                closeButton
            }
            if count > 0 {
                HStack(spacing: 5) {
                    ForEach(0..<count, id: \.self) { index in
                        Capsule()
                            .fill(.primary.opacity(index == step ? 0.95 : (index < step ? 0.45 : 0.15)))
                            .frame(height: 3)
                    }
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("stats.recap.progress \(step + 1) \(count)")
            }
        }
        .frame(maxWidth: 1120)
        .frame(maxWidth: .infinity)
    }

    private func yearOption(_ option: Int) -> some View {
        Button {
            guard option != year else { return }
            clear()
            slide = .cover
            year = option
        } label: {
            if option == year {
                Label(String(option), systemImage: "checkmark")
            } else {
                Text(String(option))
            }
        }
    }

    private var closeButton: some View {
        Button(action: close) {
            Label("common.close", systemImage: "xmark")
                .labelStyle(.iconOnly)
        }
        .buttonStyle(.glass)
        .foregroundStyle(.primary)
        .accessibilityIdentifier("statistics.recap.close")
        #if !os(tvOS)
        .keyboardShortcut(.cancelAction)
        #endif
    }

    private func navigation(step: Int, slides: [YearRecapReport.Slide]) -> some View {
        let isFinal = step + 1 == slides.count
        return HStack(spacing: 12) {
            Button { move(to: slides[step - 1]) } label: {
                Label("common.back", systemImage: "chevron.backward")
            }
            .disabled(step == 0)
            .opacity(step == 0 ? 0.45 : 1)
            .accessibilityIdentifier("statistics.recap.back")
            #if !os(tvOS)
            .keyboardShortcut(.leftArrow, modifiers: [])
            #endif
            Spacer(minLength: 0)
            Button {
                if isFinal { close() }
                else { move(to: slides[step + 1]) }
            } label: {
                if isFinal {
                    Text("stats.recap.done")
                } else {
                    Label("stats.recap.next", systemImage: "chevron.forward")
                }
            }
            .accessibilityIdentifier(isFinal ? "statistics.recap.done" : "statistics.recap.next")
            #if os(tvOS)
            .focused($advanceFocused)
            #else
            .keyboardShortcut(.rightArrow, modifiers: [])
            #endif
        }
        .buttonStyle(.glass)
        .foregroundStyle(.primary)
        .frame(maxWidth: 1120)
        .frame(maxWidth: .infinity)
    }

    @ViewBuilder private func status(_ state: YearRecapViewModel.State, requestCount: Int?) -> some View {
        switch state {
        case .loading:
            ProgressView("stats.recap.loading").accessibilityIdentifier("statistics.recap.loading")
        case .report(let report):
            let message: LocalizedStringKey = switch report.empty {
            case .noHistory: "stats.recap.empty.noHistory"
            case .partialHistory: "stats.recap.empty.partial"
            case .noConfirmedViews: "stats.recap.empty.unconfirmed"
            case .zero, nil: "stats.recap.empty.zero"
            }
            notice("stats.recap.empty.title", message: message, symbol: "film") {
                YearRecapCoverageView(report: report)
                if let requestCount {
                    YearRecapMetricTile.requests(requestCount).frame(maxWidth: 280)
                }
            }
        case .unavailable:
            notice("stats.recap.unavailable.title", message: "stats.recap.unavailable.message", symbol: "puzzlepiece.extension") {}
        case .denied:
            notice("stats.recap.denied.title", message: "stats.recap.denied.message", symbol: "lock.shield") { retryButton }
        case .failed:
            notice("stats.recap.failed.title", message: "stats.recap.failed.message", symbol: "exclamationmark.triangle") { retryButton }
        }
    }

    private func notice<Content: View>(_ title: LocalizedStringKey, message: LocalizedStringKey, symbol: String,
                                       @ViewBuilder content: () -> Content) -> some View {
        VStack(spacing: 14) {
            Image(systemName: symbol).font(.largeTitle).accessibilityHidden(true)
            Text(title).font(.title2.bold()).accessibilityAddTraits(.isHeader)
            Text(message).foregroundStyle(.secondary)
            content()
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: 520)
        .accessibilityIdentifier("statistics.recap.status")
    }

    private var retryButton: some View {
        Button("stats.error.retry") {
            clear()
            slide = .cover
            retry &+= 1
        }
        .buttonStyle(.glass)
        .foregroundStyle(.primary)
    }

    private var horizontalInset: CGFloat {
        #if os(tvOS)
        72
        #else
        24
        #endif
    }

    private func move(to next: YearRecapReport.Slide) {
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.25)) { slide = next }
    }

    private func close() {
        clear()
        dismiss()
    }

    private func clear() {
        model.clear()
        seerrCount = nil
    }
}
