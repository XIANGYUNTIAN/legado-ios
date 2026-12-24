import Foundation
import CommonCrypto
#if canImport(JavaScriptCore)
import JavaScriptCore
#endif

// MARK: - 字节 / 编码工具（legado JsExtensions / JsEncodeUtils 的底层）

/// legado 书源 JS 常用的编解码与加解密工具（2026-12 新增）。
///
/// 对应 legado JsEncodeUtils：AES / DES / 3DES（hutool SymmetricCrypto 语义）、
/// 摘要（MD5 / SHA-1 / SHA-256 / SHA-512）、HMAC、字符集转换。
/// 参考小浣熊阅读 JavaScriptRuleEvaluator 的 java.* 兼容层整理接口。
enum LegadoCrypto {

    // MARK: 字符集

    static func encoding(_ charset: String?) -> String.Encoding {
        guard let charset, !charset.trimmingCharacters(in: .whitespaces).isEmpty else { return .utf8 }
        return NetworkService.encoding(named: charset) ?? .utf8
    }

    static func bytes(_ text: String, charset: String? = nil) -> [UInt8] {
        Array(text.data(using: encoding(charset)) ?? Data(text.utf8))
    }

    static func string(_ bytes: [UInt8], charset: String? = nil) -> String {
        let data = Data(bytes)
        if let text = String(data: data, encoding: encoding(charset)) { return text }
        // UTF-8 解码失败时回退 GB18030（部分站点密文解出的是 GBK 文本）
        if let text = String(data: data, encoding: encoding("gbk")) { return text }
        return String(decoding: data, as: UTF8.self)
    }

    static func hex(_ bytes: [UInt8]) -> String {
        bytes.map { String(format: "%02x", $0) }.joined()
    }

    static func hexDecode(_ text: String) -> [UInt8]? {
        let chars = Array(text.trimmingCharacters(in: .whitespacesAndNewlines))
        guard chars.count % 2 == 0 else { return nil }
        var output: [UInt8] = []
        output.reserveCapacity(chars.count / 2)
        var index = 0
        while index < chars.count {
            guard let byte = UInt8(String(chars[index...index + 1]), radix: 16) else { return nil }
            output.append(byte)
            index += 2
        }
        return output
    }

    /// 宽松 Base64 解码（补齐 `=`、兼容 URL-safe 字母表、忽略空白）
    static func base64Decode(_ text: String) -> [UInt8]? {
        var cleaned = text.components(separatedBy: .whitespacesAndNewlines).joined()
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let remainder = cleaned.count % 4
        if remainder > 0 { cleaned += String(repeating: "=", count: 4 - remainder) }
        guard let data = Data(base64Encoded: cleaned) else { return nil }
        return Array(data)
    }

