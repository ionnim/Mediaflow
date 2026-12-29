import SwiftUI
#if !os(tvOS)
import UniformTypeIdentifiers
#endif

/// A frozen, allowlisted snapshot. Refresh explicitly to include a delivery while this page is open.
struct PerformanceReportView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var reports: [PerformanceReport] = []
    #if os(iOS)
    @State private var delayedRuns: [InterfaceTrace] = []
    #endif
    @State private var attachment: PerformanceAttachment?
    @State private var refresh = 0
    @State private var failed = false
    #if os(tvOS)
    @State private var showsExport = false
    #endif

    private var platform: PerformanceReport.Platform {
        #if os(tvOS)
        .tvOS
        #elseif os(macOS)
        .macOS
        #else
        UIDevice.current.userInterfaceIdiom == .pad ? .iPadOS : .iOS
        #endif
    }

    var body: some View {
        page
            .task(id: refresh) {
                failed = false
                attachment = nil
                let snapshot = await PerformanceHistory.shared.snapshot()
                guard !Task.isCancelled else { return }
                reports = snapshot
                do {
                    #if os(iOS)
                    let history = await InterfaceDiagnostics.shared.journal.snapshot()
                    guard !Task.isCancelled else { return }
                    delayedRuns = history.filter { $0.lastDelay?.last?.elapsedMS != nil }
                    var export = PerformanceExport(reports: snapshot, platform: platform)
                    export.interfaceHistory = history
                    #else
                    let export = PerformanceExport(reports: snapshot, platform: platform)
                    #endif
                    let result = try await Self.prepare(export)
                    guard !Task.isCancelled else { return }
                    attachment = result
                } catch { failed = true }
            }
    }

    @concurrent
    private static func prepare(_ export: PerformanceExport) async throws -> PerformanceAttachment {
        try PerformanceAttachment(export)
    }

    @ViewBuilder
    private var page: some View {
        #if os(tvOS)
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 22) {
                Text("settings.performance.title").font(.title.bold())
                Text("settings.performance.tv").foregroundStyle(.secondary)
                HStack(spacing: 16) {
                    LogActionButton(titleKey: "settings.log.export", systemImage: "qrcode", isEnabled: attachment != nil) {
                        showsExport = true
                    }
                    LogActionButton(titleKey: "common.refresh", systemImage: "arrow.clockwise", isEnabled: true) {
                        refresh += 1
                    }
                }
                if failed { Text("settings.performance.error") }
                if reports.isEmpty { Text("settings.performance.empty").foregroundStyle(.secondary) }
                ForEach(reports.indices, id: \.self) { i in
                    row(reports[i]).padding().focusable()
                }
            }
            .frame(maxWidth: 1400, alignment: .leading)
            .padding(.vertical, 64)
        }
        .background { Color.black.ignoresSafeArea() }
        .onExitCommand { dismiss() }
        .menuPresentation(isPresented: $showsExport, panel: .plain) {
            if let attachment {
                LogExportPanel(lines: [], performance: attachment) { showsExport = false }
            }
        }
        #else
        ThemeNavigationStack {
            #if os(iOS)
            MobileSettingsForm(title: "settings.performance.title") { sections }
                .toolbar { closeButton }
            #else
            Form { sections }
                .formStyle(.grouped)
                .navigationTitle("settings.performance.title")
                .toolbar { closeButton }
            #endif
        }
        #endif
    }

    #if !os(tvOS)
    private var closeButton: some ToolbarContent {
        ToolbarItem(placement: .confirmationAction) {
            Button("common.done") { dismiss() }.foregroundStyle(.primary)
        }
    }

    @ViewBuilder
    private var sections: some View {
        Section {
            if let attachment {
                ShareLink(item: attachment, preview: SharePreview(PerformanceExport.filename)) {
                    Label("settings.performance.share", systemImage: "square.and.arrow.up")
                }
                Button("settings.performance.copy", systemImage: "doc.on.doc") {
                    let text = String(decoding: attachment.data, as: UTF8.self)
                    #if os(iOS)
                    UIPasteboard.general.string = text
                    #else
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(text, forType: .string)
                    #endif
                }
            } else if failed {
                Text("settings.performance.error")
            } else {
                ProgressView()
            }
            Button("common.refresh", systemImage: "arrow.clockwise") { refresh += 1 }
        } footer: {
            Text("settings.performance.hint")
        }
        #if os(iOS)
        if !delayedRuns.isEmpty {
            Section {
                ForEach(delayedRuns.indices, id: \.self) { i in
                    if let event = delayedRuns[i].lastDelay?.last, let ms = event.elapsedMS {
                        VStack(alignment: .leading, spacing: 5) {
                            LabeledContent {
                                Text(Measurement(value: Double(ms), unit: UnitDuration.milliseconds),
                                     format: .measurement(width: .abbreviated, usage: .asProvided))
                            } label: {
                                Text(event.time.formatted(date: .abbreviated, time: .standard))
                            }
                            if event.action == .mainLoopBusy {
                                Text("settings.performance.interface.pending")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            } header: {
                Text("settings.performance.interface")
            } footer: {
                Text("settings.performance.interface.hint")
            }
        }
        #endif
        Section("MetricKit") {
            if !reports.contains(where: { $0.kind != .interval }) {
                Text("settings.performance.noReports").foregroundStyle(.secondary)
            }
            ForEach(reports.indices, id: \.self) { i in
                if reports[i].kind != .interval { row(reports[i]) }
            }
        }
        Section("settings.performance.intervals") {
            if !reports.contains(where: { $0.kind == .interval }) {
                Text("settings.performance.empty").foregroundStyle(.secondary)
            }
            ForEach(reports.indices, id: \.self) { i in
                if reports[i].kind == .interval { row(reports[i]) }
            }
        }
    }
    #endif

    private func row(_ report: PerformanceReport) -> some View {
        let context = report.context
        let date = report.start.formatted(date: .abbreviated, time: .standard)
        let end = report.end.formatted(date: .abbreviated, time: .standard)
        let title = report.operation?.rawValue ?? report.kind.rawValue
        let status = report.outcome.map { " · " + $0.rawValue } ?? ""
        return VStack(alignment: .leading, spacing: 5) {
            Text(verbatim: title + status).font(.headline)
            Text(verbatim: report.kind == .interval ? date : "\(date) – \(end)")
            Text(verbatim: "\(report.source.rawValue) · \(context.version ?? "?") (\(context.build ?? "?")) · \(platform.rawValue) \(context.osVersion ?? "?")")
                .foregroundStyle(.secondary)
            if context.multipleVersions == true { Text("settings.performance.multiple").foregroundStyle(.secondary) }
            if !report.values.isEmpty {
                Text(verbatim: report.values.prefix(8).map(summary).joined(separator: " · "))
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
        }
        .font(.subheadline)
        .frame(maxWidth: .infinity, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func summary(_ value: PerformanceReport.Value) -> String {
        let name = [value.operation?.rawValue, value.phase?.rawValue, value.field.rawValue]
            .compactMap { $0 }.joined(separator: " ")
        if let number = value.value {
            return "\(name) \(number.formatted(.number.precision(.fractionLength(0...2)))) \(value.unit.rawValue)"
        }
        return "\(name) × \(value.buckets?.reduce(0) { $0 + $1.count } ?? 0)"
    }
}

#if !os(tvOS)
// Transfer data directly to the system. There is no temporary export file to retain or clean up.
extension PerformanceAttachment: Transferable {
    nonisolated static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(exportedContentType: .json) { $0.data }
            .suggestedFileName(PerformanceExport.filename)
    }
}
#endif
