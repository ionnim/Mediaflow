import SwiftUI

nonisolated enum YearRecapNavigation {
    static func tap(x: CGFloat, width: CGFloat) -> Int { x < width / 2 ? -1 : 1 }

    static func swipe(_ delta: CGSize) -> Int? {
        guard abs(delta.width) >= max(36, abs(delta.height) * 1.4) else { return nil }
        return delta.width < 0 ? 1 : -1
    }
}

struct YearRecapView: View {
    let isSessionCurrent: @MainActor () -> Bool
    @Environment(\.appState) private var appState
    @Environment(\.dependencies) private var dependencies
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.pageBackground) private var pageBackground
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @FocusState private var slideFocused: Bool
    @State private var model: YearRecapViewModel
    @State private var year: Int
    @State private var slide: YearRecapReport.Slide = .cover
    @State private var retry = 0
    @State private var answers: [YearRecapReport.Slide: Int] = [:]
    @State private var reserveRequests = false
    @State private var ticketWasShown = false
    @State private var answerPulse = 0
    @State private var isClosing = false
    @State private var initialReport: YearRecapReport?
    private let onClose: (() -> Void)?

    private struct LoadKey: Equatable {
        let year: Int
        let retry: Int
        let active: Bool
    }

    init(source: any YearRecapProviding, isSessionCurrent: @escaping @MainActor () -> Bool,
         initialReport: YearRecapReport? = nil, onClose: (() -> Void)? = nil) {
        self.isSessionCurrent = isSessionCurrent
        self.onClose = onClose
        _model = State(initialValue: YearRecapViewModel(source: source, isCurrent: isSessionCurrent))
        _initialReport = State(initialValue: initialReport)
        _year = State(initialValue: initialReport?.year ?? YearRecapCalendar.year(at: .now))
    }

    var body: some View {
        let isCurrent = isSessionCurrent() && (model.requests.map {
            ownsRequests(serverID: $0.serverID, userID: $0.userID, generation: $0.sessionGeneration)
        } ?? true)
        let isActive = !isClosing && isCurrent && scenePhase != .background
        let key = LoadKey(year: year, retry: retry, active: isActive)
        Group {
            if isActive {
                if case .report(let report) = model.state, report.year != year {
                    presentation(.loading, requestCount: nil)
                } else {
                    presentation(model.state, requestCount: model.requests?.count)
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
            if phase == .background { clear() }
        }
        .onChange(of: appState.pendingDeepLink?.id) { _, incoming in
            if incoming != nil { close() }
        }
        .onDisappear { clear() }
        #if os(iOS)
        .sensoryFeedback(.selection, trigger: slide) { _, _ in !reduceMotion }
        .sensoryFeedback(.success, trigger: answerPulse) { _, _ in !reduceMotion }
        #endif
        .task(id: key) {
            guard key.active else { return }
            reserveRequests = dependencies.myRequestsSeerrUserID != nil && dependencies.seerrClient.sessionCookie != nil
            let prepared = initialReport
            initialReport = nil
            await model.refresh(year: key.year, initialReport: prepared) { report in
                await loadRequests(for: report)
            }
        }
    }

    private func ownsRequests(serverID: String, userID: Int, generation: UInt64) -> Bool {
        let client = dependencies.seerrClient
        return client.sessionGeneration == generation && client.sessionCookie != nil
            && client.serverID == serverID && appState.activeSeerrServer?.id == serverID
            && dependencies.myRequestsSeerrUserID == userID
    }

    private func loadRequests(for report: YearRecapReport) async -> YearRecapRequests? {
        let client = dependencies.seerrClient
        guard let profile = appState.profileKey, let userID = dependencies.myRequestsSeerrUserID,
              let serverID = client.serverID else { return nil }
        let generation = client.sessionGeneration
        let current: @MainActor () -> Bool = {
            !Task.isCancelled && isSessionCurrent() && profile == appState.profileKey && ownsRequests(serverID: serverID, userID: userID, generation: generation)
        }
        guard current() else { return nil }
        let span = PerformanceIntervals.shared.begin(.recapRequests)
        defer { if span.isOpen { span.finish(current() ? .failed : .cancelled) } }
        guard let values = try? await dependencies.seerrRequestService.yearRecapSummary(
            userID: userID, from: YearRecapCalendar.date(report.fromUtcMs), until: YearRecapCalendar.date(report.untilUtcMs),
            profile: profile, sessionIsCurrent: current
        ), current() else { return nil }
        let watched = values.count > 0 && values.matches.count == values.count
            ? await model.matches(values.matches, report: report) : nil
        guard current() else { return nil }
        span.finish(.success)
        return YearRecapRequests(serverID: serverID, userID: userID, sessionGeneration: generation, count: values.count,
                                 available: values.known ? values.available : nil, watched: watched)
    }

    private func presentation(_ state: YearRecapViewModel.State, requestCount: Int?) -> some View {
        let report: YearRecapReport? = if case .report(let snapshot) = state { snapshot } else { nil }
        let story = report.map { YearRecapStory($0, highlights: model.highlights, requestCount: requestCount,
            availableCount: model.requests?.available, watchedCount: model.requests?.watched, reserveRequests: reserveRequests) }
        let preview = model.preparing.flatMap { $0.year == year ? YearRecapStory($0) : nil }
        let slides = story?.slides ?? []
        let step = slides.firstIndex(of: slide) ?? 0
        let currentSlide = slides.isEmpty ? nil : slides[step]
        return VStack(spacing: 0) {
            header(step: step, slides: slides, preparing: preview != nil)
                .padding(.horizontal, horizontalInset)
                .padding(.top, 12)
                .focusSectionCompat()

            GeometryReader { proxy in
                if let story, let currentSlide {
                    slideSurface(story: story, current: currentSlide, step: step, slides: slides, size: proxy.size)
                } else if let preview {
                    // Show the actual cover, with no slide count or gestures until the deck is complete.
                    slideLayout(story: preview, current: .cover, size: proxy.size)
                } else {
                    status(state, requestCount: requestCount)
                        .padding(.horizontal, horizontalInset)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
        .background {
            if let currentSlide {
                YearRecapBackdrop(slide: currentSlide, tint: posterTint(story, currentSlide)).ignoresSafeArea()
                    .animation(reduceMotion ? nil : .easeInOut(duration: 0.65), value: currentSlide)
            } else if state == .loading {
                YearRecapBackdrop(slide: .cover).ignoresSafeArea()
            }
        }
        .task(id: report?.fromUtcMs) {
            // At most two downloads at once. The first pair can paint the cover
            // while subsequent visible feature posters are warming up.
            guard let story else { return }
            let queue = story.artworkQueue
            async let artwork: Void = model.loadArtwork(after: queue.first)
            for title in queue.dropFirst() {
                guard !Task.isCancelled else { return }
                _ = await model.poster(for: title)
            }
            await artwork
        }
        .defaultFocus($slideFocused, true)
        .onChange(of: preview != nil || currentSlide != nil, initial: true) { _, visible in
            guard visible, isSessionCurrent(), let key = appState.profileKey else { return }
            let profile = ProfileRef(serverID: key.serverID, userID: key.userID)
            dependencies.yearRecapLaunch.markPresented(profile, year: year)
        }
        .onChange(of: !slides.isEmpty, initial: true) { _, ready in
            if ready { slideFocused = true }
        }
        .onChange(of: currentSlide) { _, next in
            if let next { slide = next }
            if next == .requests && requestCount == nil { ticketWasShown = true }
        }
    }

    private func header(step: Int, slides: [YearRecapReport.Slide], preparing: Bool) -> some View {
        let count = slides.count
        return VStack(spacing: 12) {
            HStack(spacing: 12) {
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
                Spacer(minLength: 0)
                if preparing {
                    ProgressView().accessibilityLabel("stats.recap.loading")
                        .accessibilityIdentifier("statistics.recap.loading")
                } else if count > 0 {
                    Text(verbatim: "\(step + 1) / \(count)")
                        .font(.subheadline.monospacedDigit().weight(.bold))
                        .accessibilityHidden(true)
                }
                closeButton
            }
            if preparing {
                Color.clear.frame(height: 3).accessibilityHidden(true)
            } else if count > 0 {
                HStack(spacing: 5) {
                    ForEach(0..<count, id: \.self) { index in
                        Capsule()
                            .fill(.primary.opacity(index == step ? 0.95 : (index < step ? 0.45 : 0.15)))
                            .frame(height: 3)
                    }
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("stats.recap.progress \(step + 1) \(count)")
                .accessibilityAdjustableAction { direction in
                    navigate(direction == .increment ? 1 : -1, step: step, slides: slides)
                }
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
                #if os(tvOS)
                .tvIconButtonFace(diameter: 58)
                #endif
        }
        #if os(tvOS)
        .tvIconButtonStyle()
        #else
        .buttonStyle(.glass)
        .foregroundStyle(.primary)
        #endif
        .accessibilityIdentifier("statistics.recap.close")
        #if !os(tvOS)
        .keyboardShortcut(.cancelAction)
        #endif
    }

    private func posterTint(_ story: YearRecapStory?, _ slide: YearRecapReport.Slide) -> Color? {
        guard let story else { return nil }
        let title: YearRecapReport.Title?
        switch slide {
        case .cover, .firstMovie: title = story.spotlight?.firstMovie ?? story.posterTitles.first
        case .rewatch: title = story.movie
        case .series: title = story.highlights?.series
        case .marathon: title = story.series
        default: return nil
        }
        return title.flatMap { model.tints[$0.id] }
    }

    private func slideLayout(story: YearRecapStory, current: YearRecapReport.Slide, size: CGSize) -> some View {
        let wide = size.width > size.height && size.width >= 560
        let height = max(1, size.height - 32)
        let content = current == .requests && ticketWasShown
            ? YearRecapStory(story.report, highlights: story.highlights) : story
        return Group {
            if current == .finale {
                YearRecapFinale(story: story, posters: model.posters, genrePosterIDs: model.genrePosterIDs,
                                wide: wide, height: height)
            } else if let quiz = story.quiz(current), answers[current] == nil {
                RecapQuizView(quiz: quiz, wide: wide, height: height) { answer in
                    if answer == quiz.answer { answerPulse += 1 }
                    withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.32)) { answers[current] = answer }
                    slideFocused = true
                }
            } else {
                let reveal: YearRecapReport.Slide = current == .quizTime ? .time : current == .quizMovies ? .format : current
                VStack(spacing: 8) {
                    if let choice = answers[current], let quiz = story.quiz(current) {
                        let correct = choice == quiz.answer
                        let ru = Locale.current.language.languageCode == "ru"
                        let reaction = correct ? (ru ? "Угадали!" : "You got it!") : (ru ? "Правильный ответ" : "The answer")
                        Label("\(reaction)  \(quiz.answer.formatted()) \(quiz.unit)", systemImage: correct ? "checkmark.seal.fill" : "sparkles")
                            .font(.headline).padding(.horizontal, 16).padding(.vertical, 8)
                            .background(.thinMaterial, in: Capsule())
                            .accessibilityAddTraits(.isHeader)
                    }
                    YearRecapSlideView(story: content, slide: reveal, wide: wide,
                        height: height - (answers[current] == nil ? 0 : 64), poster: model.poster(for:), posters: model.posters,
                        actorPortrait: model.actorPortrait)
                }
            }
        }
            .id(current)
            .transition(.opacity)
            .padding(.horizontal, horizontalInset)
            .frame(maxWidth: 1120)
            .frame(width: size.width, height: size.height)
    }

    private func slideSurface(story: YearRecapStory, current: YearRecapReport.Slide, step: Int,
                              slides: [YearRecapReport.Slide], size: CGSize) -> some View {
        let turn = { (delta: Int) in navigate(delta, step: step, slides: slides) }
        let asking = story.quiz(current) != nil && answers[current] == nil
        return slideLayout(story: story, current: current, size: size)
            .contentShape(Rectangle())
            .focusable(!asking)
            .focused($slideFocused)
            .focusEffectDisabled()
            #if os(tvOS)
            .onMoveCommand { direction in
                if direction == .left { turn(-1) }
                if direction == .right { turn(1) }
            }
            .onTapGesture { if !asking { turn(1) } }
            #else
            .onKeyPress(.leftArrow) { turn(-1); return .handled }
            .onKeyPress(.rightArrow) { turn(1); return .handled }
            .simultaneousGesture(
                DragGesture(minimumDistance: 16).exclusively(before: SpatialTapGesture())
                    .onEnded { value in
                        switch value {
                        case .first(let drag):
                            if let delta = YearRecapNavigation.swipe(drag.translation) { turn(delta) }
                        case .second(let tap):
                            guard !asking, current != .finale || tap.location.y < size.height - 96 else { return }
                            turn(YearRecapNavigation.tap(x: tap.location.x, width: size.width))
                        }
                    }
            )
            #endif
            .accessibilityElement(children: .contain)
            .accessibilityScrollAction { edge in
                if edge == .leading { turn(1) }
                if edge == .trailing { turn(-1) }
            }
    }

    private func navigate(_ delta: Int, step: Int, slides: [YearRecapReport.Slide]) {
        guard slides.indices.contains(step), slides[step] == slide else { return }
        let next = step + delta
        if next == slides.count { close() }
        else if slides.indices.contains(next) {
            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.25)) { slide = slides[next] }
        }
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

    private func close() {
        // A dismissed cover can outlive its presentation while the session changes again.
        guard !isClosing else { return }
        isClosing = true
        clear()
        if let onClose { onClose() } else { dismiss() }
    }

    private func clear() {
        model.clear()
        answers.removeAll()
        ticketWasShown = false
        reserveRequests = false
        initialReport = nil
    }
}

struct RecapQuizView: View {
    let quiz: YearRecapStory.Quiz
    let wide: Bool
    let height: CGFloat
    let answer: (Int) -> Void
    @Environment(\.locale) private var locale

    var body: some View {
        let layout = wide ? AnyLayout(HStackLayout(spacing: 36)) : AnyLayout(VStackLayout(spacing: 24))
        layout {
            VStack(spacing: 14) {
                let size = max(50, min(160, height * 0.22))
                ZStack(alignment: .bottomTrailing) {
                    YearRecapProp(object: quiz.unit.isEmpty ? .television : .reel)
                        .frame(width: size, height: size)
                        .rotationEffect(.degrees(-9))
                    Text(verbatim: "?")
                        .font(.system(size: size * 0.29, weight: .black, design: .rounded))
                        .foregroundStyle(.black)
                        .frame(width: size * 0.43, height: size * 0.43)
                        .background(Color(red: 1, green: 0.91, blue: 0.49), in: Circle())
                        .shadow(color: .black.opacity(0.23), radius: 5, y: 3)
                        .rotationEffect(.degrees(11))
                }
                .accessibilityHidden(true)
                Text(locale.language.languageCode == "ru" ? "УГАДАЙТЕ РЕЗУЛЬТАТ" : "TAKE A GUESS")
                    .font(.caption.bold()).tracking(2)
                Text(verbatim: quiz.prompt)
                    .font(.system(.largeTitle, design: .rounded, weight: .black))
                    .minimumScaleFactor(0.7).multilineTextAlignment(.center)
                    .accessibilityAddTraits(.isHeader)
            }
            .frame(maxWidth: .infinity)
            VStack(spacing: wide ? 10 : 14) {
                ForEach(quiz.options, id: \.self) { value in
                    Button { answer(value) } label: {
                        Text(verbatim: quiz.unit.isEmpty ? value.formatted() : "\(value.formatted()) \(quiz.unit)")
                            .font(.title2.bold().monospacedDigit())
                            .frame(maxWidth: .infinity, minHeight: max(42, min(80, height * 0.1)))
                    }
                    .buttonStyle(.glass)
                    .foregroundStyle(.primary)
                    .accessibilityIdentifier("statistics.recap.guess.\(value)")
                }
            }
            .frame(maxWidth: 420)
        }
        .fixedSize(horizontal: false, vertical: true)
        .visualEffect { view, geometry in
            view.scaleEffect(min(1, height / max(1, geometry.size.height)))
        }
    }
}
