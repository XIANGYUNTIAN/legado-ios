import SwiftUI

/// 书架分组管理：新建 / 重命名 / 删除（组内书回到未分组）/ 拖动排序
struct ShelfGroupManageView: View {
    @EnvironmentObject private var bookStore: BookStore
    @ObservedObject private var groupStore = ShelfGroupStore.shared
    @Environment(\.dismiss) private var dismiss

    @State private var showAdd = false
    @State private var newName = ""
    @State private var renaming: ShelfGroup?
    @State private var renameText = ""
    @State private var deleting: ShelfGroup?

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(groupStore.groups) { g in
                        HStack {
                            Image(systemName: "folder")
                                .foregroundStyle(LGDesign.accent)
                            Text(g.name)
                            Spacer()
                            Text("\(bookStore.books.filter { $0.groupId == g.id }.count) 本")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .contentShape(Rectangle())
                        .onTapGesture {
                            renameText = g.name
                            renaming = g
                        }
                        .swipeActions(edge: .trailing) {
                            Button(role: .destructive) {
                                deleting = g
                            } label: {
                                Label("删除", systemImage: "trash")
                            }
                            Button {
                                renameText = g.name
                                renaming = g
                            } label: {
                                Label("重命名", systemImage: "pencil")
                            }
                            .tint(.orange)
                        }
                    }
                    .onMove { groupStore.move(from: $0, to: $1) }
                } footer: {
                    Text(groupStore.groups.isEmpty
                         ? "还没有分组。点右上 + 新建；书架长按书籍 › 分组，或多选后批量分组。"
                         : "点分组重命名，左滑删除（组内书籍回到未分组，不会删书），右上「编辑」拖动排序。")
                }
            }
            .navigationTitle("书架分组")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("完成") { dismiss() }
                }
                ToolbarItemGroup(placement: .primaryAction) {
                    if !groupStore.groups.isEmpty { EditButton() }
                    Button {
                        newName = ""
                        showAdd = true
                    } label: {
                        Image(systemName: "plus")
                    }
                    .accessibilityLabel("新建分组")
                }
            }
            .alert("新建分组", isPresented: $showAdd) {
                TextField("分组名", text: $newName)
                Button("创建") { _ = groupStore.add(name: newName) }
                Button("取消", role: .cancel) { }
            }
            .alert("重命名分组", isPresented: Binding(
                get: { renaming != nil },
                set: { if !$0 { renaming = nil } }
            )) {
                TextField("分组名", text: $renameText)
                Button("保存") {
                    if let g = renaming { groupStore.rename(g.id, to: renameText) }
                    renaming = nil
                }
                Button("取消", role: .cancel) { renaming = nil }
            }
            .confirmationDialog("删除分组", isPresented: Binding(
                get: { deleting != nil },
                set: { if !$0 { deleting = nil } }
            ), presenting: deleting) { g in
                Button("删除「\(g.name)」", role: .destructive) {
                    bookStore.clearGroup(g.id)
                    groupStore.delete(g.id)
                    deleting = nil
                }
                Button("取消", role: .cancel) { deleting = nil }
            } message: { _ in
                Text("组内书籍会回到「未分组」，不会被删除。")
            }
        }
    }
}
