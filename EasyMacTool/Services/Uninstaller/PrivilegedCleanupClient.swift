import Foundation
import ServiceManagement

nonisolated enum PrivilegedCleanupWire {
    static let protocolVersion = 1
    static let machServiceName = "com.easy.EasyMacTool.PrivilegedCleanup"
    static let daemonPlistName = "com.easy.EasyMacTool.PrivilegedHelper.plist"
    // The helper rejects every XPC client whose code-signing identity does not
    // match the main application AND carry the team's Developer ID leaf
    // certificate (subject.OU = P6CRPNUN2U), matching the SMPrivilegedExecutables
    // requirement in the launchd plist. Anchoring the certificate closes the
    // gap where any local process with an ad-hoc signature declaring the same
    // identifier could connect to the root daemon. Path and identity checks
    // remain as a second, independent authorization boundary.
    static let clientCodeSigningRequirement = "identifier \"com.easy.EasyMacTool\" and certificate leaf[subject.OU] = P6CRPNUN2U"

    struct Identity: Codable, Equatable, Sendable {
        let device: UInt64
        let inode: UInt64
        let fileType: UInt16
    }

    struct Item: Codable, Sendable {
        let path: String
        let identity: Identity
        let kind: String
    }

    struct LaunchItem: Codable, Sendable {
        let item: Item
        let label: String
        let launchKind: String
    }

    struct Request: Codable, Sendable {
        let version: Int
        let appPath: String
        let bundleID: String
        let bundleIDs: [String]
        let uid: UInt32
        let items: [Item]
        let launchItems: [LaunchItem]
    }

    struct ItemResult: Codable, Sendable {
        let path: String
        let removed: Bool
        let bytes: Int64
        let error: String?
    }

    struct Response: Codable, Sendable {
        let version: Int
        let results: [ItemResult]
        let launchErrors: [String]
        let fatalError: String?
    }
}

@objc private protocol PrivilegedCleanupService {
    nonisolated func perform(_ request: Data, withReply reply: @escaping (Data) -> Void)
}

nonisolated enum PrivilegedCleanupClient {
    /// P1-37(1): helper 回复超时（秒）。原先 withCheckedThrowingContinuation
    /// 无限期等待——helper 无响应（daemon 卡死/挂起）时卸载 UI 永久卡死。
    /// 超时后以错误恢复 continuation，UI 恢复可交互并提示失败原因。
    private static let replyTimeout: TimeInterval = 60

    static func perform(_ request: PrivilegedCleanupWire.Request) async -> PrivilegedCleanupWire.Response {
        do {
            let connection = try await connect()
            defer { connection.invalidate() }
            let data = try JSONEncoder().encode(request)
            return try await withCheckedThrowingContinuation { continuation in
                // P1-37(1): 回复 / 连接错误 / 超时 / proxy 获取失败四条路径
                // 均可能触发 resume，用原子占位保证恰好一次（防 continuation
                // 双 resume 崩溃）。
                let resumeGuard = ResumeOnce()
                let timeoutSource = DispatchSource.makeTimerSource(
                    queue: DispatchQueue.global(qos: .utility)
                )
                timeoutSource.schedule(deadline: .now() + replyTimeout)
                timeoutSource.setEventHandler {
                    if resumeGuard.tryResume() {
                        timeoutSource.cancel()
                        continuation.resume(throwing: PrivilegedCleanupClientError.helperTimeout)
                    }
                }
                timeoutSource.resume()

                let proxy = connection.remoteObjectProxyWithErrorHandler { error in
                    if resumeGuard.tryResume() {
                        timeoutSource.cancel()
                        continuation.resume(throwing: error)
                    }
                } as? PrivilegedCleanupService
                guard let proxy else {
                    if resumeGuard.tryResume() {
                        timeoutSource.cancel()
                        continuation.resume(throwing: PrivilegedCleanupClientError.proxyUnavailable)
                    }
                    return
                }
                proxy.perform(data) { responseData in
                    do {
                        let response = try JSONDecoder().decode(
                            PrivilegedCleanupWire.Response.self,
                            from: responseData
                        )
                        if resumeGuard.tryResume() {
                            timeoutSource.cancel()
                            continuation.resume(returning: response)
                        }
                    } catch {
                        if resumeGuard.tryResume() {
                            timeoutSource.cancel()
                            continuation.resume(throwing: error)
                        }
                    }
                }
            }
        } catch {
            return PrivilegedCleanupWire.Response(
                version: PrivilegedCleanupWire.protocolVersion,
                results: request.items.map {
                    .init(path: $0.path,
                          removed: false,
                          bytes: 0,
                          error: "管理员清理 helper 不可用：\(error.localizedDescription)")
                },
                launchErrors: [],
                fatalError: error.localizedDescription
            )
        }
    }

    private static func connect() async throws -> NSXPCConnection {
        let service = SMAppService.daemon(plistName: PrivilegedCleanupWire.daemonPlistName)
        do {
            try service.register()
        } catch {
            // A previously approved daemon can already be registered. The
            // XPC connection below provides the definitive availability check.
        }
        let connection = NSXPCConnection(
            machServiceName: PrivilegedCleanupWire.machServiceName,
            options: .privileged
        )
        connection.remoteObjectInterface = NSXPCInterface(with: PrivilegedCleanupService.self)
        connection.resume()
        return connection
    }
}

/// P1-37(1): continuation 恰好一次 resume 的原子占位（回复/错误/超时
/// 多路径竞争时防 CheckedContinuation 双 resume 崩溃）。
/// nonisolated: NSLock 实现线程安全，需在 XPC 回调/超时等非隔离上下文调用。
nonisolated private final class ResumeOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var resumed = false

    /// 首次调用返回 true（调用方获得 resume 权），其后恒 false。
    func tryResume() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if resumed { return false }
        resumed = true
        return true
    }
}

private enum PrivilegedCleanupClientError: LocalizedError {
    case helperTimeout
    case proxyUnavailable

    var errorDescription: String? {
        switch self {
        case .helperTimeout:
            return "管理员清理 helper 无响应（已等待 60 秒）"
        case .proxyUnavailable:
            return "无法连接管理员清理 helper"
        }
    }
}
