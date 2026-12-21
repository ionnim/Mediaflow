import SwiftUI

struct AdminTasksView: View {
    let service: JellyfinAdministration

    var body: some View {
        AdminPage(service, .tasks, .tasks, polling: true) { model in
            let groups = Dictionary(grouping: model.original.rows) { $0["Category"].string }
            if groups.isEmpty { Text(adminText("No scheduled tasks")) }
            ForEach(groups.keys.sorted(), id: \.self) { category in
                Section(category) {
                    ForEach(groups[category] ?? [], id: \.id) { task in
                        NavigationLink {
                            AdminTaskView(service: service, id: task.id, title: task.name)
                        } label: {
                            AdminTaskStatus(task: task)
                        }
                        .accessibilityIdentifier("admin.task." + task["Key"].string)
                    }
                }
            }
        }
    }
}

private struct AdminTaskStatus: View {
    let task: AdminJSON

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(task.name).font(.headline)
            Text(adminText(task["State"].string)).foregroundStyle(.secondary)
            if task["State"].string != "Idle", let percent = Double(task["CurrentProgressPercentage"].string) {
                ProgressView(value: min(max(0, percent), 100), total: 100) {
                    Text(percent / 100, format: .percent.precision(.fractionLength(1)))
                }
            }
            let last = task["LastExecutionResult"]
            if last != .null {
                Text(adminText(last["Status"].string) + " · " + adminDate(last["EndTimeUtc"]))
                    .foregroundStyle(last["Status"].string == "Failed" ? Color.orange : .secondary)
                    .font(.footnote)
            } else {
                Text(adminText("No previous result")).font(.footnote).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 4)
    }
}

private struct AdminTaskView: View {
    let service: JellyfinAdministration
    let id: String
    let title: String

    var body: some View {
        AdminPage(service, .tasks, .tasks, title: title, route: "tasks/" + id, polling: true) { model in
            if let task = model.original.rows.first(where: { $0.id == id }) {
                Section {
                    AdminTaskStatus(task: task)
                    Text(task["Description"].string).foregroundStyle(.secondary)
                    let start = task["State"].string == "Idle"
                    let label = start ? adminText("Run now") : adminText("Stop task")
                    Button(label) {
                        model.confirm(label, object: task.name, effect: start
                            ? task["Description"].string : adminText("Jellyfin will request cancellation of the current run.")) {
                            model.perform(.task(task, start: start), message: adminText("Task status updated."))
                        }
                    }
                    .accessibilityIdentifier("admin.task.run")
                    .disabled(model.blocked || (!start && task["State"].string != "Running"))
                }
                Section(adminText("Schedule")) {
                    Text(adminText("Times use the server’s local clock, including daylight saving changes."))
                        .font(.footnote).foregroundStyle(.secondary)
                    let triggers = task["Triggers"].rows
                    if triggers.isEmpty { Text(adminText("No triggers")) }
                    ForEach(Array(triggers.enumerated()), id: \.offset) { index, trigger in
                        if AdminTriggerEditor.types.contains(trigger["Type"].string) {
                            NavigationLink {
                                AdminTriggerEditor(service: service, task: task, index: index)
                            } label: { Text(AdminTriggerEditor.summary(trigger)) }
                        } else {
                            Text(trigger["Type"].string + " · " + adminText("Read only"))
                        }
                    }
                    NavigationLink(adminText("Add trigger")) {
                        AdminTriggerEditor(service: service, task: task, index: nil)
                    }
                }
            } else {
                Text(AdminFailure.unavailable.message)
            }
        }
    }
}

private struct AdminTriggerEditor: View {
    static let types = ["DailyTrigger", "WeeklyTrigger", "IntervalTrigger", "StartupTrigger"]
    static let days = ["Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday"]
    static let minute = 600_000_000
    let task: AdminJSON
    let index: Int?
    @State private var draft: AdminJSON
    @State private var model: AdminPageModel
    @Environment(\.dismiss) private var dismiss

    init(service: JellyfinAdministration, task: AdminJSON, index: Int?) {
        self.task = task
        self.index = index
        _model = State(initialValue: AdminPageModel(service, .tasks))
        let trigger = index.map { task["Triggers"].rows[$0] } ?? Self.trigger("DailyTrigger")
        _draft = State(initialValue: trigger)
    }

