import Foundation
import XCTest
@testable import RambleTranscription

final class DashScopeHTTPTests: XCTestCase {
    func testTemporaryUploadAndBothModelCallsUseExpectedCredentialsAndRoutes() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "ramble-http-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let audio = folder.appending(path: "recording.m4a")
        try Data(repeating: 0x42, count: 1_000_000).write(to: audio)

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubHTTP.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let api = DashScope(apiKey: "test-key", session: session)

        StubHTTP.stub = { request in
            let url = try XCTUnwrap(request.url)
            let authorization = request.value(forHTTPHeaderField: "Authorization")
            switch url.path {
            case "/api/v1/uploads":
                XCTAssertEqual(url.query, "action=getPolicy&model=fun-asr")
                XCTAssertEqual(authorization, "Bearer test-key")
                return """
                {"data":{"oss_access_key_id":"temporary-id","policy":"policy","signature":"signature",
                "upload_dir":"uploads/","upload_host":"https://dashscope-instant.oss-cn-beijing.aliyuncs.com/upload",
                "x_oss_object_acl":"private","x_oss_forbid_overwrite":"true","security_token":"session",
                "max_file_size_mb":"5"}}
                """
            case "/upload":
                XCTAssertNil(authorization)
                XCTAssertEqual(request.httpMethod, "POST")
                XCTAssertTrue(request.value(forHTTPHeaderField: "Content-Type")?.hasPrefix("multipart/form-data; boundary=ramble-") == true)
                let staged = try XCTUnwrap(try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
                    .first { $0.pathExtension == "multipart" })
                let form = try String(contentsOf: staged, encoding: .utf8)
                XCTAssertTrue(form.contains("name=\"x-oss-security-token\"\r\n\r\nsession"))
                let attachment = try XCTUnwrap(form.range(of: "name=\"file\"; filename="))
                XCTAssertNil(form[attachment.upperBound...].range(of: "Content-Disposition:"))
                return ""
            case "/api/v1/services/audio/asr/transcription":
                XCTAssertEqual(authorization, "Bearer test-key")
                XCTAssertEqual(request.value(forHTTPHeaderField: "X-DashScope-Async"), "enable")
                XCTAssertEqual(request.value(forHTTPHeaderField: "X-DashScope-OssResourceResolve"), "enable")
                return #"{"output":{"task_id":"known-id","task_status":"PENDING"}}"#
            case "/api/v1/tasks/known-id":
                XCTAssertEqual(authorization, "Bearer test-key")
                return """
                {"output":{"task_status":"SUCCEEDED","results":[{"subtask_status":"SUCCEEDED",
                "transcription_url":"https://dashscope-result-bj.oss-cn-beijing.aliyuncs.com/result.json"}]}}
                """
            case "/result.json":
                XCTAssertNil(authorization)
                return """
                {"properties":{"original_duration_in_milliseconds":1200000},
                "transcripts":[{"text":"原稿","content_duration_in_milliseconds":900000}]}
                """
            case "/compatible-mode/v1/chat/completions":
                XCTAssertEqual(authorization, "Bearer test-key")
                return """
                {"choices":[{"finish_reason":"stop","message":{"content":"精修稿"}}],
                "usage":{"prompt_tokens":1000,"completion_tokens":200,"prompt_tokens_details":{"cached_tokens":400}}}
                """
            default:
                XCTFail("Unexpected URL \(url)")
                throw URLError(.unsupportedURL)
            }
        }
        defer { StubHTTP.stub = nil }

        let upload = try await api.upload(audio)
        XCTAssertTrue(upload.url.hasPrefix("oss://uploads/"))
        let task = try await api.submit(upload)
        XCTAssertEqual(task, "known-id")
        guard case .finished(let raw, let asrCharge) = try await api.poll(task) else {
            XCTFail("Expected a finished transcription"); return
        }
        XCTAssertEqual(raw, "原稿")
        XCTAssertEqual(asrCharge.micros, 198_000)
        let edit = try await api.edit(EditingExcerpt(excerpt: raw, previousContext: nil, followingContext: nil),
                                      settings: EditingSettings(prompt: "轻度纠错"))
        XCTAssertEqual(edit.text, "精修稿")
        XCTAssertEqual(edit.charge.micros, 2960)
    }

    func testASRBillsOnlyReportedSpeechAndPreservesTheTranscriptWhenUsageIsMissing() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubHTTP.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel(); StubHTTP.stub = nil }
        let api = DashScope(apiKey: "test-key", session: session)
        let cases: [(speechFields: String, micros: Int?)] = [
            (#","content_duration":900000"#, 198_000),
            (#","content_duration_in_milliseconds":0"#, 0),
            ("", nil),
            (#","content_duration_in_milliseconds":"invalid","content_duration":-1"#, nil),
        ]

        for (speechFields, expectedMicros) in cases {
            StubHTTP.stub = { request in
                if request.url?.path == "/api/v1/tasks/cost-test" {
                    return """
                    {"output":{"task_status":"SUCCEEDED","results":[{"subtask_status":"SUCCEEDED",
                    "transcription_url":"https://dashscope-result-bj.oss-cn-beijing.aliyuncs.com/result.json"}]}}
                    """
                }
                return """
                {"properties":{"original_duration_in_milliseconds":1200000},
                "transcripts":[{"text":"原稿"\(speechFields)}]}
                """
            }
            guard case .finished(let text, let charge) = try await api.poll("cost-test") else {
                XCTFail("Expected a finished transcription")
                return
            }
            XCTAssertEqual(text, "原稿")
            XCTAssertEqual(charge.micros, expectedMicros, speechFields)
        }
    }
}

private final class StubHTTP: URLProtocol {
    static var stub: ((URLRequest) throws -> String)?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        do {
            guard let stub = Self.stub, let url = request.url,
                  let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
                                                 headerFields: ["Content-Type": "application/json"]) else {
                throw URLError(.badServerResponse)
            }
            let body = try stub(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(body.utf8))
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}
