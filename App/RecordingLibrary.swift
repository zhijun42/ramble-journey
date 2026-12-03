import ActivityKit
import AVFAudio
import BackgroundTasks
import CoreLocation
import SwiftUI

enum EditingPreferences {
    static let promptKey = "editingPrompt"
    static let glossaryKey = "personalGlossary"

    static let defaultPrompt: String = {
        guard let url = Bundle.main.url(forResource: "DefaultEditingPrompt", withExtension: "txt"),
              let text = try? String(contentsOf: url, encoding: .utf8) else { return "" }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }()

    static var prompt: String { UserDefaults.standard.string(forKey: promptKey) ?? defaultPrompt }
}

@MainActor
final class RecordingLibrary: NSObject, ObservableObject, AVAudioPlayerDelegate, AVAudioRecorderDelegate {
    private struct PlacePrefetch {
        let lookup: RecordingLocationLookup
        let startedAt: Date
        var waitingRecordings: Set<UUID> = []
    }

    static let shared = RecordingLibrary()
    private static let pendingPlaceTitle = "正在获取地点…"

    @Published private(set) var recordings: [Recording] = []
    @Published private(set) var capturing: UUID?
    @Published private(set) var isRecordingPaused = false
    @Published private(set) var elapsed: TimeInterval = 0
    @Published private(set) var levels = Array(repeating: 0.0, count: 44)
    @Published private(set) var inputName = ""
    @Published private(set) var playing: UUID?
    @Published private(set) var playhead: TimeInterval = 0
    @Published var error: String?

    var knownSpendMicros: Int { recordingIndex.knownSpendMicros }

    var settings: EditingSettings {
        EditingSettings(prompt: EditingPreferences.prompt,
                        glossary: UserDefaults.standard.string(forKey: EditingPreferences.glossaryKey) ?? "")
    }

    private let folder = URL.applicationSupportDirectory.appending(path: "RambleJourney", directoryHint: .isDirectory)
    private var indexURL: URL { folder.appending(path: "recordings.json") }
    private var deletedSpendMicros = 0
    private var recordingIndex: RecordingIndex {
        RecordingIndex(recordings: recordings, deletedSpendMicros: deletedSpendMicros)
    }
    private var locationLookups: [UUID: RecordingLocationLookup] = [:]
    private var placePrefetch: PlacePrefetch?
    private var recentPlace: ResolvedRecordingPlace?
    private var recorder: AVAudioRecorder?
    private var player: AVAudioPlayer?
    private var playbackID: UUID?
    private var timer: Timer?
    private var activity: Activity<RecordingActivity>?
    private var activityUpdate: Task<Void, Never>?
    private var lastIslandUpdate: TimeInterval = 0
    private var requestingMicrophone = false
    private var interruption: NSObjectProtocol?
    private let processing = TranscriptionSchedule()
    private var storageAvailable = false

