import ActivityKit
import SwiftUI
import WidgetKit

@main
struct RambleActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: RecordingActivity.self) { context in
            HStack(spacing: 18) {
                Image(systemName: "mic.fill").foregroundStyle(.orange)
                VStack(alignment: .leading, spacing: 4) {
                    Text("录音中").font(.headline)
                    Text(context.attributes.startedAt, style: .timer).monospacedDigit()
                }
                Spacer()
                LevelBars(levels: context.state.levels, spacing: 3)
                    .frame(width: 82, height: 24)
            }
            .padding(18)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    Label("录音中", systemImage: "mic.fill").foregroundStyle(.orange)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    Text(context.attributes.startedAt, style: .timer)
                        .monospacedDigit()
                        .multilineTextAlignment(.trailing)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    LevelBars(levels: context.state.levels).frame(width: 126, height: 23)
                }
            } compactLeading: {
                LevelBars(levels: context.state.levels, spacing: 1.5)
                    .frame(width: 24, height: 14)
                    .accessibilityLabel("录音中")
            } compactTrailing: {
                Text(context.attributes.startedAt, style: .timer)
                    .monospacedDigit()
                    .font(.caption2)
                    .frame(width: 43)
                    .multilineTextAlignment(.trailing)
            } minimal: {
                Image(systemName: "mic.fill")
                    .foregroundStyle(.orange)
                    .accessibilityLabel("录音中")
            }
        }
    }
}
