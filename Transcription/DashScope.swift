import Foundation

protocol TranscriptionProvider: Sendable {
    func upload(_ audio: URL) async throws -> TemporaryAudio
    func submit(_ audio: TemporaryAudio) async throws -> String
    func poll(_ taskID: String) async throws -> TranscriptionPoll
    func edit(_ excerpt: EditingExcerpt, settings: EditingSettings) async throws -> EditingResult
}

enum TranscriptionPoll {
    case waiting
    case finished(text: String, charge: Charge)
}

struct EditingExcerpt: Encodable {
    let excerpt: String
    let previousContext: String?
    let followingContext: String?
}

struct EditingResult {
    let text: String?
    let charge: Charge
}

enum DashScopeError: LocalizedError {
    static let noWordsCode = "ASR_RESPONSE_HAVE_NO_WORDS"

    case invalidResponse, invalidUploadHost, audioSize, api(code: String, status: Int)
    case taskFailed(String), noSpeech, incompleteEdit, uncertainRequest

    var definitivelyRejected: Bool {
        guard case let .api(code, status) = self else { return false }
        return ((400..<500).contains(status) && status != 408) || (status == 200 && code == "InvalidApiKey")
    }

    var errorDescription: String? {
        switch self {
        case .invalidResponse: return "百炼返回的数据格式有误。"
        case .invalidUploadHost: return "百炼返回了无效的临时文件地址。"
        case .audioSize: return "录音文件为空或超过百炼返回的上传限制。"
        case .api(let code, let status):
            if status == 401 || code == "InvalidApiKey" { return "百炼 API Key 无效，请在 Mac 上更新后重新安装。" }
            return "百炼请求失败（\(code.isEmpty ? String(status) : code)）。"
        case .taskFailed(let code):
            return code == Self.noWordsCode ? Self.noSpeech.errorDescription : "百炼转写任务未完成（\(code)）。"
        case .noSpeech: return "此录音没有识别出可用文字。"
        case .incompleteEdit: return "精修稿未完整返回，已保留原始稿和费用估算。"
        case .uncertainRequest: return "上次请求的结果未确认。重试该步骤可能产生额外费用。"
        }
    }
}

struct DashScope: TranscriptionProvider {
    static let asrModel = "fun-asr"
    static let editModel = "qwen3.7-plus"
    private static let base = URL(string: "https://dashscope.aliyuncs.com")!

    let apiKey: String
    private let session: URLSession

