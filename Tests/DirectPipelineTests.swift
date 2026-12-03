import Foundation
import XCTest
@testable import RambleTranscription

final class DirectPipelineTests: XCTestCase {
    private let audio = URL(fileURLWithPath: "/tmp/ramble-test.m4a")

    @MainActor
    func testRunsAllStepsAndPersistsPaidRequestBeforeEachCall() async throws {
        let service = FakeProvider()
        var snapshots: [ProcessingRun] = []
        var raw: String?
        var refined: String?
        try await pipeline(service).process(audio: audio, raw: nil, run: makeRun()) { state, source, result in
            snapshots.append(state)
            raw = source
            refined = result
        }
        let calls = await service.calls
        XCTAssertEqual(calls, ["upload", "submit", "poll:task-1", "edit"])
        XCTAssertEqual(snapshots.first(where: { $0.status == .queued })?.checkpoint?.paidRequest, .transcription)
        XCTAssertEqual(snapshots.first(where: { $0.status == .refining })?.checkpoint?.paidRequest, .editing)
        XCTAssertEqual(snapshots.last?.checkpoint?.taskID, "task-1")
        XCTAssertEqual(snapshots.last?.charges.compactMap(\.micros), [198_000, 8000])
        XCTAssertEqual(snapshots.last?.status, .ready)
        XCTAssertEqual(raw, "今天走路时我想了想这周要做的事。")
        XCTAssertEqual(refined, raw)
    }

    @MainActor
    func testResumesExistingASREvenWhenTemporaryUploadHasExpired() async throws {
        let service = FakeProvider()
        var state = makeRun(prompt: "")
        state.checkpoint?.taskID = "persisted-task"
        state.checkpoint?.upload = TemporaryAudio(url: "oss://expired.m4a", validUntil: .distantPast)
        try await pipeline(service).process(audio: audio, raw: nil, run: state) { state, _, _ in
            XCTAssertEqual(state.checkpoint?.taskID, "persisted-task")
        }
        let calls = await service.calls
        XCTAssertEqual(calls, ["poll:persisted-task"])
    }

    @MainActor
    func testKeepsCompletedEditsAndTheirChargesWhenResuming() async throws {
        let service = FakeProvider()
        var state = makeRun(refineOnly: true)
        state.checkpoint?.editedChunks = ["之前处理的片段"]
        state.charges = [Charge(model: DashScope.editModel, micros: 1000)]
        let raw = String(repeating: "甲", count: 2800) + "还有下一段。"
        var last: ProcessingRun?
        var output: String?
        try await pipeline(service).process(audio: audio, raw: raw, run: state) { saved, _, result in
            last = saved
            output = result
        }
        let calls = await service.calls
        let excerpts = await service.excerpts
        XCTAssertEqual(calls, ["edit"])
        XCTAssertEqual(excerpts.first?.excerpt, "还有下一段。")
        XCTAssertEqual(output, "之前处理的片段\n\n还有下一段。")
        XCTAssertEqual(last?.charges.compactMap(\.micros), [1000, 8000])
    }

    @MainActor
    func testReadsTheLatestPromptBeforeEveryEditRequest() async throws {
        let raw = String(repeating: "甲", count: 2800) + "第二段。"
        let service = FakeProvider(transcript: raw)
        var prompt = "开始转写时的提示"
        var runner = pipeline(service)
        runner.currentPrompt = { prompt }
        try await runner.process(audio: audio, raw: nil, run: makeRun()) { state, raw, _ in
            if state.status == .transcribing, raw != nil {
                prompt = "转写结束后更新的提示"
            }
            if state.checkpoint?.editedChunks.count == 1 {
                prompt = "第一段完成后更新的提示"
            }
        }
        let prompts = await service.prompts
        XCTAssertEqual(prompts, ["转写结束后更新的提示", "第一段完成后更新的提示"])
    }

    @MainActor
    func testClearingThePromptStopsFurtherCallsAndKeepsTheRawTranscript() async throws {
        let raw = String(repeating: "甲", count: 2800) + "第二段。"
        let service = FakeProvider()
        var prompt = "整理口述"
        var runner = pipeline(service)
        runner.currentPrompt = { prompt }
        var last: ProcessingRun?
        try await runner.process(audio: audio, raw: raw, run: makeRun(refineOnly: true)) { state, original, refined in
            last = state
            XCTAssertEqual(original, raw)
            XCTAssertNil(refined)
            if state.checkpoint?.editedChunks.count == 1 { prompt = " \n" }
        }
        let calls = await service.calls
        XCTAssertEqual(calls, ["edit"])
        XCTAssertEqual(last?.status, .ready)
        XCTAssertEqual(last?.charges.compactMap(\.micros), [8000])
    }

    @MainActor
    func testDoesNotAutomaticallyRepeatAPaidRequestAfterAmbiguousFailure() async throws {
        let failingService = FakeProvider(failSubmit: true)
        var latest = makeRun()
        do {
            try await pipeline(failingService).process(audio: audio, raw: nil, run: latest) { state, _, _ in
                latest = state
            }
            XCTFail("Expected a transport error")
        } catch {
            XCTAssertEqual(latest.checkpoint?.paidRequest, .transcription)
            XCTAssertNil(latest.checkpoint?.taskID)
        }

        let resumedService = FakeProvider()
        do {
            try await pipeline(resumedService).process(audio: audio, raw: nil, run: latest) { _, _, _ in }
            XCTFail("An ambiguous paid request requires a decision")
        } catch {
            XCTAssertEqual(error.localizedDescription, DashScopeError.uncertainRequest.localizedDescription)
        }
        let resumedCalls = await resumedService.calls
        XCTAssertTrue(resumedCalls.isEmpty)
    }

