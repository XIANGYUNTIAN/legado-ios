import SwiftUI

/// 我的 › 备份与恢复：WebDAV（坚果云等）+ 本地文件。
/// 账号 / 密码只存 Keychain；界面与错误提示都不回显密码。
struct BackupView: View {
    @EnvironmentObject private var bookStore: BookStore
    @EnvironmentObject private var sourceStore: BookSourceStore
    @EnvironmentObject private var subscriptionStore: SubscriptionSourceStore

    @State private var config = WebDAVConfig.load()
    @State private var savedConfig = WebDAVConfig.load()
    @State private var busy: String?
    @State private var message: String?
    @State private var remoteItems: [WebDAVItem] = []
    @State private var showRemoteList = false

    // 恢复确认
    @State private var pendingRestore: PendingRestore?
    @State private var restoreSections: Set<BackupSection> = Set(BackupSection.allCases)

    // 本地导出
    @State private var exportURL: URL?
    @State private var showShare = false

    struct PendingRestore: Identifiable {
        let id = UUID()
        let parsed: BackupService.Parsed
        let label: String
    }

    private var dirty: Bool { config != savedConfig }

    var body: some View {
        Form {
            Section {
                TextField("服务器地址", text: $config.serverURL)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                TextField("账号", text: $config.username)
                    .textContentType(.username)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                SecureField("密码 / 应用密码", text: $config.password)
                    .textContentType(.password)
                TextField("备份目录", text: $config.directory)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Button {
                    Task { await saveAndTest() }
                } label: {
                    Label(dirty ? "保存并测试连接" : "测试连接", systemImage: "checkmark.icloud")
                }
                .disabled(busy != nil || !config.isComplete)
            } header: {
                Text("WebDAV")
            } footer: {
                Text("坚果云：地址 https://dav.jianguoyun.com/dav/ ，密码填「账户信息 › 安全选项 › 第三方应用管理」生成的应用密码。账号密码只保存在本机钥匙串，不会写进备份文件。")
            }

            Section {
                Button {
                    Task { await backupToWebDAV() }
                } label: {
                    Label("立即备份到 WebDAV", systemImage: "icloud.and.arrow.up")
                }
                .disabled(busy != nil || !savedConfig.isComplete)
                Button {
                    Task { await loadRemoteList() }
                } label: {
                    Label("从 WebDAV 恢复…", systemImage: "icloud.and.arrow.down")
                }
                .disabled(busy != nil || !savedConfig.isComplete)
            } footer: {
                Text("备份内容：书架与分组、阅读进度、书源、订阅源、替换净化规则、阅读与书架设置、阅读记录。不含本地书籍文件与书源登录 Cookie。恢复为合并，不会删除本机已有内容。服务器上保留最近 \(Self.keepRemote) 份。")
            }

            Section("本地文件") {
                Button {
                    exportLocal()
                } label: {
                    Label("导出备份文件", systemImage: "square.and.arrow.up")
                }
                .disabled(busy != nil)
                Button {
                    DocumentImporter.present(onPick: { url in restoreFromFile(url) }, onCancel: { })
                } label: {
                    Label("从文件恢复…", systemImage: "doc.badge.arrow.up")
                }
                .disabled(busy != nil)
            }

            if savedConfig.isComplete {
                Section {
                    Button("清除 WebDAV 账号", role: .destructive) {
                        WebDAVConfig.clearCredentials()
                        config.username = ""
                        config.password = ""
                        savedConfig = WebDAVConfig.load()
                        message = "已从钥匙串删除 WebDAV 账号和密码"
                    }
                }
            }
        }
        .navigationTitle("备份与恢复")
        .overlay {
            if let busy {
                VStack(spacing: 10) {
                    ProgressView()
                    Text(busy).font(.footnote)
                }
                .padding(20)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
            }
        }
        .alert("备份与恢复", isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) {
            Button("好") { message = nil }
        } message: {
            Text(message ?? "")
        }
        .sheet(isPresented: $showRemoteList) {
            remoteListSheet
        }
        .sheet(item: $pendingRestore) { pending in
            restoreSheet(pending)
        }
        .sheet(isPresented: $showShare) {
            if let exportURL { ShareSheet(items: [exportURL]) }
        }
    }

    static let keepRemote = 15

    // MARK: - WebDAV

    private func saveAndTest() async {
        config.save()
        savedConfig = WebDAVConfig.load()
        busy = "正在连接…"
        defer { busy = nil }
        do {
            let client = try WebDAVClient(config: savedConfig)
            try await client.testConnection()
            message = "连接成功，备份目录：\(client.directoryURL.path)"
        } catch {
            message = "连接失败：\(error.localizedDescription)"
        }
    }

