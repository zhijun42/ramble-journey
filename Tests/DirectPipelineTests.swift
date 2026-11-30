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
        let recording = try JSONDecoder().decode(Recording.self, from: Data(old.utf8))
        XCTAssertEqual(recording.raw, "旧文稿")
        XCTAssertEqual(recording.latest?.status, .ready)
        XCTAssertEqual(recording.charges.first?.micros, 2200)
        XCTAssertNil(recording.latest?.checkpoint)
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
    let failSubmit: Bool

    init(failSubmit: Bool = false) {
        self.failSubmit = failSubmit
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
        return .finished(text: "今天走路时我想了想这周要做的事。",
                         charge: Charge(model: DashScope.asrModel, micros: 198_000))
    }

    func edit(_ excerpt: EditingExcerpt, settings: EditingSettings) async throws -> EditingResult {
        calls.append("edit")
        excerpts.append(excerpt)
        return EditingResult(text: excerpt.excerpt, charge: Charge(model: DashScope.editModel, micros: 8000))
    }
}
