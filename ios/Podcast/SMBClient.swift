import Foundation
import Security
import UniformTypeIdentifiers
import AMSMB2

struct SMBLogin: Codable, Equatable, Identifiable {
    private static let defaults = Bundle.main.object(forInfoDictionaryKey: "SMBDefaults") as? [String: String] ?? [:]
    static let mac = defaults["host"] ?? ""
    static let shares = (defaults["shares"] ?? "").split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
    var host = mac
    var share = shares.first ?? ""
    var user = defaults["user"] ?? ""
    var password = ""
    var guest = false

    var id: String {
        [host.lowercased(), share, guest ? "guest" : "user:" + user].joined(separator: "\0")
    }

    var title: String {
        let address = host.contains("://") ? host : "smb://" + host
        if let url = URL(string: address), !url.lastPathComponent.isEmpty, url.lastPathComponent != "/" {
            return url.lastPathComponent
        }
        return share.isEmpty ? host : share
    }

    static func message(_ error: Error) -> String {
        if error is SMBError { return error.localizedDescription }
        if let posix = error as? POSIXError, [.EPERM, .EACCES].contains(posix.code) {
            return SMBError.access.localizedDescription
        }
        return "请检查本地网络权限、Mac 地址与共享名。\n" + error.localizedDescription
    }

    // 地址与凭证一起保存。换主机或账号时不复用上次的密码。
    private static var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "com.yangqian.podcast.smb",
         kSecAttrAccount as String: "lastConnection"]
    }

    static func saved() throws -> [SMBLogin] {
        var request = query
        request[kSecReturnData as String] = true
        var value: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &value)
        if status == errSecItemNotFound { return [] }
        guard status == errSecSuccess, let data = value as? Data else { throw SMBError.keychain }
        let decoder = JSONDecoder()
        // 2.2.0 只保存了最后一次成功连接。
        let list = try (try? decoder.decode([Self].self, from: data)) ?? [decoder.decode(Self.self, from: data)]
        // 只迁移本机已确认改名的旧地址，保留用户输入的共享路径和端口。
        guard let previous = defaults["previousHost"], !previous.isEmpty, !mac.isEmpty,
              previous.lowercased() != mac.lowercased() else { return list }
        var migrated = list
        for index in migrated.indices {
            let address = migrated[index].host
            let hasScheme = address.contains("://")
            guard var url = URLComponents(string: hasScheme ? address : "smb://" + address),
                  url.scheme?.lowercased() == "smb", url.host?.lowercased() == previous.lowercased() else { continue }
            url.host = mac
            guard let updated = url.string else { continue }
            var login = migrated[index]
            login.host = hasScheme ? updated : String(updated.dropFirst("smb://".count))
            if !migrated.contains(where: { $0.id == login.id }) { migrated[index] = login }
        }
        if migrated != list { try save(migrated) }
        return migrated
    }

    static func save(_ list: [SMBLogin]) throws {
        if list.isEmpty {
            let status = SecItemDelete(query as CFDictionary)
            if status != errSecSuccess && status != errSecItemNotFound { throw SMBError.keychain }
            return
        }
        let attributes: [String: Any] = [
            kSecValueData as String: try JSONEncoder().encode(list),
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        ]
        var status = SecItemUpdate(Self.query as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(Self.query.merging(attributes) { _, new in new } as CFDictionary, nil)
        }
        if status != errSecSuccess { throw SMBError.keychain }
    }

    func connect(cache: Bool) throws -> SMBFolder {
        let address = host.trimmingCharacters(in: .whitespacesAndNewlines)
        let raw = address.contains("://") ? address : "smb://" + address
        guard let url = URL(string: raw), url.scheme?.lowercased() == "smb",
              let server = url.host, !server.isEmpty, url.user == nil, url.password == nil,
              url.query == nil, url.fragment == nil, (1...65535).contains(url.port ?? 445)
        else { throw SMBError.address }
        let parts = url.path.split(separator: "/").map(String.init)
        let name = parts.first ?? share.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.contains("/"), !name.contains("\\"), !parts.contains("..") else { throw SMBError.address }
        let credential = guest ? nil : URLCredential(user: user, password: password, persistence: .none)
        guard let manager = SMB2Manager(url: url, credential: credential) else { throw SMBError.address }
        manager.timeout = 15
        return SMBFolder(source: .smb(manager), identity: id, cache: cache, share: name,
                         path: "/" + parts.dropFirst().joined(separator: "/"))
    }
}

