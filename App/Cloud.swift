import BackgroundTasks
import Foundation
import UIKit

enum DashScopeCredential {
    static let missingKeyMessage = "此安装包未包含百炼 API Key，请在 Mac 上配置后重新安装。"

    static let apiKey: String? = {
        guard let url = Bundle.main.url(forResource: "LocalDashScopeKey", withExtension: "txt"),
              let contents = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        let key = contents.trimmingCharacters(in: .whitespacesAndNewlines)
        return key.isEmpty || key.contains(where: \.isWhitespace) ? nil : key
    }()
}

@MainActor
final class TranscriptionSchedule {
    private var handlers: Set<String> = []
    private var scheduled: Set<UUID> = []
    private var work: [UUID: Task<Void, Never>] = [:]

    func start(id: UUID, title: String, process: @escaping @MainActor (BGContinuedProcessingTask?) async -> Bool) {
        guard work[id] == nil, !scheduled.contains(id) else { return }
        guard UIApplication.shared.applicationState != .background else { return }

        if let bundleID = Bundle.main.bundleIdentifier {
            let identifier = bundleID + ".transcribe." + id.uuidString.lowercased()
            if !handlers.contains(identifier) {
                let registered = BGTaskScheduler.shared.register(forTaskWithIdentifier: identifier, using: .main) { [weak self] task in
                    Task { @MainActor in
                        guard let self, let task = task as? BGContinuedProcessingTask else {
                            task.setTaskCompleted(success: false)
                            return
                        }
                        self.scheduled.remove(id)
                        self.launch(id: id, task: task, process: process)
                    }
                }
                if registered { handlers.insert(identifier) }
            }
            if handlers.contains(identifier) {
                let request = BGContinuedProcessingTaskRequest(identifier: identifier, title: title, subtitle: "准备处理录音")
                request.strategy = .fail
                do {
                    try BGTaskScheduler.shared.submit(request)
                    scheduled.insert(id)
                    return
                } catch {
                    // The foreground run can still make progress when the system declines background time.
                }
            }
        }
        launch(id: id, task: nil, process: process)
    }

    private func launch(id: UUID, task: BGContinuedProcessingTask?,
                        process: @escaping @MainActor (BGContinuedProcessingTask?) async -> Bool) {
        guard work[id] == nil else {
            task?.setTaskCompleted(success: false)
            return
        }
        task?.progress.totalUnitCount = 100
        task?.expirationHandler = { [weak self] in
            Task { @MainActor in self?.work[id]?.cancel() }
        }
        work[id] = Task {
            let success = await process(task)
            task?.expirationHandler = nil
            task?.setTaskCompleted(success: success)
            work[id] = nil
        }
    }
}
