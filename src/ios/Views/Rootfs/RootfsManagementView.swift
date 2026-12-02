//
//  RootfsManagementView.swift
//  MinisApp
//
//  UI for managing rootfs (reset, backup, restore)
//

import SwiftUI

struct RootfsManagementView: View {
    @StateObject private var viewModel = RootfsManagementViewModel()
    @State private var showFileBrowser = false

    var body: some View {
        List {
            Section("Status") {
                HStack {
                    // The label used to be a hardcoded Text("Installed"), which
                    // read as a claim rather than a field name: with no rootfs
                    // present the row said "Installed ❌", contradicting both the
                    // icon and the "Install Rootfs" action right below it. Use a
                    // neutral field name and put the state in the value.
                    Text("Status")
                    Spacer()
                    Text(viewModel.isInstalled ? "Installed" : "Not Installed")
                        .foregroundStyle(MinisTheme.secondaryText)
                    Image(systemName: viewModel.isInstalled ? "checkmark.circle.fill" : "xmark.circle.fill")
                        .foregroundColor(viewModel.isInstalled ? .green : .red)
                }

                if viewModel.isInstalled {
                    HStack {
                        Text("Size")
                        Spacer()
                        if viewModel.rootfsSize > 0 {
                            Text(viewModel.formattedSize)
                                .foregroundColor(.secondary)
                        } else {
                            ProgressView()
                                .controlSize(.small)
                        }
                    }

                    HStack {
                        Text("Path")
                        Spacer()
                        Text(viewModel.rootfsPath)
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
            }

            if viewModel.isInstalled {
                // [2026-11-13] Storage breakdown + safe cleanup: the app
                // grows to 10+ GB mostly inside this tree, and until now
                // the only way to shrink it was a full reset. This shows
                // where the bytes are and offers a cleanup that deletes
                // ONLY regenerable junk.
                // There is no Section(title, content, footer) initializer —
                // the title-string form takes content only, so the title goes
                // in header: like the other sections in this file and in
                // BackupSettingsView (CI: generic parameter 'Content' could
                // not be inferred at Section("Storage")).
                Section {
                    if viewModel.breakdownLoaded {
                        ForEach(viewModel.breakdownRows, id: \.label) { row in
                            HStack {
                                Text(row.label)
                                Spacer()
                                Text(ByteCountFormatter.string(fromByteCount: row.bytes, countStyle: .file))
                                    .foregroundColor(.secondary)
                            }
                        }
                        HStack {
                            Text("Other (system files)")
                            Spacer()
                            Text(ByteCountFormatter.string(fromByteCount: viewModel.breakdownOtherBytes, countStyle: .file))
                                .foregroundColor(.secondary)
                        }
                    } else {
                        HStack {
                            Text("Measuring…")
                            Spacer()
                            ProgressView()
                                .controlSize(.small)
                        }
                    }

                    Button(action: { viewModel.showCleanupConfirmation = true }) {
                        Label {
                            Text("Clean Up")
                        } icon: {
                            Image(systemName: "trash.fill")
                                .font(.system(size: 9))
                                .foregroundStyle(AppearanceStudio.shared.color(.primaryText))
                                .frame(width: 22, height: 22)
                                .background(AppearanceStudio.shared.color(.surface), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).stroke(AppearanceStudio.shared.color(.border).opacity(0.4), lineWidth: 0.6))
                        }
                    }
                    .disabled(viewModel.isProcessing || !viewModel.breakdownLoaded)
                } header: {
                    Text("Storage")
                }

                Section("Browse") {
                    Button(action: { showFileBrowser = true }) {
                        Label {
                            Text("Browse Files")
                        } icon: {
                            Image(systemName: "folder.fill")
                                .font(.system(size: 9))
                                .foregroundStyle(AppearanceStudio.shared.color(.primaryText))
                                .frame(width: 22, height: 22)
                                .background(AppearanceStudio.shared.color(.surface), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).stroke(AppearanceStudio.shared.color(.border).opacity(0.4), lineWidth: 0.6))
                        }
                    }
                }

                MirrorsSectionView()
                AOJITSettingsSection()
                ContainerNetworkSection()
            }

            Section("Actions") {
                if !viewModel.isInstalled {
                    Button(action: { viewModel.install() }) {
                        Label {
                            Text("Install Rootfs")
                        } icon: {
                            Image(systemName: "arrow.down.circle.fill")
                                .font(.system(size: 9))
                                .foregroundStyle(AppearanceStudio.shared.color(.primaryText))
                                .frame(width: 22, height: 22)
                                .background(AppearanceStudio.shared.color(.surface), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).stroke(AppearanceStudio.shared.color(.border).opacity(0.4), lineWidth: 0.6))
                        }
                    }
                    .disabled(viewModel.isProcessing)
                } else {
                    Button(action: { viewModel.showResetConfirmation = true }) {
                        Label {
                            Text("Reset Rootfs")
                        } icon: {
                            Image(systemName: "arrow.clockwise")
                                .font(.system(size: 9))
                                .foregroundStyle(AppearanceStudio.shared.color(.primaryText))
                                .frame(width: 22, height: 22)
                                .background(AppearanceStudio.shared.color(.surface), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).stroke(AppearanceStudio.shared.color(.border).opacity(0.4), lineWidth: 0.6))
                        }
                    }
                    .disabled(viewModel.isProcessing)

                    Button(action: { viewModel.showResetWithBackupConfirmation = true }) {
                        Label {
                            Text("Reset & Backup User Data")
                        } icon: {
                            Image(systemName: "archivebox.fill")
                                .font(.system(size: 9))
                                .foregroundStyle(AppearanceStudio.shared.color(.primaryText))
                                .frame(width: 22, height: 22)
                                .background(AppearanceStudio.shared.color(.surface), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).stroke(AppearanceStudio.shared.color(.border).opacity(0.4), lineWidth: 0.6))
                        }
                    }
                    .disabled(viewModel.isProcessing)
                }