enum SMBError: LocalizedError {
    case address, keychain, tooLarge, unreadable, access, invalidPDF
    var errorDescription: String? {
        switch self {
        case .access: return "未能登录或打开共享。请使用 Mac 短用户名和开机密码，并在 Mac「文件共享 → 选项」中确认该账号可通过 SMB 登录。也可以从系统「文件」选取已连接的目录。"
        case .address: return "请填写 Mac 的主机名、IP 地址或 smb://主机/共享名。"
        case .keychain: return "无法更新钥匙串，请解锁设备后重试。"
        case .tooLarge: return "文件过大，无法在手机上安全预览。"
        case .unreadable: return "无法读取这个文件，请刷新目录后重试。"
        case .invalidPDF: return "无法打开这个 PDF 文件。"
        }
    }
}

// 只在浏览所选目录期间持有系统授权。离开后释放，不保存书签。
final class PickedFolder: Sendable {
    let url: URL
    private static let queue: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "SMB.FileProvider"
        queue.maxConcurrentOperationCount = 4
        return queue
    }()

    init(_ url: URL) throws {
        guard url.startAccessingSecurityScopedResource() else { throw CocoaError(.fileReadNoPermission) }
        self.url = url
    }

    deinit { url.stopAccessingSecurityScopedResource() }

    // 文件提供者可能要先下载内容。异步等待授权，退出预览时也能中断等待。
    func coordinated<T>(_ path: String, _ read: @escaping @Sendable (URL, Progress) throws -> T) async throws -> T {
        try Task.checkCancellation()
        let file = path == "/" ? url : url.appendingPathComponent(String(path.dropFirst()))
        // NSFileCoordinator 允许跨线程调用 cancel()，其余操作只在发起方执行。
        nonisolated(unsafe) let coordinator = NSFileCoordinator()
        let intent = NSFileAccessIntent.readingIntent(with: file)
        let progress = Progress(totalUnitCount: 1)
        defer { withExtendedLifetime(self) {} }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                coordinator.coordinate(with: [intent], queue: Self.queue) { error in
                    continuation.resume(with: Result {
                        if progress.isCancelled { throw CancellationError() }
                        if let error { throw error }
                        return try read(intent.url, progress)
                    })
                }
            }
        } onCancel: {
            progress.cancel()
            coordinator.cancel()
        }
    }

    func list(_ path: String) async throws -> [SMBEntry] {
        try await coordinated(path) { location, progress in
            let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey]
            let contents = try FileManager.default.contentsOfDirectory(at: location,
                includingPropertiesForKeys: Array(keys), options: .skipsHiddenFiles)
            return try contents.compactMap { file in
                if progress.isCancelled { throw CancellationError() }
                guard let values = try? file.resourceValues(forKeys: keys), values.isSymbolicLink != true else { return nil }
                let name = file.lastPathComponent
                return SMBEntry(name: name, path: (path as NSString).appendingPathComponent(name),
                                directory: values.isDirectory == true, size: Int64(values.fileSize ?? 0),
                                modified: values.contentModificationDate)
            }
        }
    }
}

// 图片保留一份压缩数据，文档直接写入临时文件。每次传输只由同一个文件读取回调
// 串行写入，调用方在读取完成后才取结果。取消通过独立的 Progress 传递。
final class SMBPreviewTransfer: @unchecked Sendable {
    static let maxPhotoSize: Int64 = 64 * 1024 * 1024
    private static let documentLimit: Int64 = 128 * 1024 * 1024
    private var size: Int64
    private(set) var offset: Int64
    private var data: Data
    private let output: FileHandle?
    private var failure: Error?

    init(photoSize: Int64, prefix: Data) throws {
        guard photoSize > 0, prefix.count <= photoSize else { throw SMBError.unreadable }
        guard photoSize <= Self.maxPhotoSize else { throw SMBError.tooLarge }
        size = photoSize
        offset = Int64(prefix.count)
        data = prefix
        data.reserveCapacity(Int(photoSize))
        output = nil
    }

    init(documentSize: Int64, to url: URL) throws {
        guard documentSize >= 0 else { throw SMBError.unreadable }
        guard documentSize < Self.documentLimit else { throw SMBError.tooLarge }
        size = documentSize
        offset = 0
        data = Data()
        try data.write(to: url, options: [.withoutOverwriting, .completeFileProtectionUntilFirstUserAuthentication])
        output = try FileHandle(forWritingTo: url)
    }

    private func checkLength(_ total: Int64) throws {
        // 部分文件提供者列目录时没有给出大小。第一次读到真实长度时仍须检查上限。
        guard total >= 0 else { throw SMBError.unreadable }
        guard total < Self.documentLimit else { throw SMBError.tooLarge }
        if size == 0 { size = total }
        guard size == total else { throw SMBError.unreadable }
    }

    func append(_ chunk: Data, at position: Int64, total: Int64) -> Bool {
        guard failure == nil else { return false }
        do {
            try checkLength(total)
            guard position == offset, offset < size, !chunk.isEmpty,
                  chunk.count <= size - offset else { throw SMBError.unreadable }
            if let output { try output.write(contentsOf: chunk) }
            else { data.append(chunk) }
        } catch {
            failure = error
            return false
        }
        offset += Int64(chunk.count)
        return offset < size
    }

