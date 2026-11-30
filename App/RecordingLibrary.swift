import ActivityKit
import AVFAudio
import SwiftUI

@MainActor
final class RecordingLibrary: NSObject, ObservableObject, AVAudioPlayerDelegate, AVAudioRecorderDelegate {
    static let shared = RecordingLibrary()

    @Published private(set) var recordings: [Recording] = []
    @Published private(set) var capturing: UUID?
    @Published private(set) var elapsed: TimeInterval = 0
    @Published private(set) var levels = Array(repeating: 0.04, count: 44)
    @Published private(set) var inputName = ""
    @Published private(set) var playing: UUID?
    @Published private(set) var playhead: TimeInterval = 0
    @Published var error: String?

    var settings: EditingSettings {
        EditingSettings(prompt: UserDefaults.standard.string(forKey: "editingPrompt") ?? "",
                        glossary: UserDefaults.standard.string(forKey: "personalGlossary") ?? "")
    }

    private let folder = URL.applicationSupportDirectory.appending(path: "RambleJourney", directoryHint: .isDirectory)
    private var indexURL: URL { folder.appending(path: "recordings.json") }
    private var recorder: AVAudioRecorder?
    private var player: AVAudioPlayer?
    private var playbackID: UUID?
    private var timer: Timer?
    private var activity: Activity<RecordingActivity>?
    private var lastIslandUpdate: TimeInterval = 0
    private var requestingMicrophone = false
    private var interruption: NSObjectProtocol?
    private var refreshing = false
    private var storageAvailable = false