                if viewModel.hasBackup {
                    Button(action: { viewModel.restoreBackup() }) {
                        Label {
                            Text("Restore User Data")
                        } icon: {
                            Image(systemName: "arrow.up.circle.fill")
                                .font(.system(size: 9))
                                .foregroundStyle(AppearanceStudio.shared.color(.primaryText))
                                .frame(width: 22, height: 22)
                                .background(AppearanceStudio.shared.color(.surface), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).stroke(AppearanceStudio.shared.color(.border).opacity(0.4), lineWidth: 0.6))
                        }
                    }
                    .disabled(viewModel.isProcessing || !viewModel.isInstalled)
                }
            }

            if viewModel.isProcessing {
                Section {
                    HStack {
                        ProgressView()
                        Text(viewModel.statusMessage)
                            .foregroundColor(.secondary)
                    }
                }
            }

            if let message = viewModel.resultMessage {
                Section {
                    Text(message)
                        .font(.callout)
                        .foregroundColor(viewModel.lastOperationSuccess ? .green : .red)
                }
            }

            Section("Info") {
                VStack(alignment: .leading, spacing: 8) {
                    Text("About Rootfs")
                        .font(.headline)

                    Text("The rootfs contains the Alpine Linux filesystem. Resetting will delete all data and restore to factory state.")
                        .font(.caption)
                        .foregroundColor(.secondary)

                    Text("• Reset: Delete everything\n• Backup: Save /root and /home directories\n• Restore: Recover saved data")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }
        }
        .navigationTitle("Rootfs Management")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            viewModel.refresh()
            viewModel.refreshBreakdown()
        }
        .alert("Reset Rootfs?", isPresented: $viewModel.showResetConfirmation) {
            Button("Cancel", role: .cancel) {}
            Button("Reset", role: .destructive) {
                viewModel.resetRootfs(keepUserData: false)
            }
        } message: {
            Text("This will delete the entire rootfs. All data will be lost. The app will need to restart to reinstall.")
        }
        .alert("Reset with Backup?", isPresented: $viewModel.showResetWithBackupConfirmation) {
            Button("Cancel", role: .cancel) {}
            Button("Reset & Backup", role: .destructive) {
                viewModel.resetRootfs(keepUserData: true)
            }
        } message: {
            Text("This will back up your /root and /home directories, then reset the rootfs. You can restore the backup later.")
        }
        .alert("Clean Up?", isPresented: $viewModel.showCleanupConfirmation) {
            Button("Cancel", role: .cancel) {}
            Button("Clean Up") {
                viewModel.cleanUp()
            }
        } message: {
            Text("Deletes only package cache, temporary files, and logs — plus old reset backups (keeps the newest one). Your files in /root and /home, chats, skills, and memory are never touched.")
        }
        .sheet(isPresented: $showFileBrowser) {
            NavigationStack {
                FileBrowserView(rootPath: RootfsManager.shared.dataPath, rootLabel: "/")
            }
        }
        .settingsPage()
    }
}

class RootfsManagementViewModel: ObservableObject {
    @Published var isInstalled = false
    @Published var isProcessing = false
    @Published var statusMessage = ""
    @Published var resultMessage: String?
    @Published var lastOperationSuccess = false
    @Published var rootfsSize: Int64 = 0
    @Published var hasBackup = false
    @Published var showResetConfirmation = false
    @Published var showResetWithBackupConfirmation = false
    /// [2026-11-13] Storage breakdown (safe-cleanup feature): one row per
    /// big folder, plus the unaccounted rest of the installed tree.
    @Published var breakdownRows: [RootfsManager.StorageRow] = []
    @Published var breakdownOtherBytes: Int64 = 0
    @Published var breakdownLoaded = false
    @Published var showCleanupConfirmation = false
    @Published var isCleaning = false