    /// hutool SecureUtil.decode：全十六进制 → Hex，否则 → Base64
    static func decodeHexOrBase64(_ text: String) -> [UInt8]? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let hexSet = CharacterSet(charactersIn: "0123456789abcdefABCDEF")
        if !trimmed.isEmpty, trimmed.count % 2 == 0, trimmed.rangeOfCharacter(from: hexSet.inverted) == nil,
           let bytes = hexDecode(trimmed) {
            return bytes
        }
        return base64Decode(trimmed)
    }

    // MARK: 摘要 / HMAC

    static func digest(_ data: [UInt8], algorithm: String) -> [UInt8] {
        let name = algorithm.uppercased().replacingOccurrences(of: "-", with: "")
        switch name {
        case "SHA1":
            var out = [UInt8](repeating: 0, count: Int(CC_SHA1_DIGEST_LENGTH))
            _ = CC_SHA1(data, CC_LONG(data.count), &out)
            return out
        case "SHA224":
            var out = [UInt8](repeating: 0, count: Int(CC_SHA224_DIGEST_LENGTH))
            _ = CC_SHA224(data, CC_LONG(data.count), &out)
            return out
        case "SHA256":
            var out = [UInt8](repeating: 0, count: Int(CC_SHA256_DIGEST_LENGTH))
            _ = CC_SHA256(data, CC_LONG(data.count), &out)
            return out
        case "SHA384":
            var out = [UInt8](repeating: 0, count: Int(CC_SHA384_DIGEST_LENGTH))
            _ = CC_SHA384(data, CC_LONG(data.count), &out)
            return out
        case "SHA512":
            var out = [UInt8](repeating: 0, count: Int(CC_SHA512_DIGEST_LENGTH))
            _ = CC_SHA512(data, CC_LONG(data.count), &out)
            return out
        default:
            var out = [UInt8](repeating: 0, count: Int(CC_MD5_DIGEST_LENGTH))
            _ = CC_MD5(data, CC_LONG(data.count), &out)
            return out
        }
    }

    static func hmac(_ data: [UInt8], algorithm: String, key: [UInt8]) -> [UInt8] {
        let name = algorithm.uppercased()
            .replacingOccurrences(of: "HMAC", with: "")
            .replacingOccurrences(of: "-", with: "")
        let alg: CCHmacAlgorithm
        let length: Int32
        switch name {
        case "SHA1": alg = CCHmacAlgorithm(kCCHmacAlgSHA1); length = CC_SHA1_DIGEST_LENGTH
        case "SHA224": alg = CCHmacAlgorithm(kCCHmacAlgSHA224); length = CC_SHA224_DIGEST_LENGTH
        case "SHA384": alg = CCHmacAlgorithm(kCCHmacAlgSHA384); length = CC_SHA384_DIGEST_LENGTH
        case "SHA512": alg = CCHmacAlgorithm(kCCHmacAlgSHA512); length = CC_SHA512_DIGEST_LENGTH
        case "MD5": alg = CCHmacAlgorithm(kCCHmacAlgMD5); length = CC_MD5_DIGEST_LENGTH
        default: alg = CCHmacAlgorithm(kCCHmacAlgSHA256); length = CC_SHA256_DIGEST_LENGTH
        }
        var out = [UInt8](repeating: 0, count: Int(length))
        CCHmac(alg, key, key.count, data, data.count, &out)
        return out
    }

    // MARK: 对称加解密

    /// 解析 Java 风格 transformation：`AES/CBC/PKCS5Padding`、`DESede/ECB/PKCS5Padding`、`AES`（默认 ECB/PKCS5）
    struct Transformation {
        var algorithm: CCAlgorithm
        var blockSize: Int
        var mode: CCMode
        var padding: String   // pkcs / none / zero
        var keySizes: [Int]
    }

    static func parseTransformation(_ text: String) -> Transformation? {
        let parts = text.split(separator: "/").map { $0.trimmingCharacters(in: .whitespaces).uppercased() }
        guard let first = parts.first else { return nil }
        var result: Transformation
        switch first {
        case "AES":
            result = Transformation(algorithm: CCAlgorithm(kCCAlgorithmAES), blockSize: kCCBlockSizeAES128,
                                    mode: CCMode(kCCModeECB), padding: "pkcs", keySizes: [16, 24, 32])
        case "DES":
            result = Transformation(algorithm: CCAlgorithm(kCCAlgorithmDES), blockSize: kCCBlockSizeDES,
                                    mode: CCMode(kCCModeECB), padding: "pkcs", keySizes: [8])
        case "DESEDE", "TRIPLEDES", "3DES":
            result = Transformation(algorithm: CCAlgorithm(kCCAlgorithm3DES), blockSize: kCCBlockSize3DES,
                                    mode: CCMode(kCCModeECB), padding: "pkcs", keySizes: [24])
        default:
            return nil
        }
        if parts.count > 1 {
            switch parts[1] {
            case "CBC": result.mode = CCMode(kCCModeCBC)
            case "CFB", "CFB8": result.mode = parts[1] == "CFB8" ? CCMode(kCCModeCFB8) : CCMode(kCCModeCFB)
            case "OFB": result.mode = CCMode(kCCModeOFB)
            case "CTR": result.mode = CCMode(kCCModeCTR)
            default: result.mode = CCMode(kCCModeECB)
            }
        }
        if parts.count > 2 {
            let pad = parts[2]
            if pad.hasPrefix("NOPADDING") {
                result.padding = "none"
            } else if pad.hasPrefix("ZERO") {
                result.padding = "zero"
            } else {
                result.padding = "pkcs"
            }
        }
        // 流式模式不需要填充
        if result.mode == CCMode(kCCModeCTR) || result.mode == CCMode(kCCModeOFB)
            || result.mode == CCMode(kCCModeCFB) || result.mode == CCMode(kCCModeCFB8) {
            result.padding = "none"
        }
        return result
    }

    /// 对称加解密（CommonCrypto CCCryptorCreateWithMode，覆盖 ECB / CBC / CFB / OFB / CTR）
    static func crypt(encrypt: Bool, data: [UInt8], key: [UInt8], iv: [UInt8]?, transformation: String) -> [UInt8]? {
        guard let spec = parseTransformation(transformation) else { return nil }
        var keyBytes = key
        if spec.algorithm == CCAlgorithm(kCCAlgorithm3DES), keyBytes.count == 16 {
            // 双倍长 3DES 密钥：K1K2 → K1K2K1
            keyBytes += keyBytes[0..<8]
        }
        if !spec.keySizes.contains(keyBytes.count) {
            // 与 hutool 一致要求合法长度；不足补 0、超长截断（容错，避免直接失败）
            let target = spec.keySizes.first(where: { $0 >= keyBytes.count }) ?? spec.keySizes.last ?? keyBytes.count
            if keyBytes.count < target {
                keyBytes += [UInt8](repeating: 0, count: target - keyBytes.count)
            } else {
                keyBytes = Array(keyBytes[0..<target])
            }
        }
        var input = data
        if encrypt, spec.padding == "zero", input.count % spec.blockSize != 0 {
            input += [UInt8](repeating: 0, count: spec.blockSize - input.count % spec.blockSize)
        }
        var ivBytes = iv ?? []
        if spec.mode != CCMode(kCCModeECB) {
            if ivBytes.count < spec.blockSize {
                ivBytes += [UInt8](repeating: 0, count: spec.blockSize - ivBytes.count)
            } else if ivBytes.count > spec.blockSize {
                ivBytes = Array(ivBytes[0..<spec.blockSize])
            }
        }
        let padding = spec.padding == "pkcs" ? CCPadding(ccPKCS7Padding) : CCPadding(ccNoPadding)
        let options = spec.mode == CCMode(kCCModeCTR) ? CCModeOptions(kCCModeOptionCTR_BE) : CCModeOptions(0)

        var cryptor: CCCryptorRef?
        let createStatus: CCCryptorStatus = ivBytes.withUnsafeBytes { ivRaw in
            keyBytes.withUnsafeBytes { keyRaw in
                CCCryptorCreateWithMode(
                    CCOperation(encrypt ? kCCEncrypt : kCCDecrypt),
                    spec.mode, spec.algorithm, padding,
                    spec.mode == CCMode(kCCModeECB) ? nil : ivRaw.baseAddress,
                    keyRaw.baseAddress, keyBytes.count,
                    nil, 0, 0, options, &cryptor
                )
            }
        }
        guard createStatus == CCCryptorStatus(kCCSuccess), let cryptor else { return nil }
        defer { CCCryptorRelease(cryptor) }

        let capacity = CCCryptorGetOutputLength(cryptor, input.count, true) + spec.blockSize
        var output = [UInt8](repeating: 0, count: capacity)
        var moved = 0
        let updateStatus = CCCryptorUpdate(cryptor, input, input.count, &output, capacity, &moved)
        guard updateStatus == CCCryptorStatus(kCCSuccess) else { return nil }
        var total = moved
        var finalMoved = 0
        let finalStatus = output.withUnsafeMutableBytes { raw -> CCCryptorStatus in
            guard let base = raw.baseAddress else { return CCCryptorStatus(kCCParamError) }
            return CCCryptorFinal(cryptor, base.advanced(by: total), capacity - total, &finalMoved)
        }
        guard finalStatus == CCCryptorStatus(kCCSuccess) else { return nil }
        total += finalMoved
        var result = Array(output[0..<total])
        if !encrypt, spec.padding == "zero" {
            while let last = result.last, last == 0 { result.removeLast() }
        }
        return result
    }
}

