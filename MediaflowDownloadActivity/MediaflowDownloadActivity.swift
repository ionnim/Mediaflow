import ActivityKit
import AppIntents
import SwiftUI
import WidgetKit

@main
struct MediaflowDownloadActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: DownloadActivityAttributes.self) { context in
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Label(context.attributes.title, systemImage: context.state.symbol)
                        .font(.headline)
                    Spacer()
                    pauseButton(context)
                }
                progress(context.state)
            }
            .padding(16)
            .widgetURL(DownloadActivityAttributes.downloadsURL)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    Label(context.attributes.title, systemImage: context.state.symbol).font(.headline)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    pauseButton(context)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    progress(context.state).padding(.top, 6)
                }
            } compactLeading: {
                Image(systemName: context.state.symbol)
            } compactTrailing: {
                if context.state.status == .downloading {
                    Text(context.state.progress, format: .percent.precision(.fractionLength(0)))
                        .monospacedDigit()
                }
            } minimal: {
                Image(systemName: context.state.symbol)
            }
            .widgetURL(DownloadActivityAttributes.downloadsURL)
        }
    }

    private func progress(_ state: DownloadActivityAttributes.ContentState) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(state.subtitle).font(.footnote).foregroundStyle(.secondary)
            ProgressView(value: state.progress).tint(.primary)
        }
    }

    @ViewBuilder
    private func pauseButton(_ context: ActivityViewContext<DownloadActivityAttributes>) -> some View {
        if context.state.status == .downloading {
            Button(intent: PauseDownloadActivityIntent(batchID: context.attributes.batchID)) {
                Label(context.attributes.pauseTitle, systemImage: "pause.fill").labelStyle(.iconOnly)
            }
            .tint(.primary)
        }
    }
}
