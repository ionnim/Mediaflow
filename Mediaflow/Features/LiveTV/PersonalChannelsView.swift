import SwiftUI

/// The labels change only at programme boundaries. Long films schedule one update even when
/// several channel cards are on screen. Short videos still turn over at their exact end time.
struct ChannelGuideTimeline: TimelineSchedule {
    let schedule: LibraryChannelSchedule

    func entries(from startDate: Date, mode: TimelineScheduleMode) -> AnySequence<Date> {
        AnySequence(sequence(first: startDate) { date in
            guard let program = schedule.programs(at: date, count: 1).first else { return nil }
            return program.start > date ? program.start : program.end
        })
    }
}

struct PersonalChannelsView: View {
    let store: LibraryChannelStore
    let tint: Color
    let onWatch: (LibraryChannel) -> Void
    let onRetry: () -> Void

    @Environment(\.appState) private var appState
    @Environment(\.horizontalSizeClass) private var sizeClass
    #if os(tvOS)
    @Environment(\.shellPaysLeadingInset) private var shellPaysLeading
    #endif
    @State private var settings = false
    @State private var selected: LibraryChannel?

    private var usesStackedHeader: Bool {
        #if os(iOS)
        UIDevice.current.userInterfaceIdiom == .pad
        #elseif os(tvOS)
        true
        #else
        false
        #endif
    }

    var body: some View {
        let groups = store.visibleChannelGroups
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 12) {
                channelHeader.padding(.bottom, 6)
                if store.isLoadingSchedule { ProgressView("Загрузка медиатеки…").tint(.primary) }
                if let error = store.errorMessage {
                    retry(error)
                }
                if store.hasSchedule && groups.isEmpty {
                    let hasHidden = store.channels.contains { $0.isHidden && store.isAvailable($0) }
                    Text(hasHidden ? "Каналы скрыты. Их можно вернуть в настройках." :
                        "В этой медиатеке нет доступных видео для эфира.")
                        .foregroundStyle(.secondary)
                }
                if store.usesUnratedExamples {
                    Text("У фильмов в этой медиатеке нет оценок. Примеры подобраны по жанру.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                ForEach(groups) { group in
                    Section {
                        ForEach(group.channels) { channel in channelRow(channel) }
                    } header: {
                        Text(verbatim: group.title)
                            .font(.headline)
                            .accessibilityAddTraits(.isHeader)
                            .padding(.top, 6)
                    }
                }
            }
            #if os(tvOS)
            .padding(.leading, LayoutMetrics.tv.rowLeading(shellPaysLeading: shellPaysLeading) + 12)
            .padding(.trailing, LayoutMetrics.tv.rowInset + 12)
            #else
            .padding(.horizontal, sizeClass == .compact ? 16 : 60)
            #endif
            .padding(.top, usesStackedHeader || sizeClass == .compact ? 16 : 30)
            .padding(.bottom, sizeClass == .compact ? 16 : 30)
            #if !os(tvOS)
            .frame(maxWidth: 1300)
            #endif
            .frame(maxWidth: .infinity)
        }
        .drivesShellBar()
        .menuPresentation(isPresented: $settings, panel: .plain) { PersonalChannelSettingsView(store: store) }
        .menuPresentation(item: $selected, panel: .plain) { channel in
            PersonalChannelGuide(channel: channel, schedule: store.schedule(for: channel),
                                 tint: tint, onPlay: {
                selected = nil
                onWatch(channel)
            }, onChoose: {
                selected = nil
                #if os(iOS) || os(tvOS)
                appState.requestedTab = .mediaLibrary
                #else
                appState.requestedTab = .home
                #endif
            })
        }
    }

    @ViewBuilder
    private var channelHeader: some View {
        if usesStackedHeader {
            stackedHeader
        } else {
            ViewThatFits(in: .horizontal) {
                HStack {
                    heading
                    Spacer()
                    settingsButton
                }
                stackedHeader
            }
        }
    }

    private var stackedHeader: some View {
        VStack(alignment: .leading, spacing: 8) {
            heading
            settingsButton
        }
        #if os(tvOS)
        .frame(maxWidth: .infinity, alignment: .leading)
        .focusSection()
        #endif
    }

    private var heading: some View {
        Text("Каналы из медиатеки").font(.title2.bold())
            .accessibilityAddTraits(.isHeader)
    }

    private var settingsButton: some View {
        Button { settings = true } label: {
            Label("Настроить каналы", systemImage: "slider.horizontal.3")
                #if os(tvOS)
                .padding(.horizontal, 22)
                .frame(minHeight: 54)
                .glassEffect(.regular, in: .capsule)
                #endif
        }
            .font(.subheadline.weight(.semibold))
            #if os(tvOS)
            .buttonStyle(GhostTileButtonStyle(cornerRadius: 27))
            #endif
            #if os(iOS) || os(tvOS)
            .foregroundStyle(.primary)
            #endif
            .accessibilityIdentifier("personalChannels.settings")
    }

    private func channelRow(_ channel: LibraryChannel) -> some View {
        let schedule = store.schedule(for: channel)
        return HStack(spacing: 12) {
            Button {
                selected = channel
            } label: {
                HStack(spacing: 12) {
                    PersonalChannelLogo(channel: channel, size: sizeClass == .compact ? 50 : 72)
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 6) {
                            if let number = channel.sourceNumber {
                                Text(number).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                            }
                            Text(channel.name).font(.headline).lineLimit(2)
                        }
                        TimelineView(ChannelGuideTimeline(schedule: schedule)) { clock in
                            let programs = schedule.programs(at: clock.date, count: 2)
                            if let now = programs.first {
                                let isAiring = now.start <= clock.date
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(isAiring ? "Сейчас — \(now.title)" : "Эфир с \(now.start.formatted(date: .omitted, time: .shortened))")
                                        .font(.subheadline.weight(.semibold)).lineLimit(2)
                                        #if os(iOS)
                                        .foregroundStyle(isAiring ? Color.blue : .primary)
                                        #endif
                                    if let next = isAiring ? programs.dropFirst().first : now {
                                        Text("\(next.start.formatted(date: .omitted, time: .shortened)) · \(next.title)")
                                            .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                    }
                                }
                            } else if !store.isLoadingSchedule {
                                Text(channel.source == .favorites ? "Добавьте видео в избранное" : "Подборка пуста")
                                    .font(.subheadline).foregroundStyle(.secondary)
                            }
                        }
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
                #if os(tvOS)
                .padding(8)
                #endif
            }
            #if os(tvOS)
            .buttonStyle(GhostTileButtonStyle(cornerRadius: 12))
            #else
            .buttonStyle(.plain)
            #endif
            .accessibilityIdentifier("personalChannels.guide." + channel.id)

            if schedule.itemCount > 0 {
                Button { onWatch(channel) } label: {
                    #if os(tvOS)
                    Image(systemName: "play.fill")
                        .font(.headline.weight(.semibold))
                        .frame(width: 56, height: 56)
                        .glassEffect(.regular, in: .circle)
                    #else
                    Image(systemName: "play.circle.fill").font(.title2).foregroundStyle(tint)
                        .padding(6)
                    #endif
                }
                #if os(tvOS)
                .buttonStyle(GhostTileButtonStyle(cornerRadius: 28))
                .foregroundStyle(.primary)
                #endif
                .accessibilityLabel("Смотреть \(channel.name)")
                .accessibilityIdentifier("personalChannels.watch." + channel.id)
            }
        }
        .padding(12)
        #if os(tvOS)
        .background(Color.primary.opacity(0.08), in: .rect(cornerRadius: 16))
        #elseif os(iOS)
        .mobileLiveTVChannelBackground()
        #else
        .background(Color.Theme.surfaceElevated, in: RoundedRectangle(cornerRadius: 16))
        #endif
    }

    private func retry(_ message: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(message).foregroundStyle(.secondary)
            Button("Повторить", action: onRetry)
        }
    }
}

