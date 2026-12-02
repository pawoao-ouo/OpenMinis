import CryptoKit
import Foundation

// MARK: - [P1-2] 命令审计记录
//
// 只追加，不修改，一条一行 JSON（JSONL）。记的是「谁、在哪个会话、跑了什么、
// 批没批、退出码多少、输出摘要」。
//
// 和 ShellCommandRingBuffer 的分工：那个只留最近 10 条，是给崩溃报告做上下文用的，
// 转一圈就没了；这里是能翻、能导出、能事后对账的账本。
//
// 密钥不进账本：命令和输出摘要都先过 ShellCommandPolicy.redactSecrets。
// 输出只存哈希 + 前 200 字，正文不落地——账本是查「跑过什么」，不是备份输出。
final class ShellAuditLog {

    static let shared = ShellAuditLog()

    enum Decision: String {
        case executed        // 放行并执行了
        case denied          // 规矩拦下，没执行
        case askApproved     // 危险命令，用户点了同意
        case askDenied       // 危险命令，用户拒绝或超时
    }

    private let queue = DispatchQueue(label: "com.openminis.shell.audit", qos: .utility)
    private let lock = NSLock()
    private var cachedURL: URL?
    private var cachedMonth: String?   // [A-14] 缓存必须跟着年月走，跨月不能记旧账

    private init() {}

    // MARK: - 写

    func record(sessionId: String, command: String, decision: Decision,
                exitCode: Int?, output: String? = nil) {
        let safeCommand = ShellCommandPolicy.redactSecrets(command)
        let summary = output.map { text -> String in
            let redacted = ShellCommandPolicy.redactSecrets(text)
            return String(redacted.prefix(200))
        }
        let hash = output.map { text -> String in
            let digest = SHA256.hash(data: Data(text.utf8))
            return digest.map { String(format: "%02x", $0) }.joined().prefix(16).description
        }

        var entry: [String: Any] = [
            "ts": ISO8601DateFormatter().string(from: Date()),
            "session": sessionId,
            "decision": decision.rawValue,
            "command": String(safeCommand.prefix(1000)),
        ]
        if let exitCode { entry["exitCode"] = exitCode }
        if let summary, !summary.isEmpty { entry["outputHead"] = summary }
        if let hash { entry["outputSHA256Prefix"] = hash }

        queue.async { [weak self] in
            guard let self, let url = self.fileURL() else { return }
            guard let data = try? JSONSerialization.data(withJSONObject: entry, options: [.sortedKeys]) else { return }
            let line = data + Data([0x0A])
            if let handle = try? FileHandle(forWritingTo: url) {
                defer { try? handle.close() }
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: line)
            } else {
                try? line.write(to: url, options: .atomic)
            }
        }
    }

    // MARK: - 读

    /// 最近 N 条，给「设置里翻账本」用。返回原始 JSON 行，调用方自己解析。
    func recent(limit: Int = 200) -> [String] {
        guard let url = fileURL(), let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        let lines = text.split(separator: "\n", omittingEmptySubsequences: true)
        return lines.suffix(limit).map(String.init)
    }

    /// 当前月份的账本文件路径（能导出）。
    var currentFilePath: String? { fileURL()?.path }

    // MARK: - 文件

    /// Documents/shell-audit/YYYY-MM.jsonl：按月切，单文件不会无限长。
    private func fileURL() -> URL? {
        lock.lock()
        defer { lock.unlock() }
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        let month = formatter.string(from: Date())
        if let cachedURL, cachedMonth == month { return cachedURL }
        let fm = FileManager.default
        guard let docs = fm.urls(for: .documentDirectory, in: .userDomainMask).first else { return nil }
        let dir = docs.appendingPathComponent("shell-audit", isDirectory: true)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("\(month).jsonl")
        cachedURL = url
        cachedMonth = month
        return url
    }
}