#if canImport(JavaScriptCore)

// MARK: - JSValue ⇄ 字节

enum JsBytes {
    /// JS 值 → 字节：字符串按 UTF-8；数组 / 类数组（含 Java 风格有符号字节）逐项取低 8 位
    static func from(_ value: JSValue?, charset: String? = nil) -> [UInt8]? {
        guard let value, !value.isUndefined, !value.isNull else { return nil }
        // 原始字符串与 String 包装对象（`new java.lang.String(bytes)` 垫片返回的就是包装对象，
        // isString 为 false）都按字符串取字节；旧实现把包装对象当类数组逐字符 toInt32 → 全 0（审计 #16）
        if let text = primitiveString(value) {
            return LegadoCrypto.bytes(text, charset: charset)
        }
        if value.isObject, let lengthValue = value.forProperty("length"), lengthValue.isNumber {
            let count = Int(lengthValue.toInt32())
            guard count >= 0 else { return [] }
            var bytes: [UInt8] = []
            bytes.reserveCapacity(count)
            for index in 0..<count {
                let item = value.atIndex(index)
                bytes.append(UInt8(truncatingIfNeeded: item?.toInt32() ?? 0))
            }
            return bytes
        }
        return LegadoCrypto.bytes(value.toString() ?? "", charset: charset)
    }