    private var backupURL: URL?

    var rootfsPath: String {
        RootfsManager.shared.rootfsPath.path
    }

    var formattedSize: String {
        ByteCountFormatter.string(fromByteCount: rootfsSize, countStyle: .file)
    }

    func refresh() {
        isInstalled = RootfsManager.shared.isInstalled

        // [R3-032] Rediscover the backup from disk on every refresh. It used
        // to live only in this view model's memory (set by the reset
        // callback), so after the app restart the reset flow itself
        // prompts — or simply leaving the page — the "Restore User Data"
        // button never appeared again even though the backup existed.
        if let found = RootfsManager.shared.latestBackupURL() {
            backupURL = found
            hasBackup = true
        } else if backupURL == nil {
            hasBackup = false
        }

        if isInstalled {
            DispatchQueue.global(qos: .utility).async {
                do {
                    let size = try RootfsManager.shared.getRootfsSize()
                    DispatchQueue.main.async {
                        self.rootfsSize = size
                    }
                } catch {
                    print("Failed to get rootfs size: \(error)")
                }
            }
        }
    }

    func refreshBreakdown() {
        guard isInstalled else { return }
        DispatchQueue.global(qos: .utility).async {
            let breakdown = RootfsManager.shared.storageBreakdown()
            DispatchQueue.main.async {
                self.breakdownRows = breakdown.rows
                self.breakdownOtherBytes = breakdown.otherBytes
                self.rootfsSize = breakdown.total
                self.breakdownLoaded = true
            }
        }
    }

    /// Delete only regenerable junk (apk cache, /tmp, logs) and prune old
    /// reset backups to the newest 1. Never touches /root, /home, chats,
    /// skills, memory, or the installed system — see
    /// `RootfsManager.cleanSafeJunk` for the allowlist.
    func cleanUp() {
        isCleaning = true
        isProcessing = true
        statusMessage = "Cleaning up…"
        resultMessage = nil

        DispatchQueue.global(qos: .userInitiated).async {
            let result = RootfsManager.shared.cleanSafeJunk()

            DispatchQueue.main.async {
                self.isCleaning = false
                self.isProcessing = false
                self.lastOperationSuccess = true
                if result.freedBytes > 0 {
                    self.resultMessage = "✅ Cleaned up \(ByteCountFormatter.string(fromByteCount: result.freedBytes, countStyle: .file)) — \(result.removedEntries) junk item(s) removed"
                        + (result.prunedBackups > 0 ? ", \(result.prunedBackups) old reset backup(s) removed" : "")
                        + ". Your files were not touched."
                } else {
                    self.resultMessage = "✅ Nothing to clean — no package cache, temporary files, logs, or old reset backups were found."
                }
                self.refresh()
                self.refreshBreakdown()
            }
        }
    }

    func install() {
        isProcessing = true
        statusMessage = "Installing rootfs..."
        resultMessage = nil

        DispatchQueue.global(qos: .userInitiated).async {
            do {
                try RootfsManager.shared.installIfNeeded()

                DispatchQueue.main.async {
                    self.isProcessing = false
                    self.lastOperationSuccess = true
                    self.resultMessage = "✅ Rootfs installed successfully"
                    self.refresh()
                }
            } catch {
                DispatchQueue.main.async {
                    self.isProcessing = false
                    self.lastOperationSuccess = false
                    self.resultMessage = "❌ Installation failed: \(error.localizedDescription)"
                }
            }
        }
    }

