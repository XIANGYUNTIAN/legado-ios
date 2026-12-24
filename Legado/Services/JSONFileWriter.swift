import Foundation

/// JSON 文件的后台、合并（防抖）写入器。
///
/// - 写入放在私有串行队列上：编码 + `.atomic` 落盘都不占主线程；
/// - `schedule` 在 `delay` 内多次调用只写最后一次的值（翻页 / 换章这类高频保存）；
/// - `scheduleImmediate` 不等待，直接排到队列上写（导入 / 删除这类结构性改动）；
/// - App 进入后台 / 即将终止时自动 `flush()`，保证待写数据落盘。
///
/// 串行队列保证同一文件的写入顺序；待写值只保留最新一份，所以旧值不会覆盖新值。
final class JSONFileWriter<Value: Encodable> {
    private let url: URL
    private let delay: TimeInterval
    private let queue: DispatchQueue
    private let lock = NSLock()
    private var pendingValue: Value?
    private var workItem: DispatchWorkItem?
    private var observers: [NSObjectProtocol] = []

    init(url: URL, delay: TimeInterval = 1.0) {
        self.url = url
        self.delay = delay
        self.queue = DispatchQueue(label: "legado.jsonwriter.\(url.lastPathComponent)", qos: .utility)
        let center = NotificationCenter.default
        // 用原始名字而不是 UIApplication.xxxNotification：后者在新 SDK 里属于 @MainActor 的
        // UIApplication，非隔离上下文引用会触发隔离检查；两者字符串值完全相同。
        let names: [Notification.Name] = [
            Notification.Name("UIApplicationDidEnterBackgroundNotification"),
            Notification.Name("UIApplicationWillTerminateNotification"),
        ]
        for name in names {
            let token = center.addObserver(forName: name, object: nil, queue: nil) { [weak self] _ in
                self?.flush()
            }
            observers.append(token)
        }
    }

    deinit {
        for token in observers { NotificationCenter.default.removeObserver(token) }
    }

    /// 防抖写入：`delay` 秒内的多次调用合并为一次
    func schedule(_ value: Value) {
        let item = DispatchWorkItem { [weak self] in self?.writePending() }
        lock.lock()
        pendingValue = value
        workItem?.cancel()
        workItem = item
        lock.unlock()
        queue.asyncAfter(deadline: .now() + delay, execute: item)
    }

    /// 立即（异步）写入，不阻塞调用线程
    func scheduleImmediate(_ value: Value) {
        lock.lock()
        pendingValue = value
        workItem?.cancel()
        workItem = nil
        lock.unlock()
        queue.async { [weak self] in self?.writePending() }
    }

    /// 同步落盘所有待写数据（进入后台时调用）
    func flush() {
        lock.lock()
        workItem?.cancel()
        workItem = nil
        lock.unlock()
        queue.sync { self.writePending() }
    }

    private func writePending() {
        lock.lock()
        let value = pendingValue
        pendingValue = nil
        lock.unlock()
        guard let value else { return }
        guard let data = try? JSONEncoder().encode(value) else { return }
        try? data.write(to: url, options: .atomic)
    }
}

/// 持久化文件的读取保护：文件存在但整体解码失败时，先把原文件复制成
/// `<name>.corrupt-<时间戳>.bak` 再继续，避免下一次保存把用户数据覆盖掉。
enum JSONFileGuard {
    /// 读取并解码；文件不存在返回 nil；解码失败时备份原文件并返回 nil
    static func load<T: Decodable>(_ type: T.Type, from url: URL) -> T? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        guard let data = try? Data(contentsOf: url) else {
            backupCorruptFile(at: url)
            return nil
        }
        if data.isEmpty { return nil }
        if let decoded = try? JSONDecoder().decode(T.self, from: data) {
            return decoded
        }
        backupCorruptFile(at: url)
        return nil
    }

    static func backupCorruptFile(at url: URL) {
        let stamp = Int(Date().timeIntervalSince1970)
        let backup = url.deletingLastPathComponent()
            .appendingPathComponent("\(url.lastPathComponent).corrupt-\(stamp).bak")
        try? FileManager.default.copyItem(at: url, to: backup)
    }
}
