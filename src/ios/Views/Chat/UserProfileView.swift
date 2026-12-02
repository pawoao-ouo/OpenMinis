import SwiftUI
import PhotosUI
import UIKit

/// [B28 R11/R13] 通讯录里「我自己」的编辑页。
///
/// 这不是聊天对象，是用户本人的档案：AI 每次开口都会读到它。
/// 存的一直是 memory/personas/me/SOUL.md 原文，不另开数据库——
/// 人和 AI 改的是同一份文件，谁后写的就以谁为准。
///
/// [R13 卡片流] 从系统 List 改成自绘卡片流：
/// 圆角、留白、淡阴影、入场动画，配色全部取主题变量（跟着装扮页走），
/// 不写死任何颜色值。
struct UserProfileView: View {
    @ObservedObject private var store = PersonaStore.shared
    @ObservedObject private var studio = AppearanceStudio.shared
    @Environment(\.dismiss) private var dismiss

    @State private var draft: String = ""
    @State private var nameDraft: String = ""
    @State private var photoItem: PhotosPickerItem?
    @State private var loadedBody: String = ""
    @State private var appeared = false
    @State private var showBodyDrawer = false
    @State private var showPreviewDrawer = false
    @State private var showNSFWEditor = false
    /// 关掉 NSFW 页后让字数重新算一次（sheet 关闭不一定会重算父视图）。
    @State private var nsfwVersion = 0
    @State private var nsfwInjection = SystemPromptBuilder.userProfileNSFWInjectionEnabled

    private let profileId = PersonaStore.userProfilePersonaID

    /// SOUL.md 被人或 AI 改过之后，让所有读人设的地方重新拉一遍。
    @MainActor
    static func publishProfileChange() {
        NotificationCenter.default.post(name: .personaDidChange, object: nil)
        // 档案变了，桌面上的小组件也要跟着换字。
        WidgetProfileBridge.refresh()
    }

    private var persona: Persona? {
        store.personas.first { $0.id == profileId }
    }

    /// 头像预览跟聊天里同一条解析：通讯录「我自己」档案优先，
    /// 没有就回落到外观工作室的 userAvatar，两边都没有才显示默认图标。
    /// 文件丢了也算没有，不留白块。
    private var resolvedAvatarRef: String? {
        let contact = persona?.avatar ?? ""
        if !contact.isEmpty, avatarFileExists(contact) { return contact }
        return studio.userAvatar.isEmpty ? nil : studio.userAvatar
    }

    /// 只有真能读到的文件才算头像（跟 PersonAvatarView 同款判断）。
    private func avatarFileExists(_ value: String) -> Bool {
        guard SoulIconImage.isPathReference(value) else { return true }
        guard let url = SoulIconImage.fileURL(forReference: value) else { return false }
        return FileManager.default.fileExists(atPath: url.path)
    }

    /// 称呼：档案里的「怎么称呼」优先，界面文案才跟着变。
    private var addressingName: String {
        let n = SystemPromptBuilder.userProfileAddressingName(for: profileId)
        return n.isEmpty ? (persona?.name ?? "我自己") : n
    }

    var hasUnsavedChanges: Bool { draft != loadedBody }

    // MARK: - 主题

    private var accent: Color { studio.color(.accent, scope: .chat) }
    private var cardFill: Color {
        studio.color(.surface, scope: .chat).opacity(max(studio.surfaceOpacity, 0.55))
    }
    private var hairline: Color { studio.color(.border, scope: .chat).opacity(0.5) }

