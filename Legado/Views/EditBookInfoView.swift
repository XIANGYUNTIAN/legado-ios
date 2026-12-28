import SwiftUI

/// 「编辑书籍信息」：本地书改书名 / 作者（书架长按、书籍详情）。
/// 保存后生成封面按新书名重画；没有真实封面的书会按新书名重新自动找封面。
struct EditBookInfoView: View {
    let book: Book
    @EnvironmentObject private var bookStore: BookStore
    @Environment(\.dismiss) private var dismiss

    @State private var title: String
    @State private var author: String
    @State private var reparsing = false
    @State private var hint: String?

    init(book: Book) {
        self.book = book
        _title = State(initialValue: book.title)
        _author = State(initialValue: book.author == "未知" ? "" : book.author)
    }

    private var trimmedTitle: String { title.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("书名", text: $title)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    TextField("作者（可留空）", text: $author)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                } footer: {
                    if let hint {
                        Text(hint)
                    } else {
                        Text("书名会用于搜索封面与换源匹配。")
                    }
                }

                Section {
                    Button {
                        reparse()
                    } label: {
                        HStack {
                            Label("从文件重新识别", systemImage: "wand.and.stars")
                            Spacer()
                            if reparsing { ProgressView() }
                        }
                    }
                    .disabled(reparsing)
                    Button {
                        title = BookMetadataParser.cleanTitle(title)
                    } label: {
                        Label("去掉书名里的注记", systemImage: "scissors")
                    }
                    .disabled(BookMetadataParser.cleanTitle(title) == title)
                } footer: {
                    Text("按原始文件名与文件开头内容识别书名、作者，并去掉（1-500章）【完结】精校版 之类的注记。")
                }

                if let original = book.originalFileName, !original.isEmpty {
                    Section("原始文件名") {
                        Text(original)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                }
            }
            .navigationTitle("编辑书籍信息")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        bookStore.updateMetadata(bookID: book.id, title: trimmedTitle, author: author)
                        dismiss()
                    }
                    .disabled(trimmedTitle.isEmpty)
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private func reparse() {
        reparsing = true
        hint = nil
        Task {
            let meta = await bookStore.reparseMetadata(bookID: book.id)
            reparsing = false
            guard let meta else {
                hint = "找不到本地文件，无法重新识别"
                return
            }
            title = meta.title
            if let a = meta.author { author = a }
            hint = meta.author == nil ? "已识别书名；没有识别到作者" : "已识别书名与作者，点「保存」生效"
        }
    }
}