    override private init() {
        super.init()
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                    attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
            if FileManager.default.fileExists(atPath: indexURL.path) {
                let index = try JSONDecoder().decode(RecordingIndex.self, from: Data(contentsOf: indexURL))
                recordings = index.recordings
                deletedSpendMicros = index.deletedSpendMicros
            }
            storageAvailable = true
            recoverFiles()
            recoverRecordings()
        } catch {
            self.error = "无法读取录音资料库。\(error.localizedDescription)"
        }
        interruption = NotificationCenter.default.addObserver(forName: AVAudioSession.interruptionNotification,
                                                               object: nil, queue: .main) { [weak self] notification in
            guard let raw = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  AVAudioSession.InterruptionType(rawValue: raw) == .began else { return }
            Task { @MainActor in
                guard let self else { return }
                if !self.isRecordingPaused {
                    await self.stopRecording()
                }
                self.pausePlayback()
            }
        }
        let previousActivities = Activity<RecordingActivity>.activities
        Task {
            for old in previousActivities { await old.end(nil, dismissalPolicy: .immediate) }
        }
    }

    private func recoverRecordings() {
        var changed = false
        for index in recordings.indices {
            if recordings[index].title == Self.pendingPlaceTitle, recordings[index].hasCustomTitle != true {
                recordings[index].title = Self.timestampTitle(recordings[index].createdAt)
                changed = true
            }
            if recordings[index].isCapturing {
                let url = audioURL(recordings[index].id)
                recordings[index].duration = (try? AVAudioPlayer(contentsOf: url).duration) ?? 0
                recordings[index].isCapturing = false
                changed = true
            }
            if let runIndex = recordings[index].runs.indices.last {
                var run = recordings[index].runs[runIndex]
                if run.checkpoint == nil && (run.status.isPending || run.status == .uploadFailed) {
                    run.status = .failed
                    run.error = "此任务来自旧版服务。可从手机里的录音重新转写。"
                    recordings[index].runs[runIndex] = run
                    changed = true
                }
            }
        }
        if changed { persist() }
    }

    private func recoverFiles() {
        let files = FileManager.default
        let entries = (try? files.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        let recordingIDs = Set(recordings.map(\.id))
        for file in entries {
            if file.lastPathComponent.hasPrefix("upload-"), file.pathExtension == "multipart" {
                try? files.removeItem(at: file)
            } else if file.pathExtension == "deleting" {
                let audio = file.deletingPathExtension()
                guard audio.pathExtension == "m4a", let id = UUID(uuidString: audio.deletingPathExtension().lastPathComponent) else { continue }
                if recordingIDs.contains(id), !files.fileExists(atPath: audio.path) {
                    do { try files.moveItem(at: file, to: audio) } catch { self.error = error.localizedDescription }
                } else {
                    try? files.removeItem(at: file)
                }
            }
        }
    }

    private func audioURL(_ id: UUID) -> URL {
        folder.appending(path: id.uuidString + ".m4a")
    }

    private func writeIndex(_ index: RecordingIndex? = nil) throws {
        try JSONEncoder().encode(index ?? recordingIndex)
            .write(to: indexURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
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
        let authorization = RecordingLocationLookup.authorizationStatus
        let hasPermission = authorization == .authorizedWhenInUse || authorization == .authorizedAlways
        let canLookUpPlace = hasPermission || authorization == .notDetermined
        let cached = hasPermission ? freshPlace(at: now) : nil
        let title = cached?.place.name ?? (canLookUpPlace ? Self.pendingPlaceTitle : Self.timestampTitle(now))
        let item = Recording(id: UUID(), createdAt: now, title: title, place: cached?.place)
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
            isRecordingPaused = false
            elapsed = 0
            inputName = session.currentRoute.inputs.first?.portName ?? ""
            levels = Array(repeating: 0, count: levels.count)
            lastIslandUpdate = 0
            let attributes = RecordingActivity(startedAt: Date(), recordingID: item.id)
            activity = try? Activity.request(attributes: attributes, content: liveRecordingContent)
            startTimer()
            if canLookUpPlace { lookUpPlace(for: item, cached: cached) }
        } catch {
            recordings.removeAll { $0.id == item.id }
            persist()
            try? FileManager.default.removeItem(at: audioURL(item.id))
            try? session.setActive(false, options: .notifyOthersOnDeactivation)
            self.error = error.localizedDescription
        }
    }

    func prefetchRecordingPlace() {
        let now = Date()
        let authorization = RecordingLocationLookup.authorizationStatus
        guard authorization == .authorizedWhenInUse || authorization == .authorizedAlways else {
            recentPlace = nil
            return
        }
        guard capturing == nil, placePrefetch == nil, freshPlace(at: now) == nil else { return }

        let lookup = RecordingLocationLookup(startedAt: now, allowsAuthorizationRequest: false) { [weak self] sample in
            self?.finishPlacePrefetch(sample)
        }
        placePrefetch = PlacePrefetch(lookup: lookup, startedAt: now)
        lookup.start()
    }

    private func finishPlacePrefetch(_ sample: ResolvedRecordingPlace?) {
        let waiting = placePrefetch?.waitingRecordings ?? []
        placePrefetch = nil
        if let sample { rememberPlace(sample) }
        for id in waiting {
            guard let recording = recordings.first(where: { $0.id == id }) else { continue }
            if let sample, sample.matchesRecordingStart(recording.createdAt) {
                updatePlace(sample, for: id)
            } else {
                lookUpPlace(for: recording, cached: nil)
            }
        }
    }

    private func freshPlace(at date: Date) -> ResolvedRecordingPlace? {
        guard let recentPlace, recentPlace.isFresh(at: date) else { return nil }
        return recentPlace
    }

    private func rememberPlace(_ sample: ResolvedRecordingPlace) {
        if let recentPlace, recentPlace.location.timestamp > sample.location.timestamp { return }
        recentPlace = sample
    }

    private static func timestampTitle(_ date: Date) -> String {
        date.formatted(date: .abbreviated, time: .shortened)
    }

    private func lookUpPlace(for recording: Recording, cached: ResolvedRecordingPlace?) {
        let id = recording.id
        if cached == nil, let startedAt = placePrefetch?.startedAt,
           (0...5).contains(recording.createdAt.timeIntervalSince(startedAt)) {
            placePrefetch?.waitingRecordings.insert(id)
            return
        }
        let lookup = RecordingLocationLookup(startedAt: recording.createdAt, cached: cached) { [weak self] sample in
            guard let self else { return }
            self.locationLookups[id] = nil
            self.updatePlace(sample, for: id)
        }
        locationLookups[id] = lookup
        lookup.start()
    }

    private func updatePlace(_ sample: ResolvedRecordingPlace?, for id: UUID) {
        guard let index = recordings.firstIndex(where: { $0.id == id }) else { return }
        let original = recordings[index]
        if let sample {
            rememberPlace(sample)
            recordings[index].place = sample.place
            if original.hasCustomTitle != true { recordings[index].title = sample.place.name }
        } else if original.title == Self.pendingPlaceTitle, original.hasCustomTitle != true {
            recordings[index].title = Self.timestampTitle(original.createdAt)
        }
        do { try writeIndex() } catch { recordings[index] = original }
    }

    private func cancelLocationLookup(for id: UUID) {
        placePrefetch?.waitingRecordings.remove(id)
        locationLookups.removeValue(forKey: id)?.cancel()
    }

    func setRecordingPaused(_ paused: Bool, id: UUID) async throws {
        guard capturing == id, let recorder, isRecordingPaused != paused else { return }
        let session = AVAudioSession.sharedInstance()
        if paused {
            elapsed = max(elapsed, recorder.currentTime)
            recorder.pause()
            isRecordingPaused = true
            timer?.invalidate()
            levels = Array(repeating: 0, count: levels.count)
            try? session.setActive(false, options: .notifyOthersOnDeactivation)
        } else {
            try session.setActive(true)
            guard recorder.record() else {
                try? session.setActive(false, options: .notifyOthersOnDeactivation)
                throw AudioError.resume
            }
            isRecordingPaused = false
            inputName = session.currentRoute.inputs.first?.portName ?? ""
            lastIslandUpdate = elapsed
            startTimer()
        }
        await queueActivityUpdate()?.value
    }

    func stopRecording(id expectedID: UUID? = nil, discard: Bool = false) async {
        guard let id = capturing, expectedID == nil || expectedID == id,
              let recorder, let index = recordings.firstIndex(where: { $0.id == id }) else { return }
        let seconds = isRecordingPaused ? elapsed : max(elapsed, recorder.currentTime)
        capturing = nil
        isRecordingPaused = false
        self.recorder = nil
        recorder.stop()
        recordings[index].duration = (try? AVAudioPlayer(contentsOf: audioURL(id)).duration) ?? seconds
        recordings[index].isCapturing = false
        timer?.invalidate()
        let completedActivity = activity
        let pendingUpdate = activityUpdate
        activity = nil
        activityUpdate = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        if discard {
            cancelLocationLookup(for: id)
            do {
                try removeRecording(at: index)
            } catch {
                if recordings[index].title == Self.pendingPlaceTitle, recordings[index].hasCustomTitle != true {
                    recordings[index].title = Self.timestampTitle(recordings[index].createdAt)
                }
                persist()
                self.error = "录音已停止，但无法丢弃。\(error.localizedDescription)"
            }
        } else {
            persist()
            if DashScopeCredential.apiKey != nil, recordings[index].duration > 0 {
                beginProcessing(id)
            }
        }
        await pendingUpdate?.value
        await completedActivity?.end(nil, dismissalPolicy: .immediate)
    }

    nonisolated func audioRecorderDidFinishRecording(_ recorder: AVAudioRecorder, successfully flag: Bool) {
        Task { @MainActor in
            guard self.recorder === recorder, !self.isRecordingPaused else { return }
            await self.stopRecording()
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
        if let recorder, !isRecordingPaused {
            elapsed = max(elapsed, recorder.currentTime)
            inputName = AVAudioSession.sharedInstance().currentRoute.inputs.first?.portName ?? ""
            recorder.updateMeters()
            let level = (Double(recorder.averagePower(forChannel: 0)) + 55) / 55
            levels = Array(levels.dropFirst()) + [min(1, max(0, level))]
            if elapsed - lastIslandUpdate >= 1.5 {
                lastIslandUpdate = elapsed
                queueActivityUpdate()
            }
        } else if let player, player.isPlaying {
            playhead = player.currentTime
        }
    }

    @discardableResult
    private func queueActivityUpdate() -> Task<Void, Never>? {
        guard let activity else { return nil }
        let pending = activityUpdate
        let content = liveRecordingContent
        let update = Task {
            // An older waveform update must not overwrite a pause or resume.
            await pending?.value
            await activity.update(content)
        }
        activityUpdate = update
        return update
    }

    func refreshRecordingActivity() {
        queueActivityUpdate()
    }

    func endRecordingActivityOnTermination() async {
        await activity?.end(nil, dismissalPolicy: .immediate)
    }

    private var liveRecordingContent: ActivityContent<RecordingActivity.ContentState> {
        let peaks = stride(from: 0, to: levels.count, by: 2).map { index in
            levels[index..<min(index + 2, levels.count)].max() ?? 0
        }
        let now = Date()
        let clock = RecordingActivity.ContentState.Clock(elapsed: elapsed, sampledAt: now, isPaused: isRecordingPaused)
        return ActivityContent(state: .init(levels: peaks, clock: clock),
                               staleDate: now.addingTimeInterval(isRecordingPaused ? 60 : 30))
    }

    func rename(_ id: UUID, _ name: String) -> String? {
        guard let index = recordings.firstIndex(where: { $0.id == id }) else { return nil }
        let original = recordings[index]
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name != original.title else { return original.title }
        recordings[index].title = name
        recordings[index].hasCustomTitle = true
        do {
            try writeIndex()
            return name
        } catch {
            recordings[index] = original
            self.error = error.localizedDescription
            return original.title
        }
    }

    func deleteRecording(_ id: UUID) {
        guard let index = recordings.firstIndex(where: { $0.id == id }), !recordings[index].isCapturing else { return }
        do { try removeRecording(at: index) } catch {
            self.error = "无法删除录音。\(error.localizedDescription)"
        }
    }

    private func removeRecording(at index: Int) throws {
        let files = FileManager.default
        var updatedIndex = recordingIndex
        let recording = updatedIndex.removeRecording(at: index)
        let audio = audioURL(recording.id)
        let staged = audio.appendingPathExtension("deleting")

        // Keep the audio recoverable until the index has been written.
        if files.fileExists(atPath: audio.path) { try files.moveItem(at: audio, to: staged) }
        do {
            try writeIndex(updatedIndex)
        } catch {
            if files.fileExists(atPath: staged.path) { try files.moveItem(at: staged, to: audio) }
            throw error
        }

        deletedSpendMicros = updatedIndex.deletedSpendMicros
        recordings = updatedIndex.recordings
        if playbackID == recording.id { stopPlayback() }
        cancelLocationLookup(for: recording.id)
        for run in recording.runs { processing.cancel(id: run.id) }
        try? files.removeItem(at: staged)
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
        guard DashScopeCredential.apiKey != nil else {
            error = DashScopeCredential.missingKeyMessage
            return
        }
        let settings = self.settings
        if refineOnly && settings.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            error = "请先在设置中填写精修 Prompt。"
            return
        }
        let run = ProcessingRun(id: UUID(), refineOnly: refineOnly, settings: settings,
                                status: refineOnly ? .refining : .uploading, checkpoint: TranscriptionCheckpoint())
        recordings[index].runs.append(run)
        do {
            try writeIndex()
            startProcessing(recordings[index], run)
        } catch {
            recordings[index].runs.removeLast()
            self.error = error.localizedDescription
        }
    }

    func resumeProcessing(_ id: UUID, allowUncertainRetry: Bool = false) {
        guard let recording = recordings.first(where: { $0.id == id }), var run = recording.latest,
              run.status == .paused, var checkpoint = run.checkpoint else { return }
        guard DashScopeCredential.apiKey != nil else {
            error = DashScopeCredential.missingKeyMessage
            return
        }
        if let uncertain = checkpoint.paidRequest {
            guard allowUncertainRetry else { return }
            run.charges.append(Charge(model: uncertain.model, micros: nil))
            checkpoint.paidRequest = nil
            run.checkpoint = checkpoint
        }
        run.error = nil
        if recording.raw != nil || run.refineOnly {
            run.status = .refining
        } else {
            run.status = checkpoint.taskID == nil ? .uploading : .transcribing
        }
        do {
            try saveRun(record: id, run: run)
            startProcessing(recording, run)
        } catch {
            self.error = error.localizedDescription
        }
    }

    func resumePending() {
        guard DashScopeCredential.apiKey != nil else { return }
        for recording in recordings {
            guard let run = recording.latest, run.checkpoint != nil, run.status.isPending else { continue }
            startProcessing(recording, run)
        }
    }

    private func startProcessing(_ recording: Recording, _ run: ProcessingRun) {
        processing.start(id: run.id, title: "正在整理录音") { [weak self] task in
            guard let self else { return false }
            return await self.process(record: recording.id, runID: run.id, task: task)
        }
    }

    private func process(record id: UUID, runID: UUID, task: BGContinuedProcessingTask?) async -> Bool {
        guard let recording = recordings.first(where: { $0.id == id }), let run = recording.latest,
              run.id == runID, run.status.isPending else { return false }
        guard let key = DashScopeCredential.apiKey else { return false }
        let pipeline = DirectPipeline(service: DashScope(apiKey: key), currentPrompt: { EditingPreferences.prompt })
        updateProgress(task, run: run, raw: recording.raw)
        do {
            try await pipeline.process(audio: audioURL(id), raw: recording.raw, run: run) { state, raw, refined in
                try self.saveRun(record: id, run: state, raw: raw, refined: refined)
                self.updateProgress(task, run: state, raw: raw)
            }
            return true
        } catch {
            guard var saved = recordings.first(where: { $0.id == id })?.latest, saved.id == runID else { return false }
            if saved.checkpoint?.paidRequest != nil {
                saved.status = .paused
                saved.error = DashScopeError.uncertainRequest.errorDescription
            } else if Task.isCancelled {
                saved.error = "系统暂停了处理。回到 App 时会继续。"
            } else {
                if saved.status != .failed { saved.status = .paused }
                saved.error = error.localizedDescription
            }
            try? saveRun(record: id, run: saved)
            return false
        }
    }

    private func updateProgress(_ task: BGContinuedProcessingTask?, run: ProcessingRun, raw: String?) {
        guard let task else { return }
        let percent: Int
        switch run.status {
        case .uploading: percent = 10
        case .queued: percent = 30
        case .transcribing: percent = raw == nil ? 45 : 65
        case .refining:
            let total = raw.map { DirectPipeline.split($0).count } ?? 1
            let done = run.checkpoint?.editedChunks.count ?? 0
            percent = 70 + done * 25 / max(total, 1)
        case .ready: percent = 100
        case .failed, .paused, .uploadFailed: return
        }
        if task.progress.completedUnitCount != Int64(percent) {
            task.progress.completedUnitCount = Int64(percent)
            task.updateTitle("正在整理录音", subtitle: run.status.label)
        }
    }

    private func saveRun(record id: UUID, run: ProcessingRun, raw: String? = nil, refined: String? = nil) throws {
        guard let index = recordings.firstIndex(where: { $0.id == id }),
              let runIndex = recordings[index].runs.firstIndex(where: { $0.id == run.id }) else { throw CancellationError() }
        let original = recordings[index]
        if let raw { recordings[index].raw = raw }
        if let refined { recordings[index].refined = refined }
        recordings[index].runs[runIndex] = run
        do {
            try writeIndex()
        } catch {
            recordings[index] = original
            throw error
        }
    }
}

private enum AudioError: LocalizedError {
    case record, resume, play

    var errorDescription: String? {
        switch self {
        case .record: "麦克风未能开始录制。"
        case .resume: "麦克风未能继续录制。"
        case .play: "无法播放这段录音。"
        }
    }
}