    var body: some View {
        ScrollView {
            VStack(spacing: 14) {
                heroCard
                nameCard
                contentCard
                nsfwCard
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)
            .padding(.bottom, 32)
            // 入场：整页从下往上 8pt 淡进来。只跑一次，不跟滚动抢。
            .opacity(appeared ? 1 : 0)
            .offset(y: appeared ? 0 : 8)
            .animation(.spring(response: 0.42, dampingFraction: 0.86), value: appeared)
        }
        .scrollIndicators(.hidden)
        .background(studio.color(.canvas, scope: .chat).ignoresSafeArea())
        .navigationTitle(addressingName)
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            reload()
            nsfwInjection = SystemPromptBuilder.userProfileNSFWInjectionEnabled
            appeared = true
        }
        .onChange(of: nsfwInjection) { value in
            SystemPromptBuilder.userProfileNSFWInjectionEnabled = value
        }
        .onDisappear { commitName() }
        // AI 是用 shell 直接写 SOUL.md 的，不会走 SoulStore.save，也就没有通知。
        // 回到前台就重读一次，别让她看着旧内容。
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            if !hasUnsavedChanges { reload() }
        }
        // 小抽屉：从底部滑出、带拖拽条，不整页推走——她要看的是"翻开一页"，不是"离开"。
        .sheet(isPresented: $showBodyDrawer) {
            NavigationStack {
                UserProfileBodyEditor(bodyText: $draft, original: loadedBody, personaId: profileId)
                    .onAppear { reload() }
            }
            .presentationDetents([.large])
            .presentationDragIndicator(.visible)
        }
        .sheet(isPresented: $showNSFWEditor, onDismiss: { nsfwVersion &+= 1 }) {
            NavigationStack {
                UserProfileNSFWEditor(personaId: profileId)
            }
            .presentationDetents([.large])
            .presentationDragIndicator(.visible)
        }
        .sheet(isPresented: $showPreviewDrawer) {
            NavigationStack {
                UserProfilePreview(personaId: profileId)
            }
            .presentationDetents([.medium, .large])
            .presentationDragIndicator(.visible)
        }
        .onChange(of: photoItem) { item in
            guard let item else { return }
            guard let p = persona else { return }
            Task {
                guard let data = try? await item.loadTransferable(type: Data.self),
                      let image = ThumbnailCache.downsampledImage(from: data, maxEdge: 512) else {
                    // [D3] 读不出来以前是静默的：旧头像留着，像没点过一样。
                    MinisToast.show(AppLocalized("这张图读不出来，换一张试试。"), systemImage: "exclamationmark.triangle.fill")
                    return
                }
                let name = SoulIconImage.storedName(prefix: "persona", id: profileId)
                switch SoulIconImage.store(image, named: name) {
                case .success(let path):
                    await MainActor.run {
                        var updated = p
                        updated.avatar = path
                        // [D7] 注册表降级时改动只进内存、落不了盘：别让她以为换上了。
                        guard store.updatePersona(updated) else {
                            MinisToast.show(store.registryDegraded
                                ? AppLocalized("人设数据坏了，改了也存不上，重启再试。")
                                : AppLocalized("头像没能存下来，请重试。"),
                                systemImage: "exclamationmark.triangle.fill")
                            return
                        }
                        // [D1] 用户头像的事实来源是 Persona.avatar；同步一份到
                        // Keys.userAvatar，备份导出的才是界面上那一张。
                        studio.syncUserAvatarPath(path)
                        Self.publishProfileChange()
                    }
                case .failure(let reason):
                    // [D3] 按失败原因报：磁盘满了别赖图。
                    MinisToast.show(reason.localizedDescription, systemImage: "exclamationmark.triangle.fill")
                }
            }
        }
    }

    // MARK: - 卡片

    private var heroCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 14) {
                PhotosPicker(selection: $photoItem, matching: .images) {
                    ZStack(alignment: .bottomTrailing) {
                        PersonaAvatarView(iconRef: resolvedAvatarRef, size: 72)
                            .clipShape(Circle())
                            .avatarPendantRing(size: 72, side: .user)
                            .overlay(Circle().stroke(accent.opacity(0.35), lineWidth: 1.5))
                        Image(systemName: "camera.fill")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(.white)
                            .padding(5)
                            .background(Circle().fill(accent))
                            .offset(x: 2, y: 2)
                    }
                }
                .buttonStyle(.plain)

                VStack(alignment: .leading, spacing: 4) {
                    Text(addressingName)
                        .font(ChatFont.font(21, weight: .bold))
                        .foregroundStyle(ChatColors.primaryText)
                    Text(AppLocalized("点头像换图"))
                        .font(ChatFont.font(11))
                        .foregroundStyle(ChatColors.secondaryText)
                    if resolvedAvatarRef != nil {
                        Button {
                            removeAvatar()
                        } label: {
                            Text(AppLocalized("去掉头像"))
                                .font(ChatFont.font(11))
                                .foregroundStyle(.red)
                        }
                        .buttonStyle(.plain)
                    }
                }
                Spacer(minLength: 0)
            }

            Text(AppLocalized("这页写的是你。你写下的，AI 每次开口都会先读一遍。"))
                .font(ChatFont.font(12))
                .lineSpacing(2)
                .foregroundStyle(ChatColors.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .background(
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .fill(cardFill)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .stroke(accent.opacity(0.12), lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.05), radius: 10, x: 0, y: 4)
    }

    private var nameCard: some View {
        card(title: AppLocalized("叫法"), footnote: AppLocalized("填了之后，界面里的文案和 AI 对你的叫法都跟着变。")) {
            HStack(spacing: 10) {
                Text(AppLocalized("怎么称呼你"))
                    .font(ChatFont.font(14))
                    .foregroundStyle(ChatColors.primaryText)
                Spacer(minLength: 8)
                TextField(AppLocalized("留空则用「你」"), text: $nameDraft)
                    .multilineTextAlignment(.trailing)
                    .font(ChatFont.font(14))
                    .submitLabel(.done)
                    .onSubmit { commitName() }
            }
        }
    }

    private var contentCard: some View {
        card(title: AppLocalized("内容"), footnote: AppLocalized("想怎么写就怎么写。模板留着不占地方，冒号后留空的条目不会进模型。")) {
            Button {
                showBodyDrawer = true
            } label: {
                row(icon: "person.text.rectangle", title: AppLocalized("内容"), detail: fieldSummary())
            }
            .buttonStyle(.plain)

            Divider().opacity(0.4)

            Button {
                showPreviewDrawer = true
            } label: {
                row(icon: "eye.fill", title: AppLocalized("注入预览"), detail: AppLocalized("AI 实际读到什么"))
            }
            .buttonStyle(.plain)
        }
    }

    private var nsfwCard: some View {
        card(title: AppLocalized("NSFW"),
             footnote: AppLocalized("单独一页写，不和上面的内容混在一起。关掉开关，AI 就完全看不到这一页。")) {
            Button {
                showNSFWEditor = true
            } label: {
                row(icon: "eye.slash",
                    title: AppLocalized("写这一页"),
                    detail: nsfwSummary())
            }
            .buttonStyle(.plain)

            Divider().opacity(0.4)

            Toggle(isOn: $nsfwInjection) {
                Text(AppLocalized("给 AI 看"))
                    .font(ChatFont.font(14))
                    .foregroundStyle(ChatColors.primaryText)
            }
            .tint(accent)
        }
    }

    private func nsfwSummary() -> String {
        _ = nsfwVersion
        let text = SoulStore.userProfileNSFWBody(for: profileId)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? AppLocalized("还没写") : String(format: AppLocalized("已写 %d 字"), text.count)
    }

    // MARK: - 卡片外壳

    @ViewBuilder
    private func card<Content: View>(title: String, footnote: String?, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title)
                .font(ChatFont.font(12, weight: .semibold))
                .foregroundStyle(accent)
                .textCase(nil)
            content()
            if let footnote {
                Text(footnote)
                    .font(ChatFont.font(11))
                    .lineSpacing(1.5)
                    .foregroundStyle(ChatColors.secondaryText.opacity(0.85))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(cardFill)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .stroke(hairline, lineWidth: 0.7)
        )
    }

    private func row(icon: String, title: String, detail: String) -> some View {
        HStack(spacing: 12) {
            SettingsRowIcon(icon: icon)
            Text(title)
                .font(ChatFont.font(14))
                .foregroundStyle(ChatColors.primaryText)
            Spacer(minLength: 8)
            Text(detail)
                .font(ChatFont.font(12))
                .foregroundStyle(ChatColors.secondaryText)
                .lineLimit(1)
            Image(systemName: "chevron.right")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(ChatColors.secondaryText.opacity(0.6))
        }
        .contentShape(Rectangle())
    }

    // MARK: - 数据

    /// 去掉头像：通讯录档案和外观工作室的回落值一起清，
    /// 不然清完一边另一边又弹回来。只清引用，不删文件
    ///（换头像那路也不删旧文件，保持一致）。
    private func removeAvatar() {
        if var p = persona {
            p.avatar = ""
            // [D7] 注册表没写上就别清另一边：Persona 还留着旧头像，
            // 先清 studio 的 key 只会让两边分叉。
            guard store.updatePersona(p) else {
                MinisToast.show(store.registryDegraded
                    ? AppLocalized("人设数据坏了，改了也存不上，重启再试。")
                    : AppLocalized("头像没能去掉，请重试。"),
                    systemImage: "exclamationmark.triangle.fill")
                return
            }
        }
        studio.removeUserAvatar()
        Self.publishProfileChange()
        MinisToast.show(AppLocalized("已去掉头像"))
    }

    /// 落盘「怎么称呼」。空串也算一次有效修改（清掉叫法）。
    /// 顺手写一份进外观工作室的称呼——气泡上读的是那份，
    /// 不写的话这里改了气泡上还是旧名字。空串会清掉那份，气泡回「我」。
    private func commitName() {
        let current = SystemPromptBuilder.userProfileAddressingName(for: profileId)
        guard nameDraft != current else { return }
        let trimmed = nameDraft.trimmingCharacters(in: .whitespaces)
        setFieldValue("怎么称呼", to: trimmed)
        studio.setUserDisplayName(trimmed)
    }

    private func reload() {
        let file = SoulStore.load(for: profileId)
        let text = (file?.body ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        draft = text.isEmpty ? PersonaStore.userProfileSoulTemplate() : text
        loadedBody = draft
        nameDraft = SystemPromptBuilder.userProfileAddressingName(for: profileId)
    }

    /// 小节填写进度。
    private func sectionStats() -> (filled: Int, total: Int) {
        guard let body = SoulStore.load(for: profileId)?.body else { return (0, 1) }
        let titles = body.components(separatedBy: "\n").filter { $0.hasPrefix("# ") }
        let total = max(titles.count, 1)
        let filled = SystemPromptBuilder.userProfileSection(for: profileId)
            .components(separatedBy: "## ")
            .filter { $0.count > 1 }
            .count
        return (filled, total)
    }

    /// 给"内容"那行当副标题。
    private func fieldSummary() -> String {
        let file = SoulStore.load(for: profileId)
        guard let text = file?.body?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty else { return AppLocalized("未填写") }
        // [user-profile-freeform 12-03] 不再按「## 小节」数数——自由写法
        // 没有小节标题，按旧逻辑会一直显示「未填写」。
        return String(format: AppLocalized("已写 %d 字"), text.count)
    }

    /// 改「怎么称呼：」那一行。找不到就补在「# 身份」下面。
    private func setFieldValue(_ key: String, to value: String) {
        let file = SoulStore.load(for: profileId)
        var text = file?.body ?? PersonaStore.userProfileSoulTemplate()
        var lines = text.components(separatedBy: "\n")
        var replaced = false
        for i in lines.indices {
            if lines[i].contains(key), lines[i].trimmingCharacters(in: .whitespaces).hasPrefix("-") {
                lines[i] = "- \(key)：\(value)"
                replaced = true
                break
            }
        }
        if !replaced, let idx = lines.firstIndex(where: { $0.trimmingCharacters(in: .whitespaces) == "# 身份" }) {
            lines.insert("- \(key)：\(value)", at: idx + 1)
        } else if !replaced {
            lines.append("- \(key)：\(value)")
        }
        let merged = lines.joined(separator: "\n")
        try? SoulStore.saveBody(merged, for: profileId)
        loadedBody = merged
        draft = merged
        // 先落盘再广播，否则监听方读到的还是旧文件。
        Self.publishProfileChange()
    }
}