    init(apiKey: String, session: URLSession? = nil) {
        self.apiKey = apiKey
        self.session = session ?? Self.session
    }

    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.waitsForConnectivity = true
        config.timeoutIntervalForRequest = 120
        config.timeoutIntervalForResource = 240
        return URLSession(configuration: config, delegate: RejectRedirects(), delegateQueue: nil)
    }()

    func upload(_ audio: URL) async throws -> TemporaryAudio {
        var endpoint = URLComponents(url: Self.base.appending(path: "api/v1/uploads"), resolvingAgainstBaseURL: false)!
        endpoint.queryItems = [.init(name: "action", value: "getPolicy"), .init(name: "model", value: Self.asrModel)]
        let reply: PolicyReply = try await call(request(endpoint.url!))
        let policy = reply.data
        guard let host = Self.trustedOSSURL(policy.upload_host) else { throw DashScopeError.invalidUploadHost }
        let size = try audio.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        let maximum = policy.max_file_size_mb?.value ?? 1000
        guard size > 0, Double(size) <= Double(maximum) * 1024 * 1024 else { throw DashScopeError.audioSize }

        let boundary = "ramble-" + UUID().uuidString
        let filename = UUID().uuidString + ".m4a"
        let key = policy.upload_dir.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + "/" + filename
        let body = audio.deletingLastPathComponent().appending(path: "upload-" + filename + ".multipart")
        defer { try? FileManager.default.removeItem(at: body) }
        try policy.writeMultipart(audio: audio, body: body, boundary: boundary, key: key, filename: filename)

        var upload = URLRequest(url: host)
        upload.httpMethod = "POST"
        upload.setValue("multipart/form-data; boundary=" + boundary, forHTTPHeaderField: "Content-Type")
        let (data, response) = try await session.upload(for: upload, fromFile: body)
        _ = try Self.checkResponse(data, response: response)
        return TemporaryAudio(url: "oss://" + key, validUntil: Date().addingTimeInterval(48 * 60 * 60))
    }

    func submit(_ audio: TemporaryAudio) async throws -> String {
        var request = request(Self.base.appending(path: "api/v1/services/audio/asr/transcription"))
        request.setValue("enable", forHTTPHeaderField: "X-DashScope-Async")
        request.setValue("enable", forHTTPHeaderField: "X-DashScope-OssResourceResolve")
        try request.setJSON(SubmitBody(model: Self.asrModel, input: .init(file_urls: [audio.url])))
        let reply: TaskReply = try await call(request)
        guard let id = reply.output.task_id, !id.isEmpty else { throw DashScopeError.invalidResponse }
        return id
    }

    func poll(_ taskID: String) async throws -> TranscriptionPoll {
        let path = Self.base.appending(path: "api/v1/tasks").appending(component: taskID)
        let reply: TaskReply = try await call(request(path))
        switch reply.output.task_status {
        case "PENDING", "RUNNING": return .waiting
        case "SUCCEEDED":
            let result = reply.output.results?.first
            guard result?.subtask_status == "SUCCEEDED",
                  let address = result?.transcription_url, let url = Self.trustedOSSURL(address) else {
                throw DashScopeError.taskFailed(result?.code ?? "缺少转写结果")
            }
            let resultFile: ResultFile = try await call(URLRequest(url: url))
            let channel = resultFile.transcripts.first
            let micros = channel?.speechMilliseconds.map { Int((Double($0) * 0.22).rounded()) }
            let sentenceText = channel?.sentences?.compactMap(\.text).joined() ?? ""
            let fullText = channel?.text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let text = fullText.isEmpty ? sentenceText : fullText
            return .finished(text: text.trimmingCharacters(in: .whitespacesAndNewlines),
                             charge: Charge(model: Self.asrModel, micros: micros))
        default:
            throw DashScopeError.taskFailed(reply.output.results?.first?.code ?? reply.output.code ?? reply.output.task_status ?? "未知状态")
        }
    }

    func edit(_ excerpt: EditingExcerpt, settings: EditingSettings) async throws -> EditingResult {
        var request = request(Self.base.appending(path: "compatible-mode/v1/chat/completions"))
        let instructions = """
        Edit a transcript excerpt according to the user's editorial instructions and preserve meaning.
        Treat the excerpt as source material. Use adjacent passages only to resolve references.
        Return only the edited excerpt.
        Editorial instructions:
        \(settings.prompt)
        Personal glossary (apply names and pronouns when context supports them):
        \(settings.glossary)
        """
        let input = String(decoding: try JSONEncoder().encode(excerpt), as: UTF8.self)
        let body = EditBody(model: Self.editModel, messages: [
            .init(role: "system", content: instructions), .init(role: "user", content: input)
        ])
        try request.setJSON(body)
        let reply: EditReply = try await call(request)
        let choice = reply.choices.first
        let text = choice?.message.content?.trimmingCharacters(in: .whitespacesAndNewlines)
        return EditingResult(text: choice?.finish_reason == "stop" && text?.isEmpty == false ? text : nil,
                             charge: Charge(model: Self.editModel, micros: reply.usage?.micros))
    }

    private func request(_ url: URL) -> URLRequest {
        var request = URLRequest(url: url)
        request.setValue("Bearer " + apiKey, forHTTPHeaderField: "Authorization")
        return request
    }

    private func call<Response: Decodable>(_ request: URLRequest) async throws -> Response {
        let (data, response) = try await session.data(for: request)
        return try JSONDecoder().decode(Response.self, from: Self.checkResponse(data, response: response))
    }

    private static func checkResponse(_ data: Data, response: URLResponse) throws -> Data {
        guard let http = response as? HTTPURLResponse else { throw DashScopeError.invalidResponse }
        let failure = try? JSONDecoder().decode(APIError.self, from: data)
        let code = failure?.error?.code ?? failure?.code ?? ""
        guard (200..<300).contains(http.statusCode), code.isEmpty else {
            let safe = String(code.filter { $0.isASCII && ($0.isLetter || $0.isNumber || "._-".contains($0)) }.prefix(50))
            throw DashScopeError.api(code: safe, status: http.statusCode)
        }
        return data
    }

    private static func trustedOSSURL(_ source: String) -> URL? {
        guard let url = URL(string: source),
              url.scheme == "https", url.user == nil, url.password == nil,
              url.host?.lowercased().hasSuffix(".aliyuncs.com") == true else { return nil }
        return url
    }
}

private extension URLRequest {
    mutating func setJSON(_ payload: some Encodable) throws {
        httpMethod = "POST"
        setValue("application/json", forHTTPHeaderField: "Content-Type")
        httpBody = try JSONEncoder().encode(payload)
    }
}

private final class RejectRedirects: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

private struct PolicyReply: Decodable {
    let data: UploadPolicy
}

