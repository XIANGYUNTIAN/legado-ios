import SwiftUI

struct ImportSourceView: View {
    @EnvironmentObject private var store: BookSourceStore
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @State private var message: String?
    @State private var importedCount = 0
    @State private var isLoading = false
    @State private var messageColor: Color = .red
    @State private var showScan = false
    /// 从书架空状态进来时一并给出「本地文件 / 扫码」（书源管理页这两个入口已在顶部操作行，不重复）
    private let extraMethods: Bool

    init(extraMethods: Bool = false) {
        self.extraMethods = extraMethods
    }

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 12) {
                TextEditor(text: $text)
                    .font(.system(.body, design: .monospaced))
                    .frame(minHeight: 220)
                    .overlay(
                        RoundedRectangle(cornerRadius: 8)
                            .stroke(.quaternary)
                    )
                    .padding(.horizontal)

                if extraMethods {
                    HStack(spacing: 12) {
                        Button {
                            DocumentImporter.present(
                                onPick: { url in Task { await importFile(url) } },
                                onCancel: { }
                            )
                        } label: {
                            Label("从文件导入", systemImage: "folder").frame(maxWidth: .infinity)
                        }
                        Button {
                            showScan = true
                        } label: {
                            Label("扫码导入", systemImage: "qrcode.viewfinder").frame(maxWidth: .infinity)
                        }
                    }
                    .buttonStyle(.bordered)
                    .padding(.horizontal)
                    .disabled(isLoading)
                }

                if let message = message {
                    Text(message)
                        .font(.callout)
                        .foregroundStyle(messageColor)
                        .padding(.horizontal)
                }

                Button {
                    startImport()
                } label: {
                    Group {
                        if isLoading {
                            ProgressView()
                        } else {
                            Text("导入")
                        }
                    }
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .padding(.horizontal)
                .disabled(isLoading || text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                Spacer()
            }
            .padding(.top)
            .sheet(isPresented: $showScan) {
                QRSourceScanSheet()
                    .environmentObject(store)
            }
            .navigationTitle("导入书源")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
        }
    }

    @MainActor
    private func importFile(_ url: URL) async {
        isLoading = true
        defer { isLoading = false }
        do {
            let text = try SourceFileText.read(from: url)
            let count = try await store.importSources(from: text)
            importedCount = count
            messageColor = count > 0 ? .green : .red
            message = count > 0 ? "成功导入 \(count) 个书源" : "未解析到有效书源（请确认是 legado 格式书源 JSON）"
        } catch {
            messageColor = .red
            message = "导入失败：\(error.localizedDescription)"
        }
    }

    /// 支持两种输入：① 直接粘贴书源 JSON；② 粘贴单行 http(s) 链接自动抓取
    @MainActor
    private func startImport() {
        let input = text
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let isLink = BookSourceStore.linkIfAny(trimmed) != nil

        isLoading = true
        importedCount = 0
        messageColor = .secondary
        message = isLink ? "正在获取书源…" : nil

        Task {
            do {
                let body: String
                if let url = BookSourceStore.linkIfAny(trimmed) {
                    body = try await BookSourceStore.fetchText(from: url)
                } else {
                    body = trimmed
                }
                let count = try await store.importSources(from: body)
                importedCount = count
                messageColor = .green
                message = "成功导入 \(count) 个书源"
                text = ""
            } catch {
                importedCount = 0
                messageColor = .red
                message = error.localizedDescription
            }
            isLoading = false
        }
    }
}