    override private init() {
        super.init()
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                    attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
            if FileManager.default.fileExists(atPath: indexURL.path) {
                recordings = try JSONDecoder().decode([Recording].self, from: Data(contentsOf: indexURL))
            }
            storageAvailable = true
            recoverRecordings()
        } catch {
            self.error = "无法读取录音资料库。\(error.localizedDescription)"
        }
        CloudTransfers.shared.onTransfer = { [weak self] id, run, failure in
            self?.uploadCompleted(id: id, run: run, failure: failure)
        }
        interruption = NotificationCenter.default.addObserver(forName: AVAudioSession.interruptionNotification,
                                                               object: nil, queue: .main) { [weak self] notification in
            guard let raw = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  AVAudioSession.InterruptionType(rawValue: raw) == .began else { return }
            Task { @MainActor in
                if self?.capturing != nil { self?.stopRecording() }
                self?.pausePlayback()
            }
        }
        let previousActivities = Activity<RecordingActivity>.activities
        Task {
            for old in previousActivities { await old.end(nil, dismissalPolicy: .immediate) }
        }
    }

    private func recoverRecordings() {
        guard recordings.contains(where: \.isCapturing) else { return }
        for index in recordings.indices where recordings[index].isCapturing {
            let url = audioURL(recordings[index].id)
            recordings[index].duration = (try? AVAudioPlayer(contentsOf: url).duration) ?? 0
            recordings[index].isCapturing = false
        }
        persist()
    }

    private func audioURL(_ id: UUID) -> URL {
        folder.appending(path: id.uuidString + ".m4a")
    }

    private func writeIndex() throws {
        try JSONEncoder().encode(recordings).write(to: indexURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    private func persist() {
        do { try writeIndex() } catch { self.error = error.localizedDescription }
    }

    func startRecording() async {
        guard storageAvailable, capturing == nil, !requestingMicrophone else { return }
        requestingMicrophone = true
        defer { requestingMicrophone = false }
        guard await AVAudioApplication.requestRecordPermission() else {
            error = "请在系统设置中允许 Ramble Journey 使用麦克风。"
            return
        }
        stopPlayback()
        let now = Date()
        let item = Recording(id: UUID(), createdAt: now, title: now.formatted(date: .abbreviated, time: .shortened))
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playAndRecord, mode: .default, options: [.allowBluetoothHFP, .defaultToSpeaker])
            try session.setActive(true)
            if let headset = session.availableInputs?.first(where: { $0.portType == .bluetoothHFP }) {
                try? session.setPreferredInput(headset)
            }
            let file = audioURL(item.id)
            let next = try AVAudioRecorder(url: file, settings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 24_000,
                AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 48_000
            ])
            next.delegate = self
            next.isMeteringEnabled = true
            guard next.prepareToRecord() else { throw AudioError.record }
            try FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                                                  ofItemAtPath: file.path)
            recordings.insert(item, at: 0)
            try writeIndex()
            guard next.record() else { throw AudioError.record }
            recorder = next
            capturing = item.id
            elapsed = 0
            inputName = session.currentRoute.inputs.first?.portName ?? ""
            levels = Array(repeating: 0.04, count: 44)
            lastIslandUpdate = 0
            activity = try? Activity.request(attributes: RecordingActivity(startedAt: Date()),
                                             content: ActivityContent(state: .init(levels: Array(repeating: 0.04, count: 5)), staleDate: nil))
            startTimer()
        } catch {
            recordings.removeAll { $0.id == item.id }
            persist()
            try? FileManager.default.removeItem(at: audioURL(item.id))
            try? session.setActive(false, options: .notifyOthersOnDeactivation)
            self.error = error.localizedDescription
        }
    }

    func stopRecording() {
        guard let id = capturing, let recorder, let index = recordings.firstIndex(where: { $0.id == id }) else { return }
        let seconds = max(elapsed, recorder.currentTime)
        capturing = nil
        self.recorder = nil
        recorder.stop()
        recordings[index].duration = max(seconds, (try? AVAudioPlayer(contentsOf: audioURL(id)).duration) ?? 0)
        recordings[index].isCapturing = false
        persist()
        timer?.invalidate()
        if let activity {
            self.activity = nil
            Task { await activity.end(nil, dismissalPolicy: .immediate) }
        }
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        if CloudConnection.load().origin != nil, recordings[index].duration > 0 {
            beginProcessing(id)
        }
    }

    nonisolated func audioRecorderDidFinishRecording(_ recorder: AVAudioRecorder, successfully flag: Bool) {
        Task { @MainActor in
            guard self.recorder === recorder else { return }
            self.stopRecording()
            if !flag { self.error = "录音意外结束，已保留可读取的部分。" }
        }
    }

    private func startTimer() {
        timer?.invalidate()
        let timer = Timer(timeInterval: 0.08, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private func tick() {
        if let recorder {
            elapsed = recorder.currentTime
            inputName = AVAudioSession.sharedInstance().currentRoute.inputs.first?.portName ?? ""
            recorder.updateMeters()
            let level = (Double(recorder.averagePower(forChannel: 0)) + 55) / 55
            levels = Array(levels.dropFirst()) + [min(1, max(0.035, level))]
            if elapsed - lastIslandUpdate >= 1.5, let activity {
                lastIslandUpdate = elapsed
                let samples = Array(levels.suffix(20))
                let peaks = stride(from: 0, to: samples.count, by: 4).map { samples[$0..<($0 + 4)].max() ?? 0 }
                Task { await activity.update(ActivityContent(state: .init(levels: peaks), staleDate: nil)) }
            }
        } else if let player, player.isPlaying {
            playhead = player.currentTime
        }
    }

    func rename(_ id: UUID, _ name: String) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, let index = recordings.firstIndex(where: { $0.id == id }) else { return }
        recordings[index].title = name
        persist()
    }

    func togglePlayback(_ id: UUID) {
        guard capturing == nil else { error = "录音结束后可以回听。"; return }
        if playing == id { pausePlayback(); return }
        do {
            try preparePlayback(id)
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback)
            try session.setActive(true)
            guard player?.play() == true else { throw AudioError.play }
            playing = id
            startTimer()
        } catch {
            stopPlayback()
            self.error = error.localizedDescription
        }
    }

    func playbackPosition(for id: UUID) -> TimeInterval { playbackID == id ? playhead : 0 }

    private func preparePlayback(_ id: UUID) throws {
        guard playbackID != id || player == nil else { return }
        stopPlayback()
        let audio = try AVAudioPlayer(contentsOf: audioURL(id))
        audio.delegate = self
        player = audio
        playbackID = id
    }

    func seek(_ id: UUID, seconds: TimeInterval) {
        guard capturing == nil else { return }
        do {
            try preparePlayback(id)
            guard let player else { return }
            player.currentTime = min(max(seconds, 0), player.duration)
            playhead = player.currentTime
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func pausePlayback() {
        guard playing != nil else { return }
        player?.pause()
        playhead = player?.currentTime ?? 0
        playing = nil
        timer?.invalidate()
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    func stopPlayback() {
        pausePlayback()
        player?.stop()
        player = nil
        playbackID = nil
        playhead = 0
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor in
            guard self.player === player else { return }
            self.pausePlayback()
            self.playhead = 0
            self.player?.currentTime = 0
        }
    }

    func beginProcessing(_ id: UUID, refineOnly: Bool = false) {
        guard let index = recordings.firstIndex(where: { $0.id == id }),
              recordings[index].latest?.status.isPending != true,
              !recordings[index].isCapturing, recordings[index].duration > 0 else { return }
        let connection = CloudConnection.load()
        guard connection.origin != nil, !connection.token.isEmpty else {
            error = CloudError.configuration.errorDescription
            return
        }
        let settings = self.settings
        guard let encoded = try? JSONEncoder().encode(settings), encoded.count <= 12_000 else {
            error = CloudError.settingsTooLarge.errorDescription
            return
        }
        if refineOnly && settings.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            error = "请先在设置中填写精修 Prompt。"
            return
        }
        let run = ProcessingRun(id: UUID(), refineOnly: refineOnly, settings: settings)
        recordings[index].runs.append(run)
        submit(id, run: run)
    }

    func retryUpload(_ id: UUID) {
        guard let item = recordings.first(where: { $0.id == id }), var run = item.latest, run.status == .uploadFailed else { return }
        run.status = .uploading
        run.error = nil
        updateRun(id: id, run: run.id) { $0 = run }
        submit(id, run: run)
    }

    private func submit(_ id: UUID, run: ProcessingRun) {
        do {
            try writeIndex()
            let file = run.refineOnly ? folder.appending(path: run.id.uuidString + ".json") : audioURL(id)
            if run.refineOnly {
                try Data("{}".utf8).write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            }
            try CloudTransfers.shared.upload(record: id, run: run, file: file)
        } catch {
            uploadCompleted(id: id, run: run.id, failure: error.localizedDescription)
        }
    }

    private func uploadCompleted(id: UUID, run: UUID, failure: String?) {
        try? FileManager.default.removeItem(at: folder.appending(path: run.uuidString + ".json"))
        updateRun(id: id, run: run) {
            guard $0.status == .uploading || $0.status == .uploadFailed else { return }
            $0.status = failure == nil ? .queued : .uploadFailed
            $0.error = failure
        }
    }

    private func updateRun(id: UUID, run: UUID, change: (inout ProcessingRun) -> Void) {
        guard let index = recordings.firstIndex(where: { $0.id == id }),
              let runIndex = recordings[index].runs.firstIndex(where: { $0.id == run }) else { return }
        change(&recordings[index].runs[runIndex])
        persist()
    }

    func refresh() async {
        guard !refreshing else { return }
        refreshing = true
        defer { refreshing = false }
        let pending = recordings.compactMap { item -> (UUID, ProcessingRun)? in
            guard let run = item.latest, run.status.isPending || run.status == .uploadFailed else { return nil }
            return (item.id, run)
        }
        guard !pending.isEmpty else { return }
        let active = await CloudTransfers.shared.session.allTasks
        let connection = CloudConnection.load()
        await withTaskGroup(of: (UUID, UUID, RemoteRun?, Bool)?.self) { group in
            for (id, run) in pending {
                let uploading = active.contains { $0.taskDescription == id.uuidString + "/" + run.id.uuidString }
                group.addTask {
                    guard let request = try? connection.request(record: id, run: run.id) else { return nil }
                    guard let (data, response) = try? await URLSession.shared.data(for: request),
                          let status = (response as? HTTPURLResponse)?.statusCode else { return nil }
                    let remote = status == 200 ? try? JSONDecoder().decode(RemoteRun.self, from: data) : nil
                    return (id, run.id, remote, status == 404 && run.status == .uploading && !uploading)
                }
            }
            for await result in group {
                guard let (id, run, remote, lostUpload) = result else { continue }
                if let remote {
                    guard let index = recordings.firstIndex(where: { $0.id == id && $0.latest?.id == run }) else { continue }
                    if let raw = remote.raw { recordings[index].raw = raw }
                    if let refined = remote.refined { recordings[index].refined = refined }
                    updateRun(id: id, run: run) { current in
                        current.status = remote.status
                        current.charges = remote.charges
                        current.error = remote.error
                    }
                } else if lostUpload, recordings.first(where: { $0.id == id })?.latest?.status == .uploading {
                    uploadCompleted(id: id, run: run, failure: "上传已中断，点击重试。")
                }
            }
        }
    }
}

private enum AudioError: LocalizedError {
    case record, play

    var errorDescription: String? {
        switch self {
        case .record: "麦克风未能开始录制。"
        case .play: "无法播放这段录音。"
        }
    }
}