    private static func trigger(_ type: String) -> AdminJSON {
        var row = AdminJSON.object(["Type": .text(type)])
        if type == "WeeklyTrigger" { row["DayOfWeek"] = .text("Monday") }
        if type == "IntervalTrigger" { row["IntervalTicks"] = .number(36_000_000_000) }
        if type == "DailyTrigger" || type == "WeeklyTrigger" { row["TimeOfDayTicks"] = .number(0) }
        return row
    }

    static func summary(_ row: AdminJSON) -> String {
        var parts = [adminText(row["Type"].string)]
        if row["DayOfWeek"] != .null { parts.append(adminText(row["DayOfWeek"].string)) }
        if row["TimeOfDayTicks"] != .null { parts.append(clock(row["TimeOfDayTicks"].int)) }
        for key in ["IntervalTicks", "MaxRuntimeTicks"] where row[key] != .null {
            let duration = Duration.seconds(Double(row[key].int) / 10_000_000)
            parts.append((key == "MaxRuntimeTicks" ? adminText("Time limit") + " " : "") +
                         duration.formatted(.units(allowed: [.hours, .minutes, .seconds], width: .abbreviated)))
        }
        return parts.joined(separator: " · ")
    }

    static func clock(_ ticks: Int) -> String {
        let minutes = ticks / minute
        return String(format: "%02d:%02d", minutes / 60, minutes % 60)
    }

    var body: some View {
        AdminForm(service: model.service, title: adminText("Schedule")) {
            Section(task.name) {
                if index == nil {
                    Picker(adminText("Trigger"), selection: Binding(get: { draft["Type"].string },
                        set: { draft = Self.trigger($0) })) {
                        ForEach(Self.types, id: \.self) { Text(adminText($0)).tag($0) }
                    }
                } else { Text(adminText(draft["Type"].string)) }
                if draft["Type"].string == "WeeklyTrigger" {
                    Picker(adminText("Day"), selection: Binding(get: { draft["DayOfWeek"].string },
                        set: { draft["DayOfWeek"] = .text($0) })) {
                        ForEach(Self.days, id: \.self) { Text(adminText($0)).tag($0) }
                    }
                }
                if ["DailyTrigger", "WeeklyTrigger"].contains(draft["Type"].string) {
                    tickPicker("TimeOfDayTicks", adminText("Server time"), Array(stride(from: 0, to: 1440, by: 15)))
                }
                if draft["Type"].string == "IntervalTrigger" {
                    tickPicker("IntervalTicks", adminText("Interval"), [15, 30, 45, 60, 120, 180, 240, 360, 480, 720, 1440])
                }
                tickPicker("MaxRuntimeTicks", adminText("Time limit"), [0, 15, 30, 60, 120, 180, 240, 360, 480, 720, 1440])
            }
            Section {
                AdminStatus(model: model)
                Button(adminText("Save")) { save(remove: false) }.disabled(model.blocked)
                if let index {
                    Button(adminText("Delete trigger"), role: .destructive) {
                        model.confirm(adminText("Delete trigger"), object: task.name,
                                      effect: Self.summary(task["Triggers"].rows[index])) { save(remove: true) }
                    }.disabled(model.blocked)
                }
            }
        }
        .adminConfirmation(model)
    }

    private func tickPicker(_ key: String, _ title: String, _ minutes: [Int]) -> some View {
        let options = Set(minutes.map { $0 * Self.minute } + [draft[key].int]).sorted()
        return Picker(title, selection: Binding(get: { draft[key].int }, set: { value in
            if value == 0 && key == "MaxRuntimeTicks" {
                var fields = draft.fields
                fields.removeValue(forKey: key)
                draft = .object(fields)
            } else { draft[key] = .number(Decimal(value)) }
        })) {
            ForEach(options, id: \.self) { ticks in
                if key == "TimeOfDayTicks" { Text(Self.clock(ticks)).tag(ticks) }
                else if ticks == 0 { Text(adminText("Unlimited")).tag(ticks) }
                else { Text(Duration.seconds(Double(ticks) / 10_000_000).formatted(.units(width: .abbreviated))).tag(ticks) }
            }
        }
    }

    private func save(remove: Bool) {
        var triggers = task["Triggers"].rows
        if let index {
            if remove { triggers.remove(at: index) }
            else { triggers[index] = draft }
        } else { triggers.append(draft) }
        model.perform(.schedule(task, triggers: triggers)) { dismiss() }
    }
}
