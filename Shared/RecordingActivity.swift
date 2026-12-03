import ActivityKit
import AppIntents
import SwiftUI

struct RecordingActivity: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        struct Clock: Codable, Hashable {
            let elapsed: TimeInterval
            let sampledAt: Date
            let isPaused: Bool
        }

        var levels: [Double]
        var clock: Clock?

        var isPaused: Bool { clock?.isPaused == true }
    }

    let startedAt: Date
    let recordingID: UUID?
}

struct SetRecordingPausedIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "暂停或继续录音"
    static let supportedModes: IntentModes = [.background, .foreground(.dynamic)]
    static let isDiscoverable = false

    @Parameter(title: "录音标识") var recordingID: String
    @Parameter(title: "暂停") var paused: Bool

    init() {}

    init(recordingID: UUID, paused: Bool) {
        self.recordingID = recordingID.uuidString
        self.paused = paused
    }

    @MainActor
    func perform() async throws -> some IntentResult {
        #if RAMBLE_APP
        if let id = UUID(uuidString: recordingID) {
            let library = RecordingLibrary.shared
            do {
                try await library.setRecordingPaused(paused, id: id)
            } catch {
                guard !paused, systemContext.currentMode == .background,
                      systemContext.currentMode.canContinueInForeground else { throw error }
                try await continueInForeground("打开 Ramble Journey 以继续录音。", alwaysConfirm: false)
                try await library.setRecordingPaused(false, id: id)
            }
        }
        #endif
        return .result()
    }
}

struct StopRecordingIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "结束并保存录音"
    static let supportedModes: IntentModes = .background
    static let isDiscoverable = false

    @Parameter(title: "录音标识") var recordingID: String

    init() {}

    init(recordingID: UUID) {
        self.recordingID = recordingID.uuidString
    }

    @MainActor
    func perform() async throws -> some IntentResult {
        #if RAMBLE_APP
        if let id = UUID(uuidString: recordingID) {
            await RecordingLibrary.shared.stopRecording(id: id)
        }
        #endif
        return .result()
    }
}

enum RecordingAppearance {
    static let accent = Color(red: 0.07, green: 0.46, blue: 0.41)
    static let panel = Color(red: 0.06, green: 0.16, blue: 0.15)
    static let mint = Color(red: 0.50, green: 0.94, blue: 0.81)
    static let amber = Color(red: 1, green: 0.78, blue: 0.54)
}

struct RecordingStatusLabel: View {
    var isPaused = false

    var body: some View {
        Label(isPaused ? "录音已暂停" : "录音中",
              systemImage: isPaused ? "pause.circle.fill" : "record.circle.fill")
            .foregroundStyle(isPaused ? RecordingAppearance.amber : RecordingAppearance.mint)
    }
}

func durationLabel(_ duration: TimeInterval) -> String {
    let total = Int(max(0, duration))
    let minutes = total / 60
    if minutes >= 60 { return String(format: "%d:%02d:%02d", minutes / 60, minutes % 60, total % 60) }
    return String(format: "%02d:%02d", minutes, total % 60)
}

struct LevelBars: View {
    let levels: [Double]
    var barWidth: CGFloat = 3
    var spacing: CGFloat = 3

    var body: some View {
        Canvas { context, size in
            let count = min(levels.count, Int((size.width + spacing) / (barWidth + spacing)))
            guard count > 0, size.height > 0 else { return }
            let step = size.width / CGFloat(count)
            for index in 0..<count {
                let lower = index * levels.count / count
                let upper = (index + 1) * levels.count / count
                let level = levels[lower..<upper].max() ?? 0
                let height = min(size.height, max(barWidth, size.height * level))
                let rect = CGRect(x: (CGFloat(index) + 0.5) * step - barWidth / 2,
                                  y: (size.height - height) / 2, width: barWidth, height: height)
                let opacity = level < 0.04 ? 0.27 : 0.55 + 0.45 * Double(index + 1) / Double(count)
                context.fill(Capsule().path(in: rect), with: .color(RecordingAppearance.mint.opacity(opacity)))
            }
        }
        .accessibilityHidden(true)
    }
}