    /// 字节 → JS（Java byte[] 语义：有符号 -128…127）
    static func toJS(_ bytes: [UInt8]) -> [NSNumber] {
        bytes.map { NSNumber(value: Int8(bitPattern: $0)) }
    }

    /// 原始字符串或 String 包装对象 → Swift 字符串；其他类型返回 nil
    static func primitiveString(_ value: JSValue) -> String? {
        if value.isString { return value.toString() }
        guard value.isObject, !value.isArray,
              let className = value.context?.objectForKeyedSubscript("Object")?
                .forProperty("prototype")?.forProperty("toString")?
                .invokeMethod("call", withArguments: [value])?.toString(),
              className == "[object String]" else { return nil }
        return value.invokeMethod("valueOf", withArguments: [])?.toString() ?? value.toString()
    }

    static func optionalString(_ value: JSValue?) -> String? {
        guard let value, !value.isUndefined, !value.isNull else { return nil }
        return value.toString()
    }
}

// MARK: - createSymmetricCrypto 返回对象

@objc protocol JsSymmetricCryptoExports: JSExport {
    func decrypt(_ data: JSValue?) -> [NSNumber]
    func decryptStr(_ data: JSValue?) -> String
    func encrypt(_ data: JSValue?) -> [NSNumber]
    func encryptBase64(_ data: JSValue?) -> String
    func encryptHex(_ data: JSValue?) -> String
}

/// legado `java.createSymmetricCrypto(transformation, key, iv)` 返回的 hutool SymmetricCrypto 代理
@objc final class JsSymmetricCrypto: NSObject, JsSymmetricCryptoExports {
    private let transformation: String
    private let key: [UInt8]
    private let iv: [UInt8]?

    init(transformation: String, key: [UInt8], iv: [UInt8]?) {
        self.transformation = transformation
        self.key = key
        self.iv = iv
        super.init()
    }

    /// 解密输入：字符串按 Hex / Base64 自动识别（hutool decrypt(String)），数组按字节
    private func cipherBytes(_ data: JSValue?) -> [UInt8]? {
        guard let data, !data.isUndefined, !data.isNull else { return nil }
        if data.isString { return LegadoCrypto.decodeHexOrBase64(data.toString() ?? "") }
        return JsBytes.from(data)
    }

    private func plainBytes(_ data: JSValue?) -> [UInt8]? { JsBytes.from(data) }

    func decrypt(_ data: JSValue?) -> [NSNumber] {
        guard let input = cipherBytes(data),
              let out = LegadoCrypto.crypt(encrypt: false, data: input, key: key, iv: iv, transformation: transformation)
        else { return [] }
        return JsBytes.toJS(out)
    }

    func decryptStr(_ data: JSValue?) -> String {
        guard let input = cipherBytes(data),
              let out = LegadoCrypto.crypt(encrypt: false, data: input, key: key, iv: iv, transformation: transformation)
        else { return "" }
        return LegadoCrypto.string(out)
    }

    func encrypt(_ data: JSValue?) -> [NSNumber] {
        guard let input = plainBytes(data),
              let out = LegadoCrypto.crypt(encrypt: true, data: input, key: key, iv: iv, transformation: transformation)
        else { return [] }
        return JsBytes.toJS(out)
    }

    func encryptBase64(_ data: JSValue?) -> String {
        guard let input = plainBytes(data),
              let out = LegadoCrypto.crypt(encrypt: true, data: input, key: key, iv: iv, transformation: transformation)
        else { return "" }
        return Data(out).base64EncodedString()
    }

    func encryptHex(_ data: JSValue?) -> String {
        guard let input = plainBytes(data),
              let out = LegadoCrypto.crypt(encrypt: true, data: input, key: key, iv: iv, transformation: transformation)
        else { return "" }
        return LegadoCrypto.hex(out)
    }
}

// MARK: - cache（legado CacheManager）