    func copy(from url: URL, progress: Progress) throws {
        if progress.isCancelled { throw CancellationError() }
        let input = try FileHandle(forReadingFrom: url)
        defer { try? input.close() }
        guard let total = Int64(exactly: try input.seekToEnd()) else { throw SMBError.tooLarge }
        try checkLength(total)
        try input.seek(toOffset: UInt64(offset))
        while offset < total {
            if progress.isCancelled { throw CancellationError() }
            guard let chunk = try input.read(upToCount: 1024 * 1024),
                  append(chunk, at: offset, total: total) else { break }
        }
    }

    func finish() throws -> Data {
        try output?.close()
        if let failure { throw failure }
        // AMSMB2 在文件提前结束或回调中止时也可能返回成功。
        guard offset == size else { throw SMBError.unreadable }
        return data
    }
}

struct SMBFolder: Sendable {
    enum Source: Sendable {
        case smb(SMB2Manager)
        case picked(PickedFolder)
    }
    let source: Source
    let identity: String
    let cache: Bool
    let share: String
    let path: String
    // 同一次连接的所有目录共享解码后的图片，关闭连接时一并释放。
    var thumbnails = SMBThumbnailMemory()

    var title: String {
        if share.isEmpty { return "共享文件夹" }
        return path == "/" ? share : (path as NSString).lastPathComponent
    }

    func child(_ item: SMBEntry) -> Self {
        // 列举共享时，每个共享有自己的连接，避免并发取封面时切换同一会话。
        var childSource = source
        if share.isEmpty, case .smb(let manager) = source, let client = manager.copy() as? SMB2Manager {
            childSource = .smb(client)
        }
        return Self(source: childSource, identity: identity, cache: cache, share: share.isEmpty ? item.name : share,
             path: share.isEmpty ? "/" : item.path, thumbnails: thumbnails)
    }

    func read(_ item: SMBEntry, range: Range<Int64>) async throws -> Data {
        try Task.checkCancellation()
        guard range.lowerBound >= 0, range.upperBound <= item.size else { throw SMBError.unreadable }
        if range.isEmpty { return Data() }
        let data: Data
        switch source {
        case .smb(let manager):
            data = try await manager.contents(atPath: item.path, range: range)
        case .picked(let folder):
            data = try await folder.coordinated(item.path) { url, progress in
                let handle = try FileHandle(forReadingFrom: url)
                defer { try? handle.close() }
                try handle.seek(toOffset: UInt64(range.lowerBound))
                var bytes = try handle.read(upToCount: range.count) ?? Data()
                // 文件提供者单次可能返回短读。尽量在同一次协调内读满 PDF 块或视频片段。
                while bytes.count < range.count {
                    if progress.isCancelled { throw CancellationError() }
                    guard let rest = try handle.read(upToCount: range.count - bytes.count), !rest.isEmpty else { break }
                    bytes.append(rest)
                }
                return bytes
            }
        }
        try Task.checkCancellation()
        return data
    }

    func photoData(_ item: SMBEntry, prefix: Data) async throws -> Data {
        try Task.checkCancellation()
        if prefix.isEmpty, item.size > 0, item.size <= 512 * 1024 {
            let data = try await read(item, range: 0..<item.size)
            guard data.count == item.size else { throw SMBError.unreadable }
            return data
        }
        return try await transfer(item, into: SMBPreviewTransfer(photoSize: item.size, prefix: prefix))
    }

    func download(_ item: SMBEntry, to target: URL) async throws {
        try Task.checkCancellation()
        _ = try await transfer(item, into: SMBPreviewTransfer(documentSize: item.size, to: target))
    }