/// 档案正文编辑器。原文进原文出，不做结构化拆解——
/// 结构由小节标题约定，AI 和她写的是同一个文件。
private struct UserProfileBodyEditor: View {
    @Binding var bodyText: String
    let original: String
    let personaId: String
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var studio = AppearanceStudio.shared

    var body: some View {
        TextEditor(text: $bodyText)
            .font(ChatFont.font(13, design: .monospaced))
            .scrollContentBackground(.hidden)
            .background(studio.color(.canvas, scope: .chat))
            .padding(.horizontal, 12)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(bodyText == original ? AppLocalized("完成") : AppLocalized("保存")) {
                        save()
                    }
                    .disabled(bodyText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .navigationTitle(AppLocalized("我自己"))
            .navigationBarTitleDisplayMode(.inline)
    }

    private func save() {
        let text = bodyText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        do {
            // [user-profile-freeform 12-03] 只写正文，不生成 frontmatter。
            // 旧头还在就保留，不会被 serialize 强行加一份新头。
            try SoulStore.saveBody(text, for: personaId)
        } catch {
            MinisToast.show(AppLocalized("保存失败"))
            return
        }
        bodyText = text
        // [Batch 22] 正文里可以直接改「怎么称呼」，不走 commitName——
        // 存完也同步一份进工作室的称呼，不然问候语还叫旧名字。
        // 这只编辑器只给「我自己」档案用，还是按 id 卡一道，免得以后
        // 挪作他用时串了。
        if personaId == PersonaStore.userProfilePersonaID {
            studio.setUserDisplayName(SystemPromptBuilder.userProfileAddressingName(for: personaId))
        }
        MinisToast.show(AppLocalized("已保存，下次对话开始生效"))
        dismiss()
    }
}

/// 注入预览：把她真正会喂给模型的那段渲染出来。
private struct UserProfilePreview: View {
    let personaId: String
    @ObservedObject private var studio = AppearanceStudio.shared

