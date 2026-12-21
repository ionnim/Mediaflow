import SwiftUI
import UniformTypeIdentifiers

struct PersonalChannelContinueButton: View {
    let action: () -> Void

    @Environment(\.appearanceTheme) private var appearanceTheme
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        let palette = appearanceTheme.palette
        Button(action: action) {
            Text("Далее")
                .font(.body.weight(.semibold))
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .frame(minHeight: 44)
                .contentShape(Capsule())
        }
        .buttonStyle(GlassButtonStyle(isProminent: true,
                                      contentColor: isEnabled ? palette.foreground.color : .primary,
                                      fillColor: isEnabled ? palette.control.color : .primary.opacity(0.32)))
    }
}

/// The navigation stack owns one unsaved draft. Back and Cancel leave the profile's channel untouched.
struct PersonalChannelSettingsView: View {
    let store: LibraryChannelStore

    @Environment(\.dismiss) private var dismiss
    @State private var path: [Step] = []
    @State private var editor = Draft()
    @State private var importing = false
    @State private var logoError: String?

    @Observable fileprivate final class Draft {
        var channel = LibraryChannel(name: "")
        var ideas: Set<PersonalChannelIdea> = []
        var refinements = PersonalChannelRefinements()
        var matchingIDs: Set<String>?
        var selectedTitles: Set<String> = []
    }

    private var draft: LibraryChannel {
        get { editor.channel }
        nonmutating set { editor.channel = newValue }
    }

    private enum Step: Hashable {
        case ideas, refinements, titles, schedule, week, programming, sourcePicker, videos, identity
        case day(LibraryChannelWeek.Day), slot(LibraryChannelWeek.Slot)
    }