    private func transfer(_ item: SMBEntry, into destination: SMBPreviewTransfer) async throws -> Data {
        switch source {
        case .smb(let manager):
            // 复用一次打开的文件句柄，直接消费分块。避免大图同时持有完整的尾部和拼接副本。
            let progress = Progress(totalUnitCount: item.size)
            try await withTaskCancellationHandler {
                try Task.checkCancellation()
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    manager.contents(atPath: item.path, offset: destination.offset) { offset, total, chunk in
                        !progress.isCancelled && destination.append(chunk, at: offset, total: total)
                    } completionHandler: { error in
                        if let error { continuation.resume(throwing: error) }
                        else { continuation.resume() }
                    }
                }
            } onCancel: { progress.cancel() }
        case .picked(let folder):
            try await folder.coordinated(item.path) { url, progress in
                try destination.copy(from: url, progress: progress)
            }
        }
        try Task.checkCancellation()
        return try destination.finish()
    }

    func list(alreadyConnected: Bool = false) async throws -> [SMBEntry] {
        try Task.checkCancellation()
        switch source {
        case .picked(let folder): return try await folder.list(path)
        case .smb(let manager): return try await listShare(manager, alreadyConnected: alreadyConnected)
        }
    }

    func reconnect() async throws {
        guard case .smb(let manager) = source, !share.isEmpty else { return }
        try Task.checkCancellation()
        do { try await manager.connectShare(name: share) }
        catch let error as POSIXError where [.EPERM, .EACCES].contains(error.code) {
            throw SMBError.access
        }
        try Task.checkCancellation()
    }

    private func listShare(_ manager: SMB2Manager, alreadyConnected: Bool) async throws -> [SMBEntry] {
        if share.isEmpty {
            return try await manager.listShares().map {
                SMBEntry(name: $0.name, path: $0.name, directory: true)
            }
        }
        if !alreadyConnected { try await reconnect() }
        try Task.checkCancellation()
        let entries = try await manager.contentsOfDirectory(atPath: path)
        return try entries.compactMap { values in
            try Task.checkCancellation()
            guard let name = values[.nameKey] as? String, !name.isEmpty, !name.hasPrefix("."),
                  !name.contains("/"), !name.contains("\\") else { return nil }
            return SMBEntry(name: name, path: (path as NSString).appendingPathComponent(name),
                            directory: (values[.isDirectoryKey] as? NSNumber)?.boolValue == true,
                            size: (values[.fileSizeKey] as? NSNumber)?.int64Value ?? 0,
                            modified: values[.contentModificationDateKey] as? Date)
        }
    }
}

struct SMBEntry: Identifiable, Sendable {
    let name: String
    let path: String
    let directory: Bool
    let size: Int64
    let modified: Date?
    let ext: String
    private let kind: Kind
    var id: String { path }
    var type: UTType { kind.type }
    var photo: Bool { kind.photo }
    var movie: Bool { kind.movie }
    var sound: Bool { kind.sound }
    var visibleByDefault: Bool { directory || photo || movie || ext == "pdf" }
    var mayHaveEmbeddedPhoto: Bool { size > 512 * 1024 && (ext == "jpg" || ext == "jpeg") }

    // 大相册里同一扩展名可能出现数千次。只缓存扩展名的分类，不保留文件名、路径或连接。
    private final class Kind: Sendable {
        static let folder = Kind(.folder, ext: "")
        // NSCache 的 get/set 可并发调用，值插入后不再修改。
        nonisolated(unsafe) private static let types: NSCache<NSString, Kind> = {
            let cache = NSCache<NSString, Kind>()
            cache.countLimit = 256
            return cache
        }()

        let type: UTType
        let photo: Bool
        let movie: Bool
        let sound: Bool

        private init(_ type: UTType, ext: String) {
            self.type = type
            photo = type.conforms(to: .image) || ["avif", "webp"].contains(ext)
            movie = type.conforms(to: .movie) || type.conforms(to: .video)
                || ["mkv", "avi", "webm", "flv", "m2ts", "mts", "wmv"].contains(ext)
            sound = type.conforms(to: .audio)
        }

        static func file(_ ext: String) -> Kind {
            let key = ext as NSString
            if let hit = types.object(forKey: key) { return hit }
            let result = Kind(UTType(filenameExtension: ext) ?? .data, ext: ext)
            types.setObject(result, forKey: key)
            return result
        }
    }

    init(name: String, path: String, directory: Bool, size: Int64 = 0, modified: Date? = nil) {
        self.name = name
        self.path = path
        self.directory = directory
        self.size = size
        self.modified = modified
        ext = directory ? "" : (name as NSString).pathExtension.lowercased()
        kind = directory ? .folder : .file(ext)
    }
    static func newestFirst(_ lhs: SMBEntry, _ rhs: SMBEntry) -> Bool {
        let left = lhs.modified ?? .distantPast
        let right = rhs.modified ?? .distantPast
        if left != right { return left > right }
        return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
    }

    // 播放器可能从已有请求的中间继续，也可能以 Int.max 表示读到末尾。
    func streamRange(requested: Int64, current: Int64, length: Int, toEnd: Bool) throws -> Range<Int64> {
        guard size > 0, requested >= 0, toEnd || length >= 0 else { throw SMBError.unreadable }
        let start = min(requested, size)
        let end = toEnd ? size : start + min(Int64(length), size - start)
        return min(end, max(start, current))..<end
    }

    var version: String { "\(path)\0\(size)\0\(modified?.timeIntervalSince1970 ?? 0)" }
    var symbol: String {
        if directory { return "folder.fill" }
        if photo { return "photo" }
        if movie { return "film" }
        if sound { return "waveform" }
        if ext == "pdf" { return "doc.richtext" }
        return "doc.text"
    }
}
