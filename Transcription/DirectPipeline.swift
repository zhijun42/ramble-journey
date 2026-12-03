import Foundation

struct DirectPipeline {
    let service: any TranscriptionProvider
    var waitForASR: @Sendable () async throws -> Void = { try await Task.sleep(for: .seconds(12)) }
    var currentPrompt: (@MainActor () -> String)?

    @MainActor
    func process(audio: URL, raw: String?, run: ProcessingRun,
                 save: (ProcessingRun, String?, String?) throws -> Void) async throws {
        var run = run
        var checkpoint = run.checkpoint ?? TranscriptionCheckpoint()
        var transcript = raw
        var refined: String?

        func persist(_ stage: Stage) throws {
            run.status = stage
            run.error = nil
            run.checkpoint = checkpoint
            try save(run, transcript, refined)
        }

        guard checkpoint.paidRequest == nil else { throw DashScopeError.uncertainRequest }
        try Task.checkCancellation()

        if transcript == nil, !run.refineOnly {
            if checkpoint.taskID == nil {
                if (checkpoint.upload?.validUntil.timeIntervalSinceNow ?? 0) <= 60 {
                    try persist(.uploading)
                    checkpoint.upload = try await service.upload(audio)
                    try persist(.uploading)
                }
                guard let upload = checkpoint.upload else { throw DashScopeError.invalidResponse }
                try Task.checkCancellation()
                checkpoint.paidRequest = .transcription
                try persist(.queued)
                do {
                    checkpoint.taskID = try await service.submit(upload)
                } catch {
                    if (error as? DashScopeError)?.definitivelyRejected == true {
                        checkpoint.paidRequest = nil
                        try persist(.queued)
                    }
                    throw error
                }
                checkpoint.paidRequest = nil
            }

            try persist(.transcribing)
            guard let taskID = checkpoint.taskID else { throw DashScopeError.invalidResponse }
            for _ in 0..<120 {
                try Task.checkCancellation()
                let status: TranscriptionPoll
                do {
                    status = try await service.poll(taskID)
                } catch let error as DashScopeError {
                    if case .taskFailed = error {
                        run.charges.append(Charge(model: DashScope.asrModel, micros: nil))
                        try persist(.failed)
                    }
                    throw error
                }
                if case .finished(let text, let charge) = status {
                    run.charges.append(charge)
                    guard !text.isEmpty else {
                        try persist(.failed)
                        throw DashScopeError.noSpeech
                    }
                    transcript = text
                    try persist(.transcribing)
                    break
                }
                try await waitForASR()
            }
        }

        guard let transcript else {
            if run.refineOnly { throw DashScopeError.noSpeech }
            throw WorkflowError.stillTranscribing
        }
        let chunks = Self.split(transcript)
        for index in chunks.indices.dropFirst(checkpoint.editedChunks.count) {
            try Task.checkCancellation()
            if let currentPrompt { run.settings.prompt = currentPrompt() }
            guard !run.settings.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                try persist(.ready)
                return
            }
            let previous = index > 0 ? String(chunks[index - 1].suffix(160)) : nil
            let following = index + 1 < chunks.count ? String(chunks[index + 1].prefix(160)) : nil
            let excerpt = EditingExcerpt(excerpt: chunks[index], previousContext: previous, followingContext: following)
            checkpoint.paidRequest = .editing
            try persist(.refining)
            let result: EditingResult
            do {
                result = try await service.edit(excerpt, settings: run.settings)
            } catch {
                if (error as? DashScopeError)?.definitivelyRejected == true {
                    checkpoint.paidRequest = nil
                    try persist(.refining)
                }
                throw error
            }
            checkpoint.paidRequest = nil
            run.charges.append(result.charge)
            if let text = result.text { checkpoint.editedChunks.append(text) }
            try persist(.refining)
            guard result.text != nil else { throw DashScopeError.incompleteEdit }
        }

        refined = checkpoint.editedChunks.joined(separator: "\n\n")
        try persist(.ready)
    }

    static func split(_ text: String, limit: Int = 2800) -> [String] {
        var remaining = text[...]
        var chunks: [String] = []
        while !remaining.isEmpty {
            let window = remaining.prefix(limit)
            let preferred = window.lastIndex { "。！？.!?\n".contains($0) }
            let end = preferred.flatMap { boundary in
                window.distance(from: window.startIndex, to: boundary) >= limit / 2 ? window.index(after: boundary) : nil
            } ?? window.endIndex
            chunks.append(String(remaining[..<end]))
            remaining = remaining[end...]
        }
        return chunks
    }
}

private enum WorkflowError: LocalizedError {
    case stillTranscribing

    var errorDescription: String? { "百炼仍在转写。可稍后继续查询原任务。" }
}
