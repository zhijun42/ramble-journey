import ActivityKit
import AppIntents
import SwiftUI
import WidgetKit

@main
struct RambleActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: RecordingActivity.self) { context in
            VStack(spacing: 10) {
                HStack(spacing: 12) {
                    status(context).font(.subheadline.weight(.semibold))
                    Spacer(minLength: 0)
                    if !context.isStale {
                        elapsed(context).font(.title3.weight(.semibold))
                    }
                }
                controls(context)
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 12)
            .activityBackgroundTint(RecordingAppearance.panel)
            .activitySystemActionForegroundColor(.white)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    status(context)
                        .font(.subheadline.weight(.semibold))
                }
                DynamicIslandExpandedRegion(.trailing) {
                    if !context.isStale {
                        elapsed(context).font(.subheadline.weight(.semibold))
                    }
                }
                DynamicIslandExpandedRegion(.bottom) {
                    controls(context)
                        .padding(.horizontal, 4)
                        .padding(.top, 6)
                }
            } compactLeading: {
                if context.isStale {
                    Image(systemName: "clock.badge.exclamationmark")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white.opacity(0.75))
                        .accessibilityLabel("录音状态待更新")
                } else if context.state.isPaused {
                    Image(systemName: "pause.fill")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(RecordingAppearance.amber)
                        .accessibilityLabel("录音已暂停")
                } else {
                    LevelBars(levels: context.state.levels, barWidth: 2, spacing: 2)
                        .frame(width: 34, height: 15)
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel("录音中")
                }
            } compactTrailing: {
                if context.isStale {
                    Text("待更新")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.white.opacity(0.75))
                } else if context.state.isPaused {
                    Text("已暂停")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(RecordingAppearance.amber)
                } else {
                    elapsed(context)
                        .font(.system(size: 13, weight: .semibold, design: .monospaced))
                        .frame(width: 46)
                }
            } minimal: {
                if context.isStale {
                    Image(systemName: "clock.badge.exclamationmark")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white.opacity(0.75))
                        .accessibilityLabel("录音状态待更新")
                } else {
                    Image(systemName: context.state.isPaused ? "pause.fill" : "waveform")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(context.state.isPaused ? RecordingAppearance.amber : RecordingAppearance.mint)
                        .accessibilityLabel(context.state.isPaused ? "录音已暂停" : "录音中")
                }
            }
            .keylineTint(RecordingAppearance.mint.opacity(0.6))
        }
    }

    @ViewBuilder
    private func status(_ context: ActivityViewContext<RecordingActivity>) -> some View {
        if context.isStale {
            Label("录音状态待更新", systemImage: "clock.badge.exclamationmark")
                .foregroundStyle(.white.opacity(0.75))
        } else {
            RecordingStatusLabel(isPaused: context.state.isPaused)
        }
    }

    private func elapsed(_ context: ActivityViewContext<RecordingActivity>) -> some View {
        let text: Text
        if let clock = context.state.clock {
            if clock.isPaused {
                text = Text(durationLabel(clock.elapsed))
            } else {
                text = Text(clock.sampledAt.addingTimeInterval(-clock.elapsed), style: .timer)
            }
        } else {
            text = Text(context.attributes.startedAt, style: .timer)
        }
        return text
            .monospacedDigit()
            .foregroundStyle(context.state.isPaused ? RecordingAppearance.amber : .white)
            .lineLimit(1)
            .minimumScaleFactor(0.72)
            .multilineTextAlignment(.trailing)
    }

    private func controls(_ context: ActivityViewContext<RecordingActivity>) -> some View {
        HStack(spacing: 8) {
            if context.isStale {
                Spacer(minLength: 0)
            } else {
                LevelBars(levels: context.state.levels)
                    .frame(height: 33)
                    .padding(.horizontal, 5)
            }
            if let id = context.attributes.recordingID {
                Button(intent: SetRecordingPausedIntent(recordingID: id, paused: !context.state.isPaused)) {
                    controlLabel(context.state.isPaused ? "继续" : "暂停",
                                 symbol: context.state.isPaused ? "play.fill" : "pause.fill",
                                 color: RecordingAppearance.mint)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(context.state.isPaused ? "继续录音" : "暂停录音")
                Button(intent: StopRecordingIntent(recordingID: id)) {
                    controlLabel("完成", symbol: "stop.fill", color: RecordingAppearance.amber)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("结束并保存录音")
            }
        }
    }

    private func controlLabel(_ title: LocalizedStringKey, symbol: String, color: Color) -> some View {
        Label(title, systemImage: symbol)
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(RecordingAppearance.panel)
            .padding(.horizontal, 11)
            .frame(minHeight: 44)
            .background(color, in: .capsule)
    }
}