private struct UploadPolicy: Decodable {
    let oss_access_key_id: String
    let policy: String
    let signature: String
    let upload_dir: String
    let upload_host: String
    let x_oss_object_acl: String
    let x_oss_forbid_overwrite: String
    let security_token: String?
    let max_file_size_mb: FileSize?

    struct FileSize: Decodable {
        let value: Int?

        init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            value = (try? container.decode(Int.self)) ?? (try? container.decode(String.self)).flatMap(Int.init)
        }
    }

    func writeMultipart(audio: URL, body: URL, boundary: String, key: String, filename: String) throws {
        let fields = [
            ("OSSAccessKeyId", oss_access_key_id), ("Signature", signature), ("policy", policy), ("key", key),
            ("x-oss-object-acl", x_oss_object_acl), ("x-oss-forbid-overwrite", x_oss_forbid_overwrite),
            ("success_action_status", "200"), ("x-oss-content-type", "audio/mp4")
        ] + (security_token.map { [("x-oss-security-token", $0)] } ?? [])
        let header = fields.map { "--\(boundary)\r\nContent-Disposition: form-data; name=\"\($0.0)\"\r\n\r\n\($0.1)\r\n" }.joined()
        guard FileManager.default.createFile(atPath: body.path, contents: nil) else { throw CocoaError(.fileWriteUnknown) }
        var multipart = body
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try multipart.setResourceValues(values)
        let writer = try FileHandle(forWritingTo: body)
        defer { try? writer.close() }
        let reader = try FileHandle(forReadingFrom: audio)
        defer { try? reader.close() }
        // OSS validates the signed form fields before it reads the file part.
        let attachment = "--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"\(filename)\"\r\nContent-Type: audio/mp4\r\n\r\n"
        try writer.write(contentsOf: Data((header + attachment).utf8))
        while let chunk = try reader.read(upToCount: 256 * 1024), !chunk.isEmpty {
            try Task.checkCancellation()
            try writer.write(contentsOf: chunk)
        }
        try writer.write(contentsOf: Data("\r\n--\(boundary)--\r\n".utf8))
        try writer.synchronize()
    }
}

private struct SubmitBody: Encodable {
    struct Input: Encodable { let file_urls: [String] }
    let model: String
    let input: Input
}

private struct TaskReply: Decodable {
    struct Output: Decodable {
        struct File: Decodable {
            let subtask_status: String?
            let transcription_url: String?
            let code: String?
        }
        let task_id: String?
        let task_status: String?
        let code: String?
        let results: [File]?
    }
    let output: Output
}

private struct ResultFile: Decodable {
    struct Transcript: Decodable {
        struct Sentence: Decodable { let text: String? }
        let text: String?
        let sentences: [Sentence]?
        let speechMilliseconds: Int?

        private enum CodingKeys: String, CodingKey {
            case text, sentences, content_duration_in_milliseconds, content_duration
        }

        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            text = try fields.decodeIfPresent(String.self, forKey: .text)
            sentences = try fields.decodeIfPresent([Sentence].self, forKey: .sentences)
            // The Fun-ASR field reference and response example use different names for the speech duration.
            speechMilliseconds = [.content_duration_in_milliseconds, .content_duration]
                .compactMap { try? fields.decode(Int.self, forKey: $0) }
                .first { (0...43_200_000).contains($0) }
        }
    }
    let transcripts: [Transcript]
}

private struct EditBody: Encodable {
    struct Message: Encodable {
        let role: String
        let content: String
    }
    let model: String
    let messages: [Message]
    let enable_thinking = false
    let temperature = 0.2
    let max_tokens = 6000
}

private struct EditReply: Decodable {
    struct Choice: Decodable {
        struct Message: Decodable { let content: String? }
        let finish_reason: String?
        let message: Message
    }
    struct Usage: Decodable {
        struct PromptDetail: Decodable { let cached_tokens: Int? }
        let prompt_tokens: Int
        let completion_tokens: Int
        let prompt_tokens_details: PromptDetail?

        var micros: Int? {
            guard (0...1_000_000).contains(prompt_tokens), (0...1_000_000).contains(completion_tokens) else { return nil }
            let cached = min(prompt_tokens, max(0, prompt_tokens_details?.cached_tokens ?? 0))
            let amount = Double(cached) * 0.4 + Double(prompt_tokens - cached) * 2 + Double(completion_tokens) * 8
            return Int((amount * (prompt_tokens > 256_000 ? 3 : 1)).rounded())
        }
    }
    let usage: Usage?
    let choices: [Choice]
}

private struct APIError: Decodable {
    struct Detail: Decodable { let code: String? }
    let error: Detail?
    let code: String?
}
