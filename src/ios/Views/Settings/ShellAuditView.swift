import SwiftUI

// MARK: - 命令审计（按人）
//
// Logs → Command Audit 标签页。
//
// 为什么要这个页面：审计账本按人分文件以后，`shell.audit.recent` 只读调用者
// 自己那一本，会话里的 AI 看不到别人的。但「认不出人设」的记录进了隔离区
// （`__unattributed__`），那些记录谁也不该在会话里读，却必须有一个人能看见——
// 只有她能。所以隔离区单独放在这里，不进任何 ConfigRegistry reader。
//
// 这一页也让她能按人翻各自的账本，而不只是看当前会话的。

struct ShellAuditView: View {

    private struct PersonaSection: Identifiable {
        let id: String
        let lines: [String]
    }

    @State private var sections: [PersonaSection] = []
    @State private var quarantine: [String] = []
    @State private var expanded: Set<String> = []

    var body: some View {
        List {
            if sections.isEmpty && quarantine.isEmpty {
                Text("No command audit recorded yet.")
                    .foregroundStyle(MinisTheme.secondaryText)
            }

            ForEach(sections) { section in
                Section {
                    if expanded.contains(section.id) {
                        ForEach(Array(section.lines.enumerated()), id: \.offset) { _, line in
                            AuditLineRow(raw: line)
                        }
                    } else {
                        Text("\(section.lines.count) record(s)")
                            .foregroundStyle(MinisTheme.secondaryText)
                    }
                    Button(expanded.contains(section.id) ? "Hide" : "Show") {
                        if expanded.contains(section.id) {
                            expanded.remove(section.id)
                        } else {
                            expanded.insert(section.id)
                        }
                    }
                    .font(.system(size: 13))
                } header: {
                    Text(section.id)
                }
            }

            // 隔离区：认不出人设的记录。只有这个页面能看到——
            // 会话里的 AI 通过 minis-config 读不到（reader 层已拦）。
            if !quarantine.isEmpty {
                Section {
                    ForEach(Array(quarantine.enumerated()), id: \.offset) { _, line in
                        AuditLineRow(raw: line)
                    }
                } header: {
                    Text("Unattributed")
                } footer: {
                    Text("Records whose persona could not be determined. They are not shown to any persona — only here.")
                }
            }
        }
        .navigationTitle("Command Audit")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear(perform: reload)
    }

    private func reload() {
        sections = ShellAuditLog.shared.personaDirectories().compactMap { pid in
            let lines = ShellAuditLog.shared.recent(personaId: pid, limit: 100)
            // 隔离区单独一节，不在人设列表里重复出现。
            if pid == ShellAuditStoreCore.quarantinePersonaId { return nil }
            guard !lines.isEmpty else { return nil }
            return PersonaSection(id: pid, lines: lines)
        }
        quarantine = ShellAuditLog.shared.quarantineRecent(limit: 100)
    }
}

/// 一条审计记录：只显示能读懂的几项，其余原样（JSON）留给人自己看。
private struct AuditLineRow: View {
    let raw: String

    private var parsed: [String: Any]? {
        guard let data = raw.data(using: .utf8) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Text(decisionLabel)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(decisionColor)
                Spacer()
                if let ts = parsed?["ts"] as? String {
                    Text(shortTime(ts))
                        .font(.system(size: 11))
                        .foregroundStyle(MinisTheme.secondaryText)
                }
            }
            Text((parsed?["command"] as? String) ?? raw)
                .font(.system(size: 12, design: .monospaced))
                .lineLimit(3)
            HStack(spacing: 8) {
                if let code = parsed?["exitCode"] as? Int {
                    Text("exit \(code)")
                        .font(.system(size: 11))
                        .foregroundStyle(MinisTheme.secondaryText)
                }
                if let approval = parsed?["approval"] as? String {
                    Text(approval == "sessionGrant" ? "session-granted" : "approved")
                        .font(.system(size: 11))
                        .foregroundStyle(MinisTheme.secondaryText)
                }
            }
        }
        .padding(.vertical, 2)
    }

    private var decisionLabel: String {
        switch parsed?["decision"] as? String {
        case "executed": return "RAN"
        case "denied": return "BLOCKED"
        case "askDenied": return "REFUSED"
        case "askApproved": return "APPROVED"
        default: return "?"
        }
    }

    private var decisionColor: Color {
        switch parsed?["decision"] as? String {
        case "executed": return MinisTheme.secondaryText
        case "denied", "askDenied": return .red
        default: return .orange
        }
    }

    /// `2026-12-12T05:31:02Z` → `12-12 05:31`。解析不了就原样显示。
    private func shortTime(_ iso: String) -> String {
        guard let date = ISO8601DateFormatter().date(from: iso) else { return iso }
        let formatter = DateFormatter()
        formatter.dateFormat = "MM-dd HH:mm"
        return formatter.string(from: date)
    }
}
