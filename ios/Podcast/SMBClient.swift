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
    private static let query: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "com.yangqian.podcast.smb",
        kSecAttrAccount as String: "lastConnection"
    ]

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
    case address, keychain, tooLarge, unreadable, access
    var errorDescription: String? {
        switch self {
        case .access: return "未能登录或打开共享。请使用 Mac 短用户名和开机密码，并在 Mac「文件共享 → 选项」中确认该账号可通过 SMB 登录。也可以从系统「文件」选取已连接的目录。"
        case .address: return "请填写 Mac 的主机名、IP 地址或 smb://主机/共享名。"
        case .keychain: return "无法更新钥匙串，请解锁设备后重试。"
        case .tooLarge: return "文件过大，无法在手机上安全预览。"
        case .unreadable: return "无法读取这个文件，请刷新目录后重试。"
        }
    }
}

// 只在浏览所选目录期间持有系统授权。离开后释放，不保存书签。
final class PickedFolder {
    let url: URL

    init(_ url: URL) throws {
        guard url.startAccessingSecurityScopedResource() else { throw CocoaError(.fileReadNoPermission) }
        self.url = url
    }

    deinit { url.stopAccessingSecurityScopedResource() }

    func coordinated<T>(_ path: String, _ read: (URL) throws -> T) throws -> T {
        let file = path == "/" ? url : url.appendingPathComponent(String(path.dropFirst()))
        var error: NSError?
        var result: Result<T, Error>?
        NSFileCoordinator().coordinate(readingItemAt: file, options: [], error: &error) { location in
            result = Result { try read(location) }
        }
        if let error { throw error }
        guard let result else { throw SMBError.unreadable }
        return try result.get()
    }

    func list(_ path: String) throws -> [SMBEntry] {
        try coordinated(path) { location in
            let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey]
            let contents = try FileManager.default.contentsOfDirectory(at: location,
                includingPropertiesForKeys: Array(keys), options: .skipsHiddenFiles)
            return contents.compactMap { file in
                guard let values = try? file.resourceValues(forKeys: keys), values.isSymbolicLink != true else { return nil }
                let name = file.lastPathComponent
                return SMBEntry(name: name, path: (path as NSString).appendingPathComponent(name),
                                directory: values.isDirectory == true, size: Int64(values.fileSize ?? 0),
                                modified: values.contentModificationDate)
            }
        }
    }
}

struct SMBFolder {
    enum Source {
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
        switch source {
        case .smb(let manager):
            // 视频已分段读取。大图单次请求可能达几十 MB，利用 SMB 的分段进度回调提前停读。
            guard range.count > 512 * 1024 else {
                return try await manager.contents(atPath: item.path, range: range)
            }
            // 回调在库自己的队列上，Task.isCancelled 无法取得发起方的取消状态。
            let progress = Progress(totalUnitCount: Int64(range.count))
            return try await withTaskCancellationHandler {
                let data = try await manager.contents(atPath: item.path, range: range) { _, _ in
                    !progress.isCancelled
                }
                // AMSMB2 提前停止时返回已读部分，不能把它交给解码器。
                try Task.checkCancellation()
                return data
            } onCancel: {
                progress.cancel()
            }
        case .picked(let folder):
            return try folder.coordinated(item.path) { url in
                let handle = try FileHandle(forReadingFrom: url)
                defer { try? handle.close() }
                try handle.seek(toOffset: UInt64(range.lowerBound))
                return try handle.read(upToCount: range.count) ?? Data()
            }
        }
    }

    func download(_ item: SMBEntry, to target: URL) async throws {
        switch source {
        case .smb(let manager):
            try await manager.downloadItem(atPath: item.path, to: target, progress: nil)
        case .picked(let folder):
            try folder.coordinated(item.path) { try FileManager.default.copyItem(at: $0, to: target) }
        }
    }

    func list(alreadyConnected: Bool = false) async throws -> [SMBEntry] {
        switch source {
        case .picked(let folder): return try folder.list(path)
        case .smb(let manager): return try await listShare(manager, alreadyConnected: alreadyConnected)
        }
    }

    private func listShare(_ manager: SMB2Manager, alreadyConnected: Bool) async throws -> [SMBEntry] {
        if share.isEmpty {
            return try await manager.listShares().map {
                SMBEntry(name: $0.name, path: $0.name, directory: true)
            }
        }
        if !alreadyConnected {
            do { try await manager.connectShare(name: share) }
            catch let error as POSIXError where [.EPERM, .EACCES].contains(error.code) {
                throw SMBError.access
            }
        }
        try Task.checkCancellation()
        let entries = try await manager.contentsOfDirectory(atPath: path)
        return entries.compactMap { values in
            guard let name = values[.nameKey] as? String, !name.isEmpty, !name.hasPrefix("."),
                  !name.contains("/"), !name.contains("\\") else { return nil }
            return SMBEntry(name: name, path: (path as NSString).appendingPathComponent(name),
                            directory: (values[.isDirectoryKey] as? NSNumber)?.boolValue == true,
                            size: (values[.fileSizeKey] as? NSNumber)?.int64Value ?? 0,
                            modified: values[.contentModificationDateKey] as? Date)
        }
    }
}

struct SMBEntry: Identifiable {
    let name: String
    let path: String
    let directory: Bool
    let size: Int64
    let modified: Date?
    let ext: String
    let type: UTType
    let photo: Bool
    let movie: Bool
    var id: String { path }
    var sound: Bool { !directory && type.conforms(to: .audio) }
    var visibleByDefault: Bool { directory || photo || movie || ext == "pdf" }

    // 在后台读取目录时分类，避免每次搜索、布局时重复推断文件类型。
    init(name: String, path: String, directory: Bool, size: Int64 = 0, modified: Date? = nil) {
        self.name = name
        self.path = path
        self.directory = directory
        self.size = size
        self.modified = modified
        ext = directory ? "" : (name as NSString).pathExtension.lowercased()
        type = directory ? .folder : (UTType(filenameExtension: ext) ?? .data)
        photo = type.conforms(to: .image) || ["avif", "webp"].contains(ext)
        movie = type.conforms(to: .movie) || type.conforms(to: .video)
            || ["mkv", "avi", "webm", "flv", "m2ts", "mts", "wmv"].contains(ext)
    }
    static func newestFirst(_ lhs: SMBEntry, _ rhs: SMBEntry) -> Bool {
        let left = lhs.modified ?? .distantPast
        let right = rhs.modified ?? .distantPast
        if left != right { return left > right }
        return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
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