@objc protocol JsCacheExports: JSExport {
    func put(_ key: String, _ value: JSValue?, _ saveTime: JSValue?)
    func get(_ key: String) -> String?
    func delete(_ key: String)
    func putMemory(_ key: String, _ value: JSValue?)
    func getFromMemory(_ key: String) -> String?
    func deleteMemory(_ key: String)
    func putFile(_ key: String, _ value: JSValue?, _ saveTime: JSValue?)
    func getFile(_ key: String) -> String?
}

/// legado 全局 `cache` 对象：持久缓存（可带有效期秒数）+ 内存缓存。
/// 存储为静态共享（跨引擎实例），持久部分落 UserDefaults；对象本身每引擎新建（JSC 跨 context 导出非线程安全）。
@objc final class JsCache: NSObject, JsCacheExports {
    private static let lock = NSLock()
    private static var memory: [String: String] = [:]
    private static let prefix = "legado.jsCache."

    private func text(_ value: JSValue?) -> String {
        guard let value, !value.isUndefined, !value.isNull else { return "" }
        if value.isObject, !value.isArray, let dict = value.toObject() as? [String: Any],
           JSONSerialization.isValidJSONObject(dict),
           let data = try? JSONSerialization.data(withJSONObject: dict),
           let json = String(data: data, encoding: .utf8) {
            return json
        }
        return value.toString() ?? ""
    }

    func put(_ key: String, _ value: JSValue?, _ saveTime: JSValue?) {
        let seconds = saveTime.flatMap { $0.isNumber ? $0.toDouble() : nil } ?? 0
        let deadline = seconds > 0 ? Date().timeIntervalSince1970 + seconds : 0
        let record: [String: Any] = ["v": text(value), "d": deadline]
        UserDefaults.standard.set(record, forKey: Self.prefix + key)
        Self.lock.lock(); Self.memory[key] = text(value); Self.lock.unlock()
    }

    func get(_ key: String) -> String? {
        guard let record = UserDefaults.standard.dictionary(forKey: Self.prefix + key),
              let value = record["v"] as? String else {
            Self.lock.lock(); defer { Self.lock.unlock() }
            return Self.memory[key]
        }
        if let deadline = record["d"] as? Double, deadline > 0, deadline < Date().timeIntervalSince1970 {
            delete(key)
            return nil
        }
        return value
    }

    func delete(_ key: String) {
        UserDefaults.standard.removeObject(forKey: Self.prefix + key)
        Self.lock.lock(); Self.memory.removeValue(forKey: key); Self.lock.unlock()
    }

    func putMemory(_ key: String, _ value: JSValue?) {
        Self.lock.lock(); Self.memory[key] = text(value); Self.lock.unlock()
    }

    func getFromMemory(_ key: String) -> String? {
        Self.lock.lock(); defer { Self.lock.unlock() }
        return Self.memory[key]
    }

    func deleteMemory(_ key: String) {
        Self.lock.lock(); Self.memory.removeValue(forKey: key); Self.lock.unlock()
    }

    func putFile(_ key: String, _ value: JSValue?, _ saveTime: JSValue?) { put(key, value, saveTime) }
    func getFile(_ key: String) -> String? { get(key) }
}

// MARK: - java.toURL 返回对象（legado JsURL）

@objc protocol JsURLExports: JSExport {
    var host: String { get }
    var origin: String { get }
    var pathname: String { get }
    var scheme: String { get }
    var port: Int { get }
    var search: String { get }
    var href: String { get }
    var searchParams: [String: String] { get }
}

@objc final class JsURL: NSObject, JsURLExports {
    let host: String
    let origin: String
    let pathname: String
    let scheme: String
    let port: Int
    let search: String
    let href: String
    let searchParams: [String: String]

    init(_ raw: String, base: String?) {
        let resolved = AnalyzeUrl.absoluteURL(base: base ?? "", relative: raw)
        let components = URLComponents(string: AnalyzeUrl.makeURL(resolved)?.absoluteString ?? resolved)
        host = components?.host ?? ""
        let schemeText = components?.scheme ?? ""
        scheme = schemeText
        port = components?.port ?? -1
        origin = schemeText.isEmpty ? "" : "\(schemeText)://\(host)" + (components?.port.map { ":\($0)" } ?? "")
        pathname = components?.path ?? ""
        search = components?.percentEncodedQuery.map { "?" + $0 } ?? ""
        href = resolved
        var params: [String: String] = [:]
        for item in components?.queryItems ?? [] {
            params[item.name] = item.value ?? ""
        }
        searchParams = params
        super.init()
    }
}

#endif
