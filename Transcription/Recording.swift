import Foundation

struct RecordingIndex: Codable {
    var recordings: [Recording]
    var deletedSpendMicros: Int

    init(recordings: [Recording], deletedSpendMicros: Int = 0) {
        self.recordings = recordings
        self.deletedSpendMicros = deletedSpendMicros
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let legacyRecordings = try? container.decode([Recording].self) {
            self.init(recordings: legacyRecordings)
            return
        }
        let index = try decoder.container(keyedBy: CodingKeys.self)
        self.init(recordings: try index.decode([Recording].self, forKey: .recordings),
                  deletedSpendMicros: try index.decode(Int.self, forKey: .deletedSpendMicros))
    }

    var knownSpendMicros: Int {
        recordings.reduce(deletedSpendMicros) { $0 + $1.knownSpendMicros }
    }

    mutating func removeRecording(at index: Int) -> Recording {
        let recording = recordings.remove(at: index)
        deletedSpendMicros += recording.knownSpendMicros
        return recording
    }
}

struct Recording: Codable, Identifiable {
    let id: UUID
    let createdAt: Date
    var title: String
    var duration: TimeInterval = 0
    var isCapturing = true
    var raw: String?
    var refined: String?
    var runs: [ProcessingRun] = []

    var latest: ProcessingRun? { runs.last }
    var knownSpendMicros: Int { charges.compactMap(\.micros).reduce(0, +) }

    var charges: [Charge] {
        runs.flatMap { run in
            guard run.status == .paused, let request = run.checkpoint?.paidRequest else { return run.charges }
            return run.charges + [Charge(model: request.model, micros: nil)]
        }
    }
}

struct EditingSettings: Codable {
    var prompt = ""
    var glossary = ""
}

struct ProcessingRun: Codable, Identifiable {
    let id: UUID
    let refineOnly: Bool
    var settings: EditingSettings
    var status = Stage.uploading
    var charges: [Charge] = []
    var error: String?
    var checkpoint: TranscriptionCheckpoint?

    var displayError: String? {
        let noWords = DashScopeError.noWordsCode
        if error == "百炼转写任务未完成（\(noWords)）。" { return DashScopeError.noSpeech.errorDescription }
        return error
    }

    var statusLabel: String {
        if status == .failed, displayError == DashScopeError.noSpeech.errorDescription {
            return "未识别到文字"
        }
        return status.label
    }
}

enum Stage: String, Codable {
    case uploading, queued, transcribing, refining, ready, paused, failed, uploadFailed

    var isPending: Bool {
        switch self {
        case .uploading, .queued, .transcribing, .refining: true
        case .ready, .paused, .failed, .uploadFailed: false
        }
    }

    var label: String {
        switch self {
        case .uploading: "等待上传"
        case .queued: "排队中"
        case .transcribing: "正在转写"
        case .refining: "正在精修"
        case .ready: "文稿已就绪"
        case .paused: "处理已暂停"
        case .failed: "处理失败"
        case .uploadFailed: "上传失败"
        }
    }
}

struct TranscriptionCheckpoint: Codable {
    var upload: TemporaryAudio?
    var taskID: String?
    var paidRequest: PaidRequest?
    var editedChunks: [String] = []
}

enum PaidRequest: String, Codable {
    case transcription, editing

    var model: String {
        switch self {
        case .transcription: DashScope.asrModel
        case .editing: DashScope.editModel
        }
    }
}

struct TemporaryAudio: Codable {
    let url: String
    let validUntil: Date
}

struct Charge: Codable {
    let model: String
    let micros: Int?
}

func estimatedSpend(_ charges: [Charge]) -> String {
    let known = charges.compactMap(\.micros)
    if known.isEmpty && !charges.isEmpty { return "暂缺用量" }
    let formatted = formattedSpend(micros: known.reduce(0, +))
    return known.count == charges.count ? formatted : formatted + "（部分用量未返回）"
}

func formattedSpend(micros: Int) -> String {
    let amount = Double(micros) / 1_000_000
    return amount.formatted(.currency(code: "CNY").precision(.fractionLength(2...4)))
}

func durationLabel(_ duration: TimeInterval) -> String {
    let total = Int(max(0, duration))
    let minutes = total / 60
    if minutes >= 60 { return String(format: "%d:%02d:%02d", minutes / 60, minutes % 60, total % 60) }
    return String(format: "%02d:%02d", minutes, total % 60)
}