    var body: some View {
        ScrollView {
            let section = SystemPromptBuilder.userProfileSection(for: personaId)
            Text(section.isEmpty ? AppLocalized("这里还空着，暂时不会给 AI 加任何内容。") : section)
                .font(.system(size: 12, design: .monospaced))
                .frame(maxWidth: .infinity, alignment: .leading)
                .textSelection(.enabled)
                .padding(16)
        }
        .background(studio.color(.canvas, scope: .chat).ignoresSafeArea())
        .navigationTitle(AppLocalized("AI 实际读到什么"))
        .navigationBarTitleDisplayMode(.inline)
    }
}


/// NSFW 单独一页：写在这里，和「我自己」的正文分开。
/// 开关只控制这一页进不进模型，不影响保存。
private struct UserProfileNSFWEditor: View {
    let personaId: String
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var studio = AppearanceStudio.shared
    @State private var text = ""
    @State private var original = ""

    var body: some View {
        TextEditor(text: $text)
            .font(ChatFont.font(13, design: .monospaced))
            .scrollContentBackground(.hidden)
            .background(studio.color(.canvas, scope: .chat))
            .padding(.horizontal, 12)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(text == original ? AppLocalized("完成") : AppLocalized("保存")) {
                        save()
                    }
                    .disabled(text == original)
                }
            }
            .navigationTitle(AppLocalized("NSFW"))
            .navigationBarTitleDisplayMode(.inline)
            .onAppear {
                let body = SoulStore.userProfileNSFWBody(for: personaId)
                text = body
                original = body
            }
    }

    private func save() {
        do {
            try SoulStore.saveUserProfileNSFW(text, for: personaId)
            original = text
            MinisToast.show(AppLocalized("已保存，下次对话开始生效"))
            dismiss()
        } catch {
            MinisToast.show(AppLocalized("保存失败"))
        }
    }
}
