import SwiftUI

struct PersonalChannelWeekEditor: View {
    let week: LibraryChannelWeek
    let onDay: (LibraryChannelWeek.Day) -> Void
    let onCopy: (LibraryChannelWeek.Day, LibraryChannelWeek.Day) -> Void
    let onContinue: () -> Void
    @State private var showsCopy = false

    var body: some View {
        List {
            Section {
                ForEach(LibraryChannelWeek.Day.allCases) { day in
                    Button {
                        onDay(day)
                    } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(day.title).font(.headline)
                                let slots = week.slots(on: day)
                                Text(slots.isEmpty ? "Автоматический эфир" : slots.map(\.timeRange).joined(separator: " · "))
                                    .font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Image(systemName: "chevron.forward").foregroundStyle(.secondary)
                        }
                    }
                    .accessibilityIdentifier("personalChannels.day.\(day.id)")
                }
            } footer: {
                Text("Свободное время заполняется из подборки. Передачи могут закончиться чуть позже границ слота.")
            }
        }
        .mobileDarkPageBackground()
        .safeAreaInset(edge: .bottom) {
            HStack(spacing: 24) {
                #if os(tvOS)
                copyButton
                #endif
                PersonalChannelContinueButton(action: onContinue)
                    .disabled(week.slots.isEmpty)
                    .accessibilityIdentifier("personalChannels.week.next")
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 10)
            .background(.regularMaterial)
            .focusSectionCompat()
        }
        .navigationTitle("Расписание на неделю")
        #if !os(tvOS)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                copyButton
            }
        }
        #endif
        .menuPresentation(isPresented: $showsCopy, panel: .plain) {
            PersonalChannelCopyDay(week: week, onCopy: onCopy)
        }
    }

    private var copyButton: some View {
        Button("Скопировать день", systemImage: "document.on.document") { showsCopy = true }
            .disabled(week.slots.isEmpty)
            .accessibilityIdentifier("personalChannels.week.copy")
    }
}

private struct PersonalChannelCopyDay: View {
    typealias Day = LibraryChannelWeek.Day

    let week: LibraryChannelWeek
    let onCopy: (Day, Day) -> Void

    @State private var source: Day
    @State private var destination: Day
    @Environment(\.dismiss) private var dismiss

    init(week: LibraryChannelWeek, onCopy: @escaping (Day, Day) -> Void) {
        self.week = week
        self.onCopy = onCopy
        let first = Day.allCases.first { !week.slots(on: $0).isEmpty } ?? .monday
        _source = State(initialValue: first)
        _destination = State(initialValue: Self.nextDestination(for: first, in: week))
    }

    var body: some View {
        let replacing = !week.slots(on: destination).isEmpty
        NavigationStack {
            List {
                Section {
                    Picker("Копировать из", selection: $source) {
                        ForEach(Day.allCases.filter { !week.slots(on: $0).isEmpty }) { day in
                            Text(day.title).tag(day)
                        }
                    }
                    .accessibilityIdentifier("personalChannels.copy.source")
                    Picker("Вставить в", selection: $destination) {
                        ForEach(Day.allCases.filter { $0 != source }) { day in
                            Text(day.title).tag(day)
                        }
                    }
                    .accessibilityIdentifier("personalChannels.copy.destination")
                } footer: {
                    if replacing { Text("Слоты выбранного дня будут заменены копией.") }
                }
                Section {
                    Button(replacing ? "Заменить слоты" : "Скопировать") {
                        onCopy(source, destination)
                        dismiss()
                    }
                    .accessibilityIdentifier("personalChannels.copy.confirm")
                }
            }
            .mobileDarkPageBackground()
            .navigationTitle("Скопировать день")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Отмена") { dismiss() } }
            }
            .onChange(of: source) { _, day in
                if destination == day { destination = Self.nextDestination(for: day, in: week) }
            }
        }
    }

    private static func nextDestination(for source: Day, in week: LibraryChannelWeek) -> Day {
        let following = Day.allCases.filter { $0 != source }.sorted {
            ($0.rawValue - source.rawValue + 7) % 7 < ($1.rawValue - source.rawValue + 7) % 7
        }
        return following.first { week.slots(on: $0).isEmpty } ?? following[0]
    }
}