    func resetRootfs(keepUserData: Bool) {
        isProcessing = true
        statusMessage = keepUserData ? "Backing up and resetting..." : "Resetting rootfs..."
        resultMessage = nil

        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let backup = try RootfsManager.shared.reset(keepUserData: keepUserData)

                DispatchQueue.main.async {
                    self.isProcessing = false
                    self.lastOperationSuccess = true
                    self.backupURL = backup
                    self.hasBackup = backup != nil

                    if keepUserData {
                        self.resultMessage = "✅ Rootfs reset with backup created"
                    } else {
                        self.resultMessage = "✅ Rootfs reset complete. Restart app to reinstall."
                    }

                    self.refresh()
                }
            } catch {
                DispatchQueue.main.async {
                    self.isProcessing = false
                    self.lastOperationSuccess = false
                    self.resultMessage = "❌ Reset failed: \(error.localizedDescription)"
                }
            }
        }
    }

    func restoreBackup() {
        guard let backupURL = backupURL else {
            resultMessage = "❌ No backup available"
            return
        }

        isProcessing = true
        statusMessage = "Restoring user data..."
        resultMessage = nil

        DispatchQueue.global(qos: .userInitiated).async {
            do {
                try RootfsManager.shared.restoreUserData(from: backupURL)

                DispatchQueue.main.async {
                    self.isProcessing = false
                    self.lastOperationSuccess = true
                    self.resultMessage = "✅ User data restored successfully"
                    self.refresh()
                }
            } catch {
                DispatchQueue.main.async {
                    self.isProcessing = false
                    self.lastOperationSuccess = false
                    self.resultMessage = "❌ Restore failed: \(error.localizedDescription)"
                }
            }
        }
    }
}

#Preview {
    NavigationStack {
        RootfsManagementView()
    }
}


// MARK: - [P1-4] 容器 DNS

/// 容器里 /etc/resolv.conf 用哪套 DNS：跟随系统（Auto）还是自己填（Custom）。
/// 判断逻辑全在 ContainerDnsSettings，这里只管把选择写进 UserDefaults 再让内核重写。
struct ContainerNetworkSection: View {
    @AppStorage(ContainerDnsSettings.modeKey) private var modeRaw = ContainerDnsSettings.Mode.auto.rawValue
    @AppStorage(ContainerDnsSettings.serversKey) private var savedServers = ""
    @State private var draft = ""
    @State private var inUse: [String] = []

    private var mode: ContainerDnsSettings.Mode { ContainerDnsSettings.Mode(rawValue: modeRaw) ?? .auto }
    private var parsed: ContainerDnsSettings.Parsed { ContainerDnsSettings.parse(draft) }
    private var draftChanged: Bool { parsed.servers != ContainerDnsSettings.parse(savedServers).servers }

    var body: some View {
        Section {
            Picker("DNS Mode", selection: Binding(get: { mode }, set: { setMode($0) })) {
                Text("Auto").tag(ContainerDnsSettings.Mode.auto)
                Text("Custom").tag(ContainerDnsSettings.Mode.custom)
            }
            if mode == .custom {
                TextField("One IPv4 or IPv6 address per line", text: $draft, axis: .vertical)
                    .lineLimit(2...6)
                    .font(.system(.body, design: .monospaced))
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.numbersAndPunctuation)
                if !parsed.invalid.isEmpty {
                    Text("不是合法的 IPv4 / IPv6 地址：\(parsed.invalid.joined(separator: ", "))")
                        .font(.caption)
                        .foregroundStyle(.red)
                } else if parsed.servers.isEmpty {
                    Text("至少填一个 DNS 服务器。没填之前仍然用系统 DNS。")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
                Button("保存 DNS 服务器") { save() }
                    .disabled(!parsed.invalid.isEmpty || parsed.servers.isEmpty || !draftChanged)
            }
            if !inUse.isEmpty {
                LabeledContent("正在使用", value: inUse.joined(separator: "\n"))
                    .font(.system(.footnote, design: .monospaced))
            }
        } header: {
            Text("容器网络")
        } footer: {
            Text(mode == .auto
                 ? "Auto 跟随系统 DNS，网络一变就跟着更新。代理 App 跑 Fake-IP / TUN 模式，或者 VPN 自带 DNS 时，保持 Auto。"
                 : "Custom 只把这些服务器写进容器的 /etc/resolv.conf，换网络也不覆盖。一行一个地址，也可以用逗号；Linux 只用前 3 个。")
        }
        .onAppear {
            draft = ContainerDnsSettings.parse(savedServers).servers.joined(separator: "\n")
            refreshInUse()
        }
    }

    private func setMode(_ newMode: ContainerDnsSettings.Mode) {
        modeRaw = newMode.rawValue
        apply()
    }

    private func save() {
        let result = parsed
        guard result.invalid.isEmpty, !result.servers.isEmpty else { return }
        savedServers = result.servers.joined(separator: "\n")
        draft = savedServers
        apply()
    }

    /// 马上重写一次容器的 resolv.conf，和网络变化时走的是同一条路。
    private func apply() {
        ISHKernel.shared.refreshDns()
        refreshInUse()
    }

    /// 容器此刻在用的 nameserver，从 bind-mount 进去的宿主机文件回读。
    private func refreshInUse() {
        let url = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("MinisChat/dns/resolv.conf")
        let text = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
        inUse = text.split(separator: "\n")
            .filter { $0.hasPrefix("nameserver ") }
            .map { String($0.dropFirst("nameserver ".count)) }
    }
}