    private func backupToWebDAV() async {
        busy = "正在备份…"
        defer { busy = nil }
        do {
            let data = try BackupService.makeBackup(bookStore: bookStore, sourceStore: sourceStore,
                                                    subscriptionStore: subscriptionStore)
            let client = try WebDAVClient(config: savedConfig)
            try await client.ensureDirectory()
            let name = BackupService.makeFileName()
            try await client.upload(name: name, data: data)
            // 只保留最近 keepRemote 份（文件名带时间戳，按名字排序即按时间）
            if let items = try? await client.list() {
                let backups = items.filter { !$0.isDirectory && BackupService.isBackupFileName($0.name) }
                    .sorted { $0.name > $1.name }
                for old in backups.dropFirst(Self.keepRemote) {
                    try? await client.delete(name: old.name)
                }
            }
            message = "已备份到 WebDAV：\(name)（\(ByteCountFormatter.string(fromByteCount: Int64(data.count), countStyle: .file))）"
        } catch {
            message = "备份失败：\(error.localizedDescription)"
        }
    }

    private func loadRemoteList() async {
        busy = "正在读取备份列表…"
        defer { busy = nil }
        do {
            let client = try WebDAVClient(config: savedConfig)
            remoteItems = try await client.list()
                .filter { !$0.isDirectory && BackupService.isBackupFileName($0.name) }
                .sorted { $0.name > $1.name }
            if remoteItems.isEmpty {
                message = "服务器上还没有备份（目录 \(savedConfig.directory)）"
            } else {
                showRemoteList = true
            }
        } catch {
            message = "读取失败：\(error.localizedDescription)"
        }
    }

    private func downloadAndPrepare(_ item: WebDAVItem) async {
        showRemoteList = false
        busy = "正在下载备份…"
        defer { busy = nil }
        do {
            let client = try WebDAVClient(config: savedConfig)
            let data = try await client.download(name: item.name)
            let parsed = try BackupService.parse(data)
            restoreSections = Set(parsed.availableSections)
            pendingRestore = PendingRestore(parsed: parsed, label: item.name)
        } catch {
            message = "下载失败：\(error.localizedDescription)"
        }
    }

    private var remoteListSheet: some View {
        NavigationStack {
            List(remoteItems) { item in
                Button {
                    Task { await downloadAndPrepare(item) }
                } label: {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(item.name).font(.subheadline).foregroundStyle(.primary)
                        HStack {
                            if let d = item.modified {
                                Text(d, format: .dateTime.year().month().day().hour().minute())
                            }
                            if let size = item.size {
                                Text(ByteCountFormatter.string(fromByteCount: size, countStyle: .file))
                            }
                        }
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                }
            }
            .navigationTitle("选择备份")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { showRemoteList = false }
                }
            }
        }
    }

    // MARK: - 恢复确认

    private func restoreSheet(_ pending: PendingRestore) -> some View {
        NavigationStack {
            Form {
                Section {
                    Text(pending.label).font(.subheadline)
                    if let created = pending.parsed.createdAt {
                        Text("备份时间：\(created)").font(.caption).foregroundStyle(.secondary)
                    }
                    if let v = pending.parsed.appVersion {
                        Text("来自：\(v)").font(.caption).foregroundStyle(.secondary)
                    }
                    Text(pending.parsed.summary).font(.caption).foregroundStyle(.secondary)
                }
                Section {
                    ForEach(pending.parsed.availableSections) { s in
                        Toggle(s.title, isOn: Binding(
                            get: { restoreSections.contains(s) },
                            set: { on in
                                if on { restoreSections.insert(s) } else { restoreSections.remove(s) }
                            }
                        ))
                    }
                } header: {
                    Text("恢复哪些内容")
                } footer: {
                    Text("合并恢复：书源 / 订阅源按地址、替换规则按 id 覆盖同名项；书架按书合并，进度取较新的一方。本机多出来的内容不会被删除。")
                }
                Section {
                    Button("开始恢复") {
                        let parsed = pending.parsed
                        pendingRestore = nil
                        Task { await runRestore(parsed) }
                    }
                    .disabled(restoreSections.isEmpty)
                }
            }
            .navigationTitle("恢复备份")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { pendingRestore = nil }
                }
            }
        }
    }

    private func runRestore(_ parsed: BackupService.Parsed) async {
        busy = "正在恢复…"
        defer { busy = nil }
        let result = await BackupService.restore(parsed, sections: restoreSections, bookStore: bookStore,
                                                 sourceStore: sourceStore, subscriptionStore: subscriptionStore)
        message = result
    }

    // MARK: - 本地文件

    private func exportLocal() {
        do {
            let data = try BackupService.makeBackup(bookStore: bookStore, sourceStore: sourceStore,
                                                    subscriptionStore: subscriptionStore)
            let url = FileManager.default.temporaryDirectory.appendingPathComponent(BackupService.makeFileName())
            try data.write(to: url, options: .atomic)
            exportURL = url
            showShare = true
        } catch {
            message = "导出失败：\(error.localizedDescription)"
        }
    }

    private func restoreFromFile(_ url: URL) {
        do {
            let data = try Data(contentsOf: url)
            let parsed = try BackupService.parse(data)
            restoreSections = Set(parsed.availableSections)
            pendingRestore = PendingRestore(parsed: parsed, label: url.lastPathComponent)
        } catch {
            message = "无法读取备份：\(error.localizedDescription)"
        }
    }
}