private struct PersonalChannelGuide: View {
    let channel: LibraryChannel
    let schedule: LibraryChannelSchedule
    let tint: Color
    let onPlay: () -> Void
    let onChoose: () -> Void
    @Environment(\.dismiss) private var dismiss

    private var isExampleProgram: Bool {
        if channel.source == .automatic(LibraryChannelCatalog.hitsNumber) { return true }
        guard case let .lineup(ids) = channel.source, !ids.isEmpty,
              let suggested = channel.suggestedItemIDs else { return false }
        return ids.allSatisfy(suggested.contains)
    }

    var body: some View {
        NavigationStack {
            TimelineView(ChannelGuideTimeline(schedule: schedule)) { clock in
                let programs = schedule.programs(at: clock.date, count: 16)
                List {
                    HStack(spacing: 16) {
                        PersonalChannelLogo(channel: channel, size: 60)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(channel.name).font(.title3.bold())
                            if let number = channel.sourceNumber {
                                if isExampleProgram {
                                    Text("Канал \(number) · Пример программы").foregroundStyle(.secondary)
                                } else {
                                    Text("Канал \(number) · Локальная программа").foregroundStyle(.secondary)
                                }
                            } else if channel.isExample {
                                Text("Пример канала").foregroundStyle(.secondary)
                            }
                        }
                    }
                    if !programs.isEmpty {
                        Button(action: onPlay) {
                            Label("Смотреть эфир", systemImage: "play.fill")
                        }
                        .accessibilityIdentifier("personalChannels.guide.watch")
                        Section("Программа") {
                            ForEach(programs) { program in
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(program.start.formatted(date: .abbreviated, time: .shortened))
                                        .font(.caption.monospacedDigit())
                                        .foregroundStyle(program.start <= clock.date && clock.date < program.end ? tint : .secondary)
                                    Text(program.title).font(.body)
                                }
                                .accessibilityElement(children: .combine)
                            }
                        }
                    } else if channel.source == .favorites {
                        Text("Откройте фильм или сериал и добавьте его в избранное через меню действий. Канал обновится при возвращении.")
                        Button("Открыть медиатеку", action: onChoose)
                    } else {
                        Text("В выбранном источнике нет доступных видео. Выберите другой источник в настройках канала.")
                    }
                }
                .mobileDarkPageBackground()
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Закрыть") { dismiss() }
                }
            }
        }
    }
}
