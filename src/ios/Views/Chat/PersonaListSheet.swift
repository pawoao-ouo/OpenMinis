import SwiftUI

// MARK: - PersonaListSheet
//
// 人设列表：点一行就切换；每行可进编辑、复制、删除。
// 内置人设（小管家）不可删除；不许删到只剩一个。

struct PersonaListSheet: View {
    @ObservedObject var store: PersonaStore
    @Environment(\.dismiss) private var dismiss
    @State private var editingPersona: Persona?
    @State private var newName = ""
    @State private var showNewAlert = false
    @State private var deleteTarget: Persona?
    /// [T-persona-delete-confirm] 确认框要写清会级联删掉几个会话，跟通讯录
    /// 左滑、详情页同一套计数口径（含老数据 NULL 归默认人设）。
    @State private var deleteSessionCount = 0

    var body: some View {
        NavigationStack {
            List {
                ForEach(store.chatSelectablePersonas) { persona in
                    Button {
                        store.setCurrent(persona.id)
                        dismiss()
                    } label: {
                        HStack(spacing: 12) {
                            PersonaAvatarView(iconRef: persona.avatar, size: 34)
                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 6) {
                                    // [identity-only 11-27 醒醒] 名字可以为空，占位别空白
                                    Text(persona.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                         ? "未命名" : persona.name)
                                        .font(.body)
                                    if persona.isBuiltIn {
                                        Text("内置")
                                            .font(.caption2)
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 2)
                                            .background(Capsule().fill(Color.secondary.opacity(0.15)))
                                            .foregroundStyle(MinisTheme.secondaryText)
                                    }
                                }
                                if persona.id == store.currentPersonaID {
                                    Text("当前使用中")
                                        .font(.caption)
                                        .foregroundStyle(MinisTheme.secondaryText)
                                }
                            }
                            Spacer()
                            if persona.id == store.currentPersonaID {
                                Image(systemName: "checkmark")
                                    .foregroundStyle(.tint)
                            }
                        }
                    }
                    .buttonStyle(.plain)
                    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                        if !persona.isBuiltIn {
                            Button(role: .destructive) {
                                // [T-persona-delete-confirm] 先数清会被级联删掉的
                                // 会话，数完再弹确认；确认前不碰任何人设/会话。
                                Task {
                                    let n = await ChatStore.shared.sessionCount(forPersonaId: persona.id)
                                    await MainActor.run {
                                        deleteSessionCount = n
                                        deleteTarget = persona
                                    }
                                }
                            } label: {
                                Label("删除", systemImage: "trash.fill")
                            }
                            .disabled(store.chatSelectablePersonas.count <= 1)
                        }
                        Button {
                            if let copy = store.duplicatePersona(persona.id) {
                                editingPersona = copy
                            }
                        } label: {
                            Label("复制", systemImage: "doc.on.doc.fill")
                        }
                        .tint(.blue)
                    }
                    .contextMenu {
                        Button {
                            editingPersona = persona
                        } label: {
                            Label("编辑", systemImage: "pencil")
                        }
                        Button {
                            if let copy = store.duplicatePersona(persona.id) {
                                editingPersona = copy
                            }
                        } label: {
                            Label("复制", systemImage: "doc.on.doc.fill")
                        }
                        if !persona.isBuiltIn && store.chatSelectablePersonas.count > 1 {
                            Button(role: .destructive) {
                                // [T-persona-delete-confirm] 和左滑同一条：先数再问。
                                Task {
                                    let n = await ChatStore.shared.sessionCount(forPersonaId: persona.id)
                                    await MainActor.run {
                                        deleteSessionCount = n
                                        deleteTarget = persona
                                    }
                                }
                            } label: {
                                Label("删除", systemImage: "trash.fill")
                            }
                        }
                    }
                }
            }
            .navigationTitle("人设")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        showNewAlert = true
                    } label: {
                        Image(systemName: "plus")
                    }
                }
            }
            .alert("新建人设", isPresented: $showNewAlert) {
                TextField("名字", text: $newName)
                Button("取消", role: .cancel) { newName = "" }
                Button("创建") {
                    let created = store.addPersona(name: newName)
                    newName = ""
                    editingPersona = created
                }
            }
            .alert("删除人设？", isPresented: Binding(
                get: { deleteTarget != nil },
                set: { if !$0 { deleteTarget = nil } }
            )) {
                Button("取消", role: .cancel) { deleteTarget = nil }
                Button("删除", role: .destructive) {
                    if let t = deleteTarget { store.deletePersona(t.id) }
                    deleteTarget = nil
                }
            } message: {
                // [T-persona-delete-confirm] 原来只说聊天记录和记忆一起删，
                // 不写条数：和真正的级联删除对不上。现在和通讯录左滑、详情页
                // 同一个 sessionCount(forPersonaId:) 计数，如实写清 N 个会话。
                Text("「\(deleteTarget?.name ?? "")」的全部聊天记录（\(deleteSessionCount) 个会话）和专属记忆目录会一起删掉，无法撤销。")
            }
            .sheet(item: $editingPersona) { persona in
                PersonaSettingsView(store: store, personaID: persona.id)
            }
        }
    }
}
