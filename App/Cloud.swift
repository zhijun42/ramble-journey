import Foundation
import Security
import UIKit

struct CloudConnection {
    var address: String
    var token: String

    private static let key: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "Ramble Journey",
        kSecAttrAccount as String: "server-access"
    ]

    static func load() -> CloudConnection {
        var request = key
        request[kSecReturnData as String] = true
        var result: CFTypeRef?
        SecItemCopyMatching(request as CFDictionary, &result)
        let token = (result as? Data).flatMap { String(data: $0, encoding: .utf8) } ?? ""
        return CloudConnection(address: UserDefaults.standard.string(forKey: "serverAddress") ?? "", token: token)
    }

    var origin: URL? {
        guard let parts = URLComponents(string: address.trimmingCharacters(in: .whitespacesAndNewlines)),
              parts.scheme == "https", parts.host != nil, parts.user == nil, parts.password == nil,
              parts.query == nil, parts.fragment == nil,
              parts.path.isEmpty || parts.path == "/" else { return nil }
        return parts.url
    }

    func save() throws {
        if address.isEmpty && token.isEmpty {
            let status = SecItemDelete(Self.key as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else { throw CloudError.keychain }
            UserDefaults.standard.removeObject(forKey: "serverAddress")
            return
        }
        guard let origin, !token.isEmpty, !token.contains(where: \.isWhitespace) else { throw CloudError.configuration }
        let data = Data(token.utf8)
        var status = SecItemUpdate(Self.key as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            var item = Self.key
            item[kSecValueData as String] = data
            item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            status = SecItemAdd(item as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw CloudError.keychain }
        UserDefaults.standard.set(origin.absoluteString, forKey: "serverAddress")
    }

    func request(record: UUID, run: UUID) throws -> URLRequest {
        guard let origin, !token.isEmpty else { throw CloudError.configuration }
        let path = "v1/recordings/\(record.uuidString.lowercased())/runs/\(run.uuidString.lowercased())"
        var request = URLRequest(url: origin.appending(path: path))
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        return request
    }
}

enum CloudError: LocalizedError {
    case configuration, keychain, settingsTooLarge, response(Int)

    var errorDescription: String? {
        switch self {
        case .configuration: "请输入 HTTPS 服务地址和访问令牌。"
        case .keychain: "无法保存服务访问令牌。"
        case .settingsTooLarge: "Prompt 和词表合计过长，请缩短到 12 KB 以内。"
        case .response(let status):
            switch status {
            case 401: "服务访问令牌无效。"
            case 409: "请先完成原稿转写，并填写精修 Prompt。"
            case 413: "音频文件超出上传大小限制。"
            default: "服务返回 HTTP \(status)。"
            }
        }
    }
}

final class CloudTransfers: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    static let shared = CloudTransfers()
    static let identifier = "org.ramblejourney.background-upload"

    @MainActor var completion: (() -> Void)?
    @MainActor var onTransfer: ((UUID, UUID, String?) -> Void)?

    lazy var session: URLSession = {
        let options = URLSessionConfiguration.background(withIdentifier: Self.identifier)
        options.isDiscretionary = false
        options.sessionSendsLaunchEvents = true
        options.timeoutIntervalForResource = 24 * 60 * 60
        return URLSession(configuration: options, delegate: self, delegateQueue: nil)
    }()

    @MainActor
    func upload(record: UUID, run: ProcessingRun, file: URL) throws {
        var request = try CloudConnection.load().request(record: record, run: run.id)
        let encoded = try JSONEncoder().encode(run.settings)
        let header = encoded.base64EncodedString()
        guard encoded.count <= 12_000, header.count <= 16_000 else { throw CloudError.settingsTooLarge }
        request.httpMethod = "PUT"
        request.setValue(header, forHTTPHeaderField: "X-Ramble-Settings")
        request.setValue(run.refineOnly ? "application/json" : "audio/mp4", forHTTPHeaderField: "Content-Type")
        if let bytes = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize {
            request.setValue(String(bytes), forHTTPHeaderField: "Content-Length")
        }
        let task = session.uploadTask(with: request, fromFile: file)
        task.taskDescription = record.uuidString + "/" + run.id.uuidString
        task.resume()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let path = task.originalRequest?.url?.pathComponents ?? []
        guard path.count >= 3, let record = UUID(uuidString: path[path.count - 3]),
              let run = UUID(uuidString: path[path.count - 1]) else { return }
        let status = (task.response as? HTTPURLResponse)?.statusCode ?? 0
        let failure = error?.localizedDescription ?? ((200..<300).contains(status) ? nil : CloudError.response(status).errorDescription)
        Task { @MainActor in self.onTransfer?(record, run, failure) }
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        Task { @MainActor in
            completion?()
            completion = nil
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

final class RambleDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, handleEventsForBackgroundURLSession identifier: String,
                     completionHandler: @escaping () -> Void) {
        guard identifier == CloudTransfers.identifier else {
            completionHandler()
            return
        }
        _ = RecordingLibrary.shared
        CloudTransfers.shared.completion = completionHandler
        _ = CloudTransfers.shared.session
    }
}
