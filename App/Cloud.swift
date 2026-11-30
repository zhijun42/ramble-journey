import BackgroundTasks
import Foundation
import Security
import UIKit

enum DashScopeCredential {
    private static let query: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "Ramble Journey",
        kSecAttrAccount as String: "dashscope-api-key"
    ]

    static func load() -> String {
        var request = query
        request[kSecReturnData as String] = true
        var result: CFTypeRef?
        SecItemCopyMatching(request as CFDictionary, &result)
        return (result as? Data).flatMap { String(data: $0, encoding: .utf8) } ?? ""
    }

    static func save(_ input: String) throws {
        let key = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if key.isEmpty {
            let status = SecItemDelete(query as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else { throw CloudSettingError.keychain }
            return
        }
        guard !key.contains(where: \.isWhitespace) else { throw CloudSettingError.invalidKey }
        let data = Data(key.utf8)
        var status = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            var item = query
            item[kSecValueData as String] = data
            item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            status = SecItemAdd(item as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw CloudSettingError.keychain }
    }
}

enum CloudSettingError: LocalizedError {
    case invalidKey, keychain

    var errorDescription: String? {
        switch self {
        case .invalidKey: "请在设置中填写北京地域的百炼 API Key。"
        case .keychain: "无法将百炼 API Key 写入钥匙串。"
        }
    }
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