    var body: some View {
        @Bindable var editor = editor
        NavigationStack(path: $path) {
            List {
                Button {
                    draft = LibraryChannel(name: "")
                    editor.ideas.removeAll()
                    editor.refinements = PersonalChannelRefinements()
                    editor.matchingIDs = nil
                    editor.selectedTitles.removeAll()
                    path.append(.ideas)
                } label: {
                    Label("Создать канал", systemImage: "plus.circle.fill")
                        .font(.headline)
                }
                .accessibilityIdentifier("personalChannels.create")

                Section {
                    ForEach(Array(store.channels.enumerated()), id: \.element.id) { index, channel in
                        channelRow(channel, index: index)
                    }
                } header: {
                    Text("Порядок каналов")
                } footer: {
                    Text("Каналы сохраняются для этого профиля и сервера на устройстве.")
                }
            }
            .mobileDarkPageBackground()
            .navigationTitle("Настроить каналы")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Готово") { dismiss() }
                        .accessibilityIdentifier("personalChannels.done")
                }
            }
            .navigationDestination(for: Step.self) { step in
                switch step {
                case .ideas:
                    PersonalChannelIdeasView(selected: $editor.ideas) { path.append(.refinements) }
                        .mobileDarkPageBackground()
                case .refinements:
                    PersonalChannelRefinementsView(store: store, ideas: editor.ideas,
                                                   refinements: $editor.refinements, onContinue: showMatchingTitles)
                        .mobileDarkPageBackground()
                case .titles:
                    PersonalChannelTitlePicker(store: store, matchingIDs: editor.matchingIDs, selected: $editor.selectedTitles,
                                               onContinue: chooseTitles)
                        .mobileDarkPageBackground()
                case .schedule: scheduleMethod
                case .week:
                    if let week = draft.week {
                        PersonalChannelWeekEditor(week: week, onDay: { path.append(.day($0)) },
                                                 onCopy: copySchedule, onContinue: openIdentity)
                    }
                case .day(let day):
                    if let week = draft.week {
                        PersonalChannelDayEditor(day: day, slots: week.slots(on: day), titleNames: titleNames,
                            onEdit: { path.append(.slot($0)) }, onRemove: { id in
                                draft.week?.slots.removeAll { $0.id == id }
                            })
                    }
                case .slot(let slot):
                    if let week = draft.week {
                        PersonalChannelSlotEditor(week: week, titles: draftTitles, onSave: saveSlot, slot: slot)
                    }
                case .programming: programming
                case .sourcePicker:
                    PersonalChannelSourcePicker(store: store, selection: draft.source, select: selectSource)
                case .videos:
                    PersonalChannelVideoPicker(store: store, initial: pickedIDs,
                                               suggestions: draft.suggestedItemIDs ?? []) { ids in
                        if !hasLineup { draft.order = .guideOrder }
                        if draft.source != .lineup(ids) { draft.isExample = false }
                        draft.source = .lineup(ids)
                        path.removeLast()
                    }
                case .identity: identity
                }
            }
        }
        .tint(.primary)
        #if os(iOS)
        .interactiveDismissDisabled()
        #elseif os(tvOS)
        .onExitCommand {
            if path.isEmpty {
                dismiss()
            } else {
                path.removeLast()
            }
        }
        #endif
        #if !os(tvOS)
        // The owner must outlive the presenting List cell while Files hands the URL back.
        .fileImporter(isPresented: $importing, allowedContentTypes: [.image]) { result in
            switch result {
            case .success(let url):
                do {
                    draft.logoData = try PersonalChannelLogo.importImage(at: url)
                    draft.logoColor = nil
                    draft.hasCustomLogo = true
                    draft.sourceImageTag = nil
                } catch {
                    logoError = "Выберите другое изображение в формате PNG, JPEG или HEIC."
                }
            case .failure(let error):
                if (error as NSError).code != NSUserCancelledError {
                    logoError = "Не удалось открыть выбранный файл."
                }
            }
        }
        #endif
        #if os(macOS)
        .frame(minWidth: 480, idealWidth: 580, minHeight: 470, idealHeight: 650)
        #endif
    }

    private func channelRow(_ channel: LibraryChannel, index: Int) -> some View {
        HStack(spacing: 12) {
            Button {
                draft = channel
                editor.ideas.removeAll()
                editor.matchingIDs = nil
                if case .titles(let ids) = channel.source {
                    editor.selectedTitles = Set(ids)
                    path.append(.titles)
                } else {
                    path.append(.programming)
                }
            } label: {
                HStack(spacing: 12) {
                    PersonalChannelLogo(channel: channel, size: 40)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(channel.name)
                            .font(.headline)
                        Text(channel.isHidden ? "Скрыт" : "Канал \(index + 1)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                }
                .contentShape(Rectangle())
            }
            .accessibilityIdentifier("personalChannels.edit.\(channel.id)")
            Menu {
                Button {
                    store.setHidden(!channel.isHidden, id: channel.id)
                } label: {
                    Label(channel.isHidden ? "Показать" : "Скрыть",
                          systemImage: channel.isHidden ? "eye" : "eye.slash")
                }
                Button {
                    store.move(id: channel.id, by: -1)
                } label: {
                    Label("Переместить выше", systemImage: "arrow.up")
                }
                .disabled(index == 0)
                Button {
                    store.move(id: channel.id, by: 1)
                } label: {
                    Label("Переместить ниже", systemImage: "arrow.down")
                }
                .disabled(index + 1 == store.channels.count)
            } label: {
                Image(systemName: "ellipsis.circle")
                    .font(.title3)
                    #if os(tvOS)
                    .tvIconButtonFace(diameter: 58)
                    #else
                    .frame(minWidth: 44, minHeight: 44)
                    #endif
            }
            #if os(tvOS)
            .menuStyle(.button)
            .tvIconButtonStyle()
            #endif
            .accessibilityLabel("Действия с каналом «\(channel.name)»")
            .accessibilityIdentifier("personalChannels.actions.\(channel.id)")
        }
        #if os(iOS) || os(macOS)
        .buttonStyle(.borderless)
        #endif
    }

    private var scheduleMethod: some View {
        List {
            Button {
                draft.week = nil
                openIdentity()
            } label: {
                scheduleOption("Автоматическое", symbol: "sparkles", detail: "Приложение само расставит фильмы и серии.")
            }
            .accessibilityIdentifier("personalChannels.schedule.automatic")
            Button {
                if draft.week == nil { draft.week = LibraryChannelWeek() }
                path.append(.week)
            } label: {
                scheduleOption("Ручное", symbol: "calendar", detail: "Назначьте фильмы и сериалы на слоты по дням недели.")
            }
            .accessibilityIdentifier("personalChannels.schedule.manual")
        }
        .mobileDarkPageBackground()
        .navigationTitle("Расписание эфира")
    }

    private func scheduleOption(_ label: String, symbol: String, detail: String) -> some View {
        HStack(spacing: 14) {
            Image(systemName: symbol).font(.title2).foregroundStyle(.primary)
            VStack(alignment: .leading, spacing: 4) {
                Text(label).font(.headline)
                Text(detail).font(.subheadline).foregroundStyle(.secondary)
            }
            Spacer()
            Image(systemName: "chevron.forward").foregroundStyle(.secondary)
        }
        .padding(.vertical, 8)
        .contentShape(Rectangle())
    }

    private func showMatchingTitles(_ matches: [JellyfinItem]) {
        let ids = Set(matches.map(\.id))
        if editor.matchingIDs != ids {
            editor.matchingIDs = ids
            editor.selectedTitles = Set(matches.lazy.filter { $0.type == .movie }.map(\.id))
        }
        path.append(.titles)
    }

    private func chooseTitles(_ ids: [String]) {
        draft.source = .titles(ids)
        draft.order = .guideOrder
        draft.anchor = nil
        if var week = draft.week {
            let valid = Set(ids)
            week.slots = week.slots.compactMap { slot in
                var updated = slot
                updated.titleIDs = slot.titleIDs.filter(valid.contains)
                return updated.titleIDs.isEmpty ? nil : updated
            }
            draft.week = week
        }
        path.append(.schedule)
    }

    private var draftTitles: [JellyfinItem] {
        guard case .titles(let ids) = draft.source else { return [] }
        let available = Set(ids)
        return store.pickerTitles.filter { available.contains($0.id) }
    }

    private var titleNames: [String: String] {
        Dictionary(draftTitles.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
    }

    private func saveSlot(_ slot: LibraryChannelWeek.Slot) {
        guard var week = draft.week, week.accepts(slot) else { return }
        week.slots.removeAll { $0.id == slot.id }
        week.slots.append(slot)
        draft.week = week
        path.removeLast()
    }

    private func copySchedule(from source: LibraryChannelWeek.Day, to destination: LibraryChannelWeek.Day) {
        draft.week?.copySchedule(from: source, to: destination)
    }

    private func openIdentity() {
        if draft.name.isEmpty { draft.name = "Мой канал" }
        path.append(.identity)
    }

    private var programming: some View {
        @Bindable var editor = editor
        return List {
            Section("Что попадёт в эфир") {
                if store.isShared(draft) {
                    Label("Общий эфир ETV", systemImage: "tv")
                    Text("Расписание на неделю формирует сервер Jellyfin. Все зрители смотрят одну и ту же передачу.")
                        .foregroundStyle(.secondary)
                } else if draft.id == LibraryChannel.favoritesID {
                    Label(sourceTitle(.favorites), systemImage: "heart.fill")
                } else {
                    Button {
                        path.append(.sourcePicker)
                    } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(sourceTitle(draft.source))
                                    .font(.headline)
                                Text("Выбрать источник")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Image(systemName: "chevron.forward")
                                .foregroundStyle(.secondary)
                        }
                    }
                    .accessibilityIdentifier("personalChannels.chooseSource")

                    Button {
                        path.append(.videos)
                    } label: {
                        Label("Выбрать видео вручную", systemImage: "checklist")
                    }
                    .accessibilityIdentifier("personalChannels.chooseVideos")
                }

                if !store.isShared(draft) {
                    Picker("Порядок", selection: $editor.channel.order) {
                        if hasLineup {
                            Text("По списку").tag(LibraryChannelOrder.guideOrder)
                        }
                        Text("Перемешать").tag(LibraryChannelOrder.shuffled)
                        Text("По порядку серий").tag(LibraryChannelOrder.seriesOrder)
                    }
                }
            }

            preview

            Section {
                Button("Название и логотип", action: openIdentity)
                    .accessibilityIdentifier("personalChannels.next")
            }
        }
        .mobileDarkPageBackground()
        .navigationTitle("Подборка")
    }

    private var identity: some View {
        @Bindable var editor = editor
        return List {
            Section("Название") {
                HStack(spacing: 14) {
                    PersonalChannelLogo(channel: draft, size: 54)
                    TextField("Название канала", text: $editor.channel.name)
                        .accessibilityIdentifier("personalChannels.name")
                }
            }
            Section {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: iconGridSize))], spacing: 12) {
                    ForEach(LibraryChannelLogoColor.allCases, id: \.self) { tint in
                        let selected = isSelectedLogoColor(tint)
                        Button {
                            draft.logoData = nil
                            draft.logoColor = tint
                            draft.hasCustomLogo = true
                            draft.sourceImageTag = nil
                        } label: {
                            Circle().fill(tint.color)
                                .overlay(Circle().strokeBorder(.secondary.opacity(0.45), lineWidth: 1))
                                .overlay {
                                    if selected {
                                        Image(systemName: "checkmark")
                                            .font(.footnote.weight(.bold))
                                            .foregroundStyle(tint == .white || tint == .yellow || tint == .cyan ? .black : .white)
                                    }
                                }
                                .frame(width: iconGridSize * 0.73, height: iconGridSize * 0.73)
                                .frame(width: iconGridSize, height: iconGridSize)
                        }
                        #if os(tvOS)
                        .libraryToolbarButtonStyle(showsFocusOutline: false)
                        #else
                        .buttonStyle(.borderless)
                        #endif
                        .accessibilityLabel(tint.title)
                        .accessibilityAddTraits(selected ? .isSelected : [])
                        .accessibilityIdentifier("personalChannels.logo.color.\(tint.rawValue)")
                    }
                }
                .padding(.vertical, 6)
                .focusSectionCompat()

                #if !os(tvOS)
                Button {
                    importing = true
                } label: {
                    Label("Выбрать свой логотип", systemImage: "photo")
                }
                .accessibilityIdentifier("personalChannels.logo.import")
                #endif
            } header: {
                Text("Логотип")
            } footer: {
                #if !os(tvOS)
                let size = PersonalChannelLogo.thumbnailMaxPixelSize
                Text("Подойдут PNG и JPEG. Рекомендуем квадратный PNG \(size) × \(size) пикселей с прозрачным фоном. Приложение сохраняет копию до \(size) пикселей по длинной стороне.")
                    .accessibilityIdentifier("personalChannels.logo.requirements")
                #endif
            }
            if case .titles = draft.source { preview }
            Section {
                Button("Сохранить канал", action: save)
                    .disabled(trimmedName.isEmpty)
                    .accessibilityIdentifier("personalChannels.save")
            }
        }
        .mobileDarkPageBackground()
        .navigationTitle("Оформление")
        .alert("Не удалось загрузить логотип", isPresented: Binding(
            get: { logoError != nil }, set: { if !$0 { logoError = nil } }
        )) {
            Button("Закрыть") { logoError = nil }
        } message: {
            Text(logoError ?? "")
        }
    }

    private var iconGridSize: CGFloat {
        #if os(tvOS)
        80
        #else
        44
        #endif
    }

    private var preview: some View {
        let schedule = store.schedule(for: draft)
        return Section {
            if schedule.itemCount > 0 {
                TimelineView(ChannelGuideTimeline(schedule: schedule)) { context in
                    VStack(alignment: .leading, spacing: 12) {
                        ForEach(schedule.programs(at: context.date, count: 3), id: \.start) { program in
                            HStack(alignment: .firstTextBaseline, spacing: 12) {
                                Text(program.start, format: .dateTime.hour().minute())
                                    .font(.subheadline.monospacedDigit())
                                    .foregroundStyle(.secondary)
                                Text(program.title)
                                    .font(.subheadline)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                    }
                    .padding(.vertical, 4)
                }
                .accessibilityIdentifier("personalChannels.preview")
            } else if store.isLoading {
                ProgressView("Загрузка медиатеки")
            } else if let error = store.errorMessage {
                Text(error).foregroundStyle(.secondary)
            } else if draft.source == .favorites {
                Text("Откройте карточку фильма или сериала в медиатеке и нажмите сердце. Избранное появится в этом эфире.")
                    .foregroundStyle(.secondary)
            } else {
                Text("В подборке пока нет доступного видео с известной длительностью. Выберите другой источник.")
                    .foregroundStyle(.secondary)
            }
        } header: {
            Text("Ближайшая программа")
        } footer: {
            if schedule.itemCount > 0 && !schedule.isShared {
                Text("Видео в подборке: \(schedule.itemCount)")
            }
        }
    }

    private func sourceTitle(_ source: LibraryChannelSource) -> String {
        if let name = store.sourceName(source) { return name }
        switch source {
        case .all: return "Вся медиатека"
        case .favorites: return "Избранное профиля"
        case .movies: return "Фильмы"
        case .episodes: return "Сериалы"
        case .automatic(let number):
            return OwnerChannelImport.usesEpisodeGuide(for: number) ? "Эпизоды из исходной программы" : "Автоподбор фильмов"
        case .genres(let names):
            let translated = Set(names.compactMap { LibraryChannelCatalog.russianGenreName($0) }).sorted()
            return translated.isEmpty ? "Жанры" : translated.joined(separator: " · ")
        case .lineup, .titles: return "Состав канала"
        case .collection(_, let name, _): return name
        default: return "Источник недоступен"
        }
    }

    private var trimmedName: String {
        draft.name.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func selectSource(_ option: LibraryChannelOption) {
        if draft.source != option.source { draft.isExample = false }
        draft.source = option.source
        if draft.order == .guideOrder {
            draft.order = .seriesOrder
            draft.anchor = nil
        }
        if draft.name.isEmpty { draft.name = option.name }
        if path.last == .sourcePicker { path.removeLast() }
    }

    private var pickedIDs: [String] {
        if case .automatic = draft.source { return store.automaticItemIDs(for: draft) }
        if case .lineup(let ids) = draft.source { return ids }
        if case .collection(_, _, let ids) = draft.source { return ids }
        if case .item(let id) = draft.source { return [id] }
        if draft.isExample, let template = store.themes.first(where: { $0.id == draft.id }),
           case .lineup(let ids) = template.source {
            return ids
        }
        return []
    }

    private var hasLineup: Bool {
        if case .lineup = draft.source { return true }
        return false
    }

    private func isSelectedLogoColor(_ color: LibraryChannelLogoColor) -> Bool {
        draft.mediaflowLogoColor == color && OwnerChannelImport.logoData(for: draft) == nil && draft.sourceImageTag == nil
    }

    private func save() {
        guard !trimmedName.isEmpty else { return }
        draft.name = trimmedName
        store.save(draft)
        path.removeAll()
    }
}