struct PersonalChannelDayEditor: View {
    let day: LibraryChannelWeek.Day
    let slots: [LibraryChannelWeek.Slot]
    let titleNames: [String: String]
    let onEdit: (LibraryChannelWeek.Slot) -> Void
    let onRemove: (UUID) -> Void

    var body: some View {
        List {
            Section {
                ForEach(slots) { slot in
                    Button {
                        onEdit(slot)
                    } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(slot.timeRange).font(.headline.monospacedDigit())
                            Text(slot.titleIDs.compactMap { titleNames[$0] }.joined(separator: " · "))
                                .font(.subheadline).foregroundStyle(.secondary).lineLimit(2)
                        }
                    }
                    .contextMenu { Button("Удалить слот", role: .destructive) { onRemove(slot.id) } }
                    .accessibilityIdentifier("personalChannels.slot.\(slot.id.uuidString)")
                }
                if let newSlot {
                    Button { onEdit(newSlot) } label: { Label("Добавить слот", systemImage: "plus.circle") }
                        .accessibilityIdentifier("personalChannels.slot.add")
                }
            }
        }
        .mobileDarkPageBackground()
        .navigationTitle(day.title)
    }

    private var newSlot: LibraryChannelWeek.Slot? {
        if slots.isEmpty { return .init(day: day, start: 7 * 60, end: 9 * 60) }
        if let end = slots.last?.end, end < 1440 { return .init(day: day, start: end, end: min(end + 120, 1440)) }
        var start = 0
        for slot in slots {
            if slot.start > start { return .init(day: day, start: start, end: min(start + 120, slot.start)) }
            start = slot.end
        }
        return nil
    }
}

struct PersonalChannelSlotEditor: View {
    let week: LibraryChannelWeek
    let titles: [JellyfinItem]
    let onSave: (LibraryChannelWeek.Slot) -> Void
    @State var slot: LibraryChannelWeek.Slot

    var body: some View {
        List {
            Section("Время") {
                timePicker("Начало", selection: $slot.start, values: Array(stride(from: 0, to: 1440, by: 30)))
                timePicker("Конец", selection: $slot.end, values: Array(stride(from: 30, through: 1440, by: 30)))
                if !slot.titleIDs.isEmpty && !week.accepts(slot) {
                    Text("Проверьте время начала, конца и соседние слоты.").foregroundStyle(.secondary)
                }
            }
            Section("Что показать") {
                ForEach(titles) { title in
                    Button {
                        if slot.titleIDs.contains(title.id) { slot.titleIDs.removeAll { $0 == title.id } }
                        else { slot.titleIDs.append(title.id) }
                    } label: {
                        HStack {
                            Text(title.name)
                            Spacer()
                            if slot.titleIDs.contains(title.id) {
                                Image(systemName: "checkmark").foregroundStyle(.primary)
                            }
                        }
                    }
                    .accessibilityAddTraits(slot.titleIDs.contains(title.id) ? .isSelected : [])
                    .accessibilityIdentifier("personalChannels.slot.title.\(title.id)")
                }
            }
        }
        .mobileDarkPageBackground()
        .safeAreaInset(edge: .bottom) {
            Button { onSave(slot) } label: { Text("Сохранить слот").foregroundOnAccent() }
                .buttonStyle(.borderedProminent)
                .disabled(!week.accepts(slot))
                .accessibilityIdentifier("personalChannels.slot.save")
                .frame(maxWidth: .infinity)
                .padding(.vertical, 10)
                .background(.regularMaterial)
                .focusSectionCompat()
        }
        .navigationTitle("Слот эфира")
    }

    private func timePicker(_ title: String, selection: Binding<Int>, values: [Int]) -> some View {
        Picker(title, selection: selection) {
            ForEach(values, id: \.self) { minute in
                Text(LibraryChannelWeek.Slot.time(minute)).tag(minute)
            }
        }
        #if !os(tvOS)
        .pickerStyle(.menu)
        #endif
    }
}