    func testLoadsPreviousWorkerRecordingsWithTheirExistingTextAndFees() throws {
        let old = """
        {
            "id": "FCC5D6FA-EA23-49D6-BB88-0CC2DB180F30",
            "createdAt": 0, "title": "旧录音", "duration": 12, "isCapturing": false, "raw": "旧文稿",
            "runs": [{
                "id": "FEB02D7A-3805-4190-A7F9-20F9FB9223BE",
                "refineOnly": false, "settings": {"prompt": "", "glossary": ""},
                "status": "ready", "charges": [{"model":"fun-asr","micros": 2200}]
            }]
        }
        """
        let index = try JSONDecoder().decode(RecordingIndex.self, from: Data("[\(old)]".utf8))
        let recording = try XCTUnwrap(index.recordings.first)
        XCTAssertEqual(recording.raw, "旧文稿")
        XCTAssertEqual(recording.latest?.status, .ready)
        XCTAssertEqual(recording.charges.first?.micros, 2200)
        XCTAssertNil(recording.latest?.checkpoint)
        XCTAssertNil(recording.place)
    }

    @MainActor
    func testEmptyRecognitionResultShowsAReasonAndLeavesUnreportedUsageOutOfTheTotal() async throws {
        let service = FakeProvider(pollError: .taskFailed(DashScopeError.noWordsCode))
        var latest = makeRun()
        do {
            try await pipeline(service).process(audio: audio, raw: nil, run: latest) { state, _, _ in latest = state }
            XCTFail("Expected empty recognition to end without a transcript")
        } catch {
            latest.error = error.localizedDescription
        }
        XCTAssertEqual(latest.status, .failed)
        XCTAssertEqual(latest.statusLabel, "未识别到文字")
        XCTAssertEqual(latest.displayError, DashScopeError.noSpeech.errorDescription)
        XCTAssertEqual(estimatedSpend(latest.charges), "暂缺用量")
        latest.error = "百炼转写任务未完成（ASR_RESPONSE_HAVE_NO_WORDS）。"
        XCTAssertEqual(latest.statusLabel, "未识别到文字")

        let failed = Recording(id: UUID(), createdAt: .now, title: "短录音", duration: 2.26, isCapturing: false, runs: [latest])
        var finishedRun = makeRun()
        finishedRun.charges = [Charge(model: DashScope.asrModel, micros: 11_200)]
        let finished = Recording(id: UUID(), createdAt: .now, title: "已完成", isCapturing: false, runs: [finishedRun])
        let index = RecordingIndex(recordings: [failed, finished])
        XCTAssertEqual(index.knownSpendMicros, 11_200)
    }

    func testDeletingOneRecordingKeepsItsKnownSpendAndTheOtherRecording() throws {
        var run = makeRun()
        run.charges = [Charge(model: DashScope.asrModel, micros: 11_200), Charge(model: DashScope.editModel, micros: nil)]
        let removed = Recording(id: UUID(), createdAt: .now, title: "待删除", isCapturing: false, runs: [run])
        let kept = Recording(id: UUID(), createdAt: .now, title: "保留", isCapturing: false,
                             place: RecordingPlace(name: "五角场", address: "上海市杨浦区五角场"))
        var index = RecordingIndex(recordings: [removed, kept])
        XCTAssertEqual(index.removeRecording(at: 0).id, removed.id)

        let reloaded = try JSONDecoder().decode(RecordingIndex.self, from: JSONEncoder().encode(index))
        XCTAssertEqual(reloaded.recordings.map(\.id), [kept.id])
        XCTAssertEqual(reloaded.recordings.first?.place, kept.place)
        XCTAssertEqual(reloaded.knownSpendMicros, 11_200)
    }

    private func pipeline(_ provider: FakeProvider) -> DirectPipeline {
        DirectPipeline(service: provider, waitForASR: {})
    }

    private func makeRun(prompt: String = "整理成简洁的中文", refineOnly: Bool = false) -> ProcessingRun {
        ProcessingRun(id: UUID(), refineOnly: refineOnly, settings: EditingSettings(prompt: prompt),
                      checkpoint: TranscriptionCheckpoint())
    }
}

private actor FakeProvider: TranscriptionProvider {
    private(set) var calls: [String] = []
    private(set) var excerpts: [EditingExcerpt] = []
    private(set) var prompts: [String] = []
    let failSubmit: Bool
    let transcript: String
    let pollError: DashScopeError?

    init(failSubmit: Bool = false, transcript: String = "今天走路时我想了想这周要做的事。", pollError: DashScopeError? = nil) {
        self.failSubmit = failSubmit
        self.transcript = transcript
        self.pollError = pollError
    }

    func upload(_ audio: URL) async throws -> TemporaryAudio {
        calls.append("upload")
        return TemporaryAudio(url: "oss://fixture.m4a", validUntil: .distantFuture)
    }

    func submit(_ audio: TemporaryAudio) async throws -> String {
        calls.append("submit")
        if failSubmit { throw URLError(.networkConnectionLost) }
        return "task-1"
    }

    func poll(_ taskID: String) async throws -> TranscriptionPoll {
        calls.append("poll:" + taskID)
        if let pollError { throw pollError }
        return .finished(text: transcript,
                         charge: Charge(model: DashScope.asrModel, micros: 198_000))
    }

    func edit(_ excerpt: EditingExcerpt, settings: EditingSettings) async throws -> EditingResult {
        calls.append("edit")
        excerpts.append(excerpt)
        prompts.append(settings.prompt)
        return EditingResult(text: excerpt.excerpt, charge: Charge(model: DashScope.editModel, micros: 8000))
    }
}
