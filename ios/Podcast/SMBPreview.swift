import SwiftUI
@preconcurrency import AVFoundation
import AVKit
import QuickLook
import PDFKit
import ImageIO
import CryptoKit

// AVFoundation 给出偏移量和长度。拖动进度条时，立即终止旧请求的后续分段。
private final class SMBStream: NSObject, @preconcurrency AVAssetResourceLoaderDelegate {
    let asset: AVURLAsset
    private let folder: SMBFolder
    private let item: SMBEntry
    // resourceLoader 的回调队列固定为 .main，读任务也在主线程登记和移除。
    @MainActor private var reads: [ObjectIdentifier: Task<Void, Never>] = [:]

    init(_ folder: SMBFolder, _ item: SMBEntry) {
        self.folder = folder
        self.item = item
        asset = AVURLAsset(url: URL(string: "podcast-smb://local/")!.appendingPathComponent(item.name))
        super.init()
        asset.resourceLoader.setDelegate(self, queue: .main)
    }

    @MainActor func resourceLoader(_ resourceLoader: AVAssetResourceLoader,
                        shouldWaitForLoadingOfRequestedResource request: AVAssetResourceLoadingRequest) -> Bool {
        guard item.size > 0 else { request.finishLoading(with: SMBError.unreadable); return true }
        if let info = request.contentInformationRequest {
            info.contentLength = item.size
            info.contentType = item.type.identifier
            info.isByteRangeAccessSupported = true
        }
        guard let data = request.dataRequest else { request.finishLoading(); return true }
        let key = ObjectIdentifier(request)
        reads[key] = Task { @MainActor [weak self, folder, item] in
            defer { self?.reads[key] = nil }
            do {
                let window = try item.streamRange(requested: data.requestedOffset, current: data.currentOffset,
                                                  length: data.requestedLength, toEnd: data.requestsAllDataToEndOfResource)
                var offset = window.lowerBound
                let end = window.upperBound
                while offset < end {
                    try Task.checkCancellation()
                    let range = offset..<(offset + min(512 * 1024, end - offset))
                    let piece: Data = try await folder.read(item, range: range)
                    guard !request.isCancelled else { return }
                    try Task.checkCancellation()
                    guard !piece.isEmpty else { throw SMBError.unreadable }
                    data.respond(with: piece)
                    offset += Int64(piece.count)
                }
                if !request.isCancelled { request.finishLoading() }
            } catch {
                if !request.isCancelled { request.finishLoading(with: error) }
            }
        }
        return true
    }

    @MainActor func resourceLoader(_ resourceLoader: AVAssetResourceLoader, didCancel request: AVAssetResourceLoadingRequest) {
        reads.removeValue(forKey: ObjectIdentifier(request))?.cancel()
    }

    deinit { for read in reads.values { read.cancel() } }

    func poster() async throws -> UIImage {
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 480, height: 480)
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                generator.generateCGImagesAsynchronously(forTimes: [NSValue(time: .zero)]) {
                    [generator] _, image, _, _, error in
                    _ = generator
                    if let image { continuation.resume(returning: UIImage(cgImage: image)) }
                    else { continuation.resume(throwing: error ?? SMBError.unreadable) }
                }
            }
        } onCancel: { generator.cancelAllCGImageGeneration() }
    }
}

private func photoImage(_ folder: SMBFolder, _ item: SMBEntry, pixels: Int) async throws -> UIImage {
    func decode(_ data: Data, embedded: Bool) -> UIImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            // 全屏查看时从原始图像降采样，不能沿用文件自带的小尺寸 EXIF 预览。
            kCGImageSourceCreateThumbnailFromImageAlways: !embedded,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: pixels
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        return UIImage(cgImage: cg)
    }
    // 先尝试 JPEG 的 EXIF 内嵌缩略图。未命中时只读余下部分，不重复下载文件头。
    var prefix = Data()
    if pixels <= 480, item.mayHaveEmbeddedPhoto {
        prefix = try await folder.read(item, range: 0..<131072)
        try Task.checkCancellation()
        if let image = decode(prefix, embedded: true) { return image }
    }
    let data = try await folder.photoData(item, prefix: prefix)
    try Task.checkCancellation()
    guard let image = decode(data, embedded: false) else { throw SMBError.unreadable }
    return image
}

// 内存只属于当前浏览会话。空封面也有记录，避免重复枚举没有照片的目录。
final class SMBThumbnail: Sendable {
    let key: String
    let image: UIImage?
    init(_ key: String, _ image: UIImage?) {
        self.key = key
        self.image = image
    }
}

// 唯一的可变状态由支持并发访问的 NSCache 管理。
final class SMBThumbnailMemory: @unchecked Sendable {
    let session = UUID().uuidString
    private let images = NSCache<NSString, SMBThumbnail>()

    init() {
        images.totalCostLimit = 64 * 1024 * 1024
        images.countLimit = 600
    }

    func get(_ key: String) -> SMBThumbnail? { images.object(forKey: key as NSString) }

    func remove(_ key: String) { images.removeObject(forKey: key as NSString) }

    func insert(_ value: SMBThumbnail) {
        let pixels = value.image?.cgImage
        let cost = (pixels?.bytesPerRow ?? 0) * (pixels?.height ?? 0)
        images.setObject(value, forKey: value.key as NSString, cost: cost)
    }
}

extension SMBFolder {
    func thumbnailKey(_ item: SMBEntry) -> String {
        // 保持旧版文件缓存的键名，目录封面另存一份，按目录修改时间失效。
        (item.directory ? "folder-newest\0" : "") + identity + "\0" + share + "\0" + item.version
    }
}

actor SMBThumbnails {
    static let shared = SMBThumbnails()
    typealias Loader = @Sendable (SMBFolder, SMBEntry, String, URL) async -> SMBThumbnail?
    private let load: Loader
    private static let noMedia = Data("no-photo-video-or-pdf".utf8)
    private let directory = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("SMBThumbnails", isDirectory: true)

    init(load: @escaping Loader = { await SMBThumbnails.generate($0, $1, key: $2, in: $3) }) {
        self.load = load
    }

    private final class Request {
        let folder: SMBFolder
        let item: SMBEntry
        let key: String
        var work: Task<Void, Never>?
        var waiters: [UUID: (continuation: CheckedContinuation<SMBThumbnail?, Never>, visible: Bool)] = [:]
        var visible: Bool { waiters.values.contains { $0.visible } }

        init(_ folder: SMBFolder, _ item: SMBEntry, _ key: String) {
            self.folder = folder
            self.item = item
            self.key = key
        }
    }

    private var requests: [String: Request] = [:]
    private var pending: [String] = []
    private var refreshing: [String: Task<Void, Never>] = [:]
    private var active = 0
    private var writes = 0
    private var generation = 0

    private static func digest(_ key: String) -> String {
        let digits = Array("0123456789abcdef".utf8)
        var result: [UInt8] = []
        result.reserveCapacity(64)
        for byte in SHA256.hash(data: Data(key.utf8)) {
            result.append(digits[Int(byte >> 4)])
            result.append(digits[Int(byte & 15)])
        }
        return String(decoding: result, as: UTF8.self)
    }

    private func cacheDirectory(_ identity: String) -> URL {
        directory.appendingPathComponent(Self.digest(identity), isDirectory: true)
    }

    // 磁盘读取和 JPEG 解码在后台完成，不占用 SMB 的并发名额。
    private static func local(_ folder: SMBFolder, _ key: String, in location: URL) async -> SMBThumbnail? {
        if let value = folder.thumbnails.get(key) { return value }
        guard folder.cache, !Task.isCancelled else { return nil }
        let url = location.appendingPathComponent(digest(key))
        guard let data = try? Data(contentsOf: url) else { return nil }
        // 旧版的空目录标记未检查 PDF，仅复用新版标记。
        if data == noMedia { return SMBThumbnail(key, nil) }
        guard !data.isEmpty else { return nil }
        guard let image = UIImage(data: data) else { return nil }
        return SMBThumbnail(key, image.preparingForDisplay() ?? image)
    }

    func prefetch(_ folder: SMBFolder, in items: [SMBEntry], after index: Int, columns: Int, rows: Int) async {
        // 从近到远串行预取，相邻格子重叠的部分复用同一请求或内存缓存。
        let stamp = generation
        for row in 1...rows {
            let next = index + row * columns
            guard next < items.count, stamp == generation, !Task.isCancelled else { return }
            let item = items[next]
            guard item.visibleByDefault else { continue }
            _ = await image(folder, item, key: folder.thumbnailKey(item), prefetch: true)
        }
    }

    func image(_ folder: SMBFolder, _ item: SMBEntry, key: String, prefetch: Bool = false) async -> SMBThumbnail? {
        let session = folder.thumbnails.session
        if item.directory, let cleanup = refreshing[session] {
            let stamp = generation
            await cleanup.value
            guard stamp == generation else { return nil }
        }
        guard !Task.isCancelled else { return nil }
        if let hit = folder.thumbnails.get(key) { return hit }
        let id = session + key
        let waiter = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if let request = requests[id] {
                    request.waiters[waiter] = (continuation, !prefetch)
                    if !prefetch, request.work == nil { startNext() }
                } else {
                    let request = Request(folder, item, key)
                    request.waiters[waiter] = (continuation, !prefetch)
                    requests[id] = request
                    enqueue(id, request)
                }
            }
        } onCancel: {
            Task { await self.cancel(id, waiter) }
        }
    }

    // 先登记请求再查磁盘，使并发请求共享解码，也能在刷新或忘记连接时丢弃旧结果。
    private func enqueue(_ id: String, _ request: Request) {
        guard request.folder.cache else {
            pending.append(id)
            startNext()
            return
        }
        request.work = Task {
            let location = cacheDirectory(request.folder.identity)
            let value = await Self.local(request.folder, request.key, in: location)
            guard requests[id] === request else { return }
            request.work = nil
            if value != nil || request.waiters.isEmpty {
                complete(id, request, value)
            } else {
                pending.append(id)
                startNext()
            }
        }
    }

    private func complete(_ id: String, _ request: Request, _ value: SMBThumbnail?) {
        requests[id] = nil
        if let value { request.folder.thumbnails.insert(value) }
        for waiter in request.waiters.values { waiter.continuation.resume(returning: value) }
        request.waiters.removeAll()
    }

    private func cancel(_ id: String, _ waiter: UUID) {
        guard let request = requests[id] else { return }
        request.waiters.removeValue(forKey: waiter)?.continuation.resume(returning: nil)
        guard request.waiters.isEmpty else { return }
        if request.work == nil {
            requests[id] = nil
            pending.removeAll { $0 == id }
        } else {
            // 给短距离回滚留出复用窗口，滑远后让大图和视频及时释放读取名额。
            Task {
                try? await Task.sleep(nanoseconds: 150_000_000)
                guard requests[id] === request, request.waiters.isEmpty else { return }
                requests[id] = nil
                request.work?.cancel()
            }
        }
    }

    private func startNext() {
        while active < 3 && !pending.isEmpty {
            // 已进入视野的请求随时提级，预取最多占两个名额。
            let visible = pending.firstIndex { requests[$0]?.visible == true }
            guard visible != nil || active < 2 else { return }
            let id = pending.remove(at: visible ?? pending.startIndex)
            guard let request = requests[id] else { continue }
            active += 1
            request.work = Task {
                let value = await load(request.folder, request.item, request.key, cacheDirectory(request.folder.identity))
                active -= 1
                startNext()
                guard requests[id] === request else { return }
                complete(id, request, value)
                if let value, request.folder.cache {
                    let stamp = generation
                    let data = await Self.encoded(value, item: request.item)
                    if stamp == generation, let data { save(data, for: request) }
                }
            }
        }
    }

    // 照片优先，其次视频，只有文档时用 PDF 首页。每类最多保留最新四项。
    static func coverCandidates(_ entries: [SMBEntry]) -> [SMBEntry] {
        var photos: [SMBEntry] = [], movies: [SMBEntry] = [], documents: [SMBEntry] = []
        func add(_ entry: SMBEntry, to candidates: inout [SMBEntry]) {
            if candidates.count == 4, !SMBEntry.newestFirst(entry, candidates[3]) { return }
            let index = candidates.firstIndex { SMBEntry.newestFirst(entry, $0) } ?? candidates.count
            candidates.insert(entry, at: index)
            if candidates.count > 4 { candidates.removeLast() }
        }
        for entry in entries where entry.size > 0 {
            // 空占位或超过解码上限的原图不能挤掉真正能显示的封面。
            if entry.photo {
                if entry.size <= SMBPreviewTransfer.maxPhotoSize || entry.mayHaveEmbeddedPhoto {
                    add(entry, to: &photos)
                }
            } else if photos.isEmpty && entry.movie { add(entry, to: &movies) }
            else if photos.isEmpty && movies.isEmpty && entry.ext == "pdf" { add(entry, to: &documents) }
        }
        if !photos.isEmpty { return photos }
        return movies.isEmpty ? documents : movies
    }

    private static func generate(_ folder: SMBFolder, _ item: SMBEntry, key: String, in location: URL) async -> SMBThumbnail? {
        guard !Task.isCancelled else { return nil }
        if let hit = folder.thumbnails.get(key) { return hit }
        if item.directory {
            let child = folder.child(item)
            // 父目录已连上该共享，无需为每张封面再做一次网络握手。
            guard let entries = try? await child.list(alreadyConnected: !folder.share.isEmpty) else { return nil }
            guard !Task.isCancelled else { return nil }
            let candidates = coverCandidates(entries)
            if candidates.isEmpty {
                // 占位文件可能还在同步，目录修改时间未必会在内容到齐后更新。
                if entries.contains(where: { !$0.directory && $0.visibleByDefault }) { return nil }
                return SMBThumbnail(key, nil)
            }
            for entry in candidates {
                guard !Task.isCancelled else { return nil }
                let childKey = child.thumbnailKey(entry)
                if let cached = await local(child, childKey, in: location), let image = cached.image {
                    guard !Task.isCancelled else { return nil }
                    child.thumbnails.insert(cached)
                    return SMBThumbnail(key, image)
                }
                if let image = await mediaImage(child, entry) {
                    guard !Task.isCancelled else { return nil }
                    child.thumbnails.insert(SMBThumbnail(childKey, image))
                    return SMBThumbnail(key, image)
                }
            }
            return nil
        }
        guard let image = await mediaImage(folder, item) else { return nil }
        return SMBThumbnail(key, image)
    }

    private static func mediaImage(_ folder: SMBFolder, _ item: SMBEntry) async -> UIImage? {
        let image: UIImage?
        if item.movie {
            let stream = SMBStream(folder, item)
            image = try? await stream.poster()
            withExtendedLifetime(stream) {}
        } else if item.ext == "pdf" {
            image = await PDFCoverSource(folder, item).thumbnail()
        } else {
            image = try? await photoImage(folder, item, pixels: 420)
        }
        return image
    }

    private static func encoded(_ value: SMBThumbnail, item: SMBEntry) async -> Data? {
        // 缺少修改日期的共享根目录只在本次会话缓存封面。
        if item.directory && item.modified == nil { return nil }
        if let image = value.image { return image.jpegData(compressionQuality: 0.8) }
        return noMedia
    }

    private func save(_ data: Data, for request: Request) {
        let location = cacheDirectory(request.folder.identity)
        let url = location.appendingPathComponent(Self.digest(request.key))
        try? FileManager.default.createDirectory(at: location, withIntermediateDirectories: true)
        try? data.write(to: url, options: [.atomic, .completeFileProtection])
        writes += 1
        if writes % 100 == 0 || writes == 1 {
            Task.detached(priority: .utility) { [directory] in Self.trim(directory) }
        }
    }

    private static func trim(_ directory: URL) {
        let keys: Set<URLResourceKey> = [.contentModificationDateKey, .fileSizeKey]
        guard let urls = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: Array(keys)) else { return }
        let files = urls.compactMap { $0 as? URL }.filter { !$0.hasDirectoryPath }
            .map { ($0, try? $0.resourceValues(forKeys: keys)) }
        var total = 0
        for (url, info) in files.sorted(by: {
            ($0.1?.contentModificationDate ?? .distantPast) > ($1.1?.contentModificationDate ?? .distantPast)
        }) {
            total += max(4096, info?.fileSize ?? 0)
            if total > 128 * 1024 * 1024 { try? FileManager.default.removeItem(at: url) }
        }
    }

    // 原地覆盖图片时，父目录修改时间可能不变。菜单刷新时重新选取封面。
    func refreshCovers(_ folder: SMBFolder, _ entries: [SMBEntry]) async {
        // 老的目录枚举、解码和磁盘写入不能在刷新完成后把旧封面放回来。
        invalidate { request in
            request.item.directory && request.folder.thumbnails === folder.thumbnails
                && request.folder.share == folder.share && request.folder.path == folder.path
        }
        let directory = cacheDirectory(folder.identity)
        let session = folder.thumbnails.session
        let previous = refreshing[session]
        let cleanup = Task.detached(priority: .userInitiated) {
            await previous?.value
            for item in entries where item.directory {
                let key = folder.thumbnailKey(item)
                folder.thumbnails.remove(key)
                if folder.cache {
                    try? FileManager.default.removeItem(at: directory.appendingPathComponent(Self.digest(key)))
                }
            }
        }
        refreshing[session] = cleanup
        await cleanup.value
        if refreshing[session] == cleanup { refreshing[session] = nil }
    }

    private func invalidate(_ matches: (Request) -> Bool) {
        generation += 1
        for (key, request) in requests where matches(request) {
            request.work?.cancel()
            complete(key, request, nil)
        }
        pending.removeAll { requests[$0] == nil }
    }

    func clear(_ id: String) {
        invalidate { $0.folder.identity == id }
        try? FileManager.default.removeItem(at: cacheDirectory(id))
    }
}

// 临时文件与本次预览同寿命。下载失败、取消或 PDF 解析失败都会清理已写入的部分。
final class SMBPreviewDocument {
    let url: URL
    let pdf: PDFDocument?
    private let directory: URL

    init(_ item: SMBEntry, download: (URL) async throws -> Void) async throws {
        try Task.checkCancellation()
        guard !item.directory, !item.name.isEmpty, item.name != ".", item.name != "..",
              !item.name.contains("/"), !item.name.contains("\0") else { throw SMBError.unreadable }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let file = dir.appendingPathComponent(item.name)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        do {
            try await download(file)
            try Task.checkCancellation()
            if item.ext == "pdf" {
                guard let document = PDFDocument(url: file), document.isLocked || document.pageCount > 0 else {
                    throw SMBError.invalidPDF
                }
                pdf = document
            } else {
                pdf = nil
            }
            try Task.checkCancellation()
            directory = dir
            url = file
        } catch {
            try? FileManager.default.removeItem(at: dir)
            throw error
        }
    }

    deinit { try? FileManager.default.removeItem(at: directory) }
}

private struct SMBPreviewFailure {
    let text: String
    var retry = true

    static func opening(_ error: Error) -> Self {
        switch error {
        case SMBError.tooLarge, SMBError.invalidPDF, SMBError.access:
            return Self(text: error.localizedDescription, retry: false)
        default:
            return Self(text: error.localizedDescription)
        }
    }
}

struct SMBPreview: View {
    let folder: SMBFolder
    let item: SMBEntry
    let siblings: [SMBEntry]
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var library: Library
    @StateObject private var orientation = MovieOrientation()
    @State private var speed: Float = 1
    @State private var page: Int
    @State private var zoomedPages: Set<Int> = []
    @State private var stream: SMBStream?
    @State private var player: AVPlayer?
    @State private var document: SMBPreviewDocument?
    @State private var attempt = 0
    @State private var pdfControls = false
    @AppStorage("smb.pdf.dark") private var pdfDark = false
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var failure: SMBPreviewFailure?

    init(folder: SMBFolder, item: SMBEntry, visible: [SMBEntry]) {
        self.folder = folder
        self.item = item
        siblings = item.movie ? visible.filter(\.movie) : (item.photo ? visible.filter(\.photo) : [])
        _page = State(initialValue: siblings.firstIndex { $0.id == item.id } ?? 0)
    }

    var body: some View {
        ZStack {
            if let failure {
                VStack(spacing: 18) {
                    Text(failure.text).multilineTextAlignment(.center)
                    if failure.retry { Button("重试") { attempt += 1 }.buttonStyle(.bordered) }
                    if item.ext != "pdf" { Button("返回文件列表") { dismiss() } }
                }.padding()
            } else if item.photo {
                TabView(selection: $page) {
                    ForEach(siblings.indices, id: \.self) { index in
                        SMBPhoto(folder: folder, item: siblings[index]) { zoomed in
                            if zoomed { zoomedPages.insert(index) }
                            else { zoomedPages.remove(index) }
                        }.tag(index)
                    }
                }.tabViewStyle(.page(indexDisplayMode: .never)).ignoresSafeArea()
            } else if let player, let playingItem = player.currentItem {
                Group {
                    if item.movie {
                        SMBMoviePlayer(player: player, entry: currentMovie, folder: folder,
                                       before: movie(at: page - 1), after: movie(at: page + 1),
                                       orientation: orientation, speed: $speed, step: stepMovie) { dismiss() }
                    } else { VideoPlayer(player: player) }
                }
                    .onReceive(playingItem.publisher(for: \.status).receive(on: DispatchQueue.main)) { status in
                        guard self.player === player, playingItem === player.currentItem, status == .failed else { return }
                        failure = SMBPreviewFailure(text: playingItem.error?.localizedDescription ?? "无法播放这个格式。")
                        stopPlayback()
                    }
                    .onReceive(NotificationCenter.default.publisher(for: .AVPlayerItemFailedToPlayToEndTime,
                                                                    object: playingItem).receive(on: DispatchQueue.main)) { _ in
                        guard self.player === player, playingItem === player.currentItem else { return }
                        failure = SMBPreviewFailure(text: "播放中断，请检查网络后重试。")
                        stopPlayback()
                    }
                    .id(ObjectIdentifier(player))
            } else if let document, document.pdf != nil {
                SMBPDFView(file: document) { pdfControls.toggle() }
                    // 以 0.5 为中心反转 RGB，再转回色相。保持同一个 PDFView 的页码和缩放。
                    .contrast(pdfDark ? -1 : 1)
                    .hueRotation(.degrees(pdfDark ? 180 : 0))
                    .ignoresSafeArea()
            } else if let document {
                SMBQuickLook(file: document)
            } else {
                ProgressView("正在打开…")
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.black.ignoresSafeArea())
        .statusBar(hidden: true)
        .contentShape(Rectangle())
        .simultaneousGesture(DragGesture(minimumDistance: 18).onEnded { drag in
            if item.movie && (player != nil || failure != nil) {
                if failure != nil {
                    finishMovieDrag(drag.translation, step: stepMovie) { dismiss() }
                }
                return
            }
            let dx = drag.translation.width, dy = drag.translation.height
            guard !zoomedPages.contains(page) else { return }
            if drag.startLocation.x < 24, dx > 80, dx > abs(dy) * 1.5 {
                dismiss()
                return
            }
            guard dy > 85, dy > abs(dx) * 1.5 else { return }
            if document == nil || drag.startLocation.y < 80 { dismiss() }
        })
        .overlay(alignment: .top) {
            if item.ext == "pdf" && (document == nil || pdfControls || voiceOver) {
                HStack {
                    Button { dismiss() } label: {
                        Image(systemName: "chevron.backward").frame(width: 44, height: 44)
                            .background(.black.opacity(0.65), in: Circle())
                    }
                    .accessibilityLabel("返回文件列表")
                    .accessibilityIdentifier("smb.pdf.back")
                    Spacer()
                    if document != nil {
                        Button { pdfDark.toggle() } label: {
                            Image(systemName: pdfDark ? "sun.max.fill" : "moon.fill")
                                .frame(width: 44, height: 44)
                                .background(.black.opacity(0.65), in: Circle())
                        }
                        .accessibilityLabel(pdfDark ? "切换到浅色模式" : "切换到深色模式")
                        .accessibilityIdentifier("smb.pdf.theme")
                    }
                }
                .buttonStyle(.plain).font(.body.weight(.semibold))
                .padding(.horizontal, 14).padding(.top, 8)
                .transition(.opacity)
            }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: pdfControls)
        .accessibilityAction(.escape) { dismiss() }
        .preferredColorScheme(.dark).foregroundColor(.white)
        .task(id: attempt) { await open() }
        .onDisappear {
            orientation.restore()
            stopPlayback()
            document = nil
        }
    }

    private func movie(at index: Int) -> SMBEntry? {
        siblings.indices.contains(index) ? siblings[index] : nil
    }

    private var currentMovie: SMBEntry { movie(at: page) ?? item }

    private func stepMovie(_ direction: Int) {
        let next = page + direction
        guard siblings.indices.contains(next) else { return }
        page = next
        play(siblings[next])
    }

    private func play(_ entry: SMBEntry) {
        player?.pause()
        player?.replaceCurrentItem(with: nil)
        failure = nil
        let source = SMBStream(folder, entry)
        stream = source
        let next = AVPlayer(playerItem: AVPlayerItem(asset: source.asset))
        library.player.prepareVideo(next)
        player = next
        if speed == 1 { next.play() } else { next.playImmediately(atRate: speed) }
    }

    private func stopPlayback() {
        guard let previous = player else { return }
        player = nil
        previous.pause()
        previous.replaceCurrentItem(with: nil)
        library.player.finishVideo(previous)
        stream = nil
    }

    private func open() async {
        guard !item.photo, !Task.isCancelled else { return }
        failure = nil
        do {
            if attempt > 0 { try await folder.reconnect() }
            try Task.checkCancellation()
            if item.movie || item.sound {
                play(item.movie ? currentMovie : item)
                return
            }
            let opened = try await SMBPreviewDocument(item) { @Sendable [folder] url in
                try await folder.download(item, to: url)
            }
            try Task.checkCancellation()
            if opened.pdf == nil && !QLPreviewController.canPreview(opened.url as NSURL) {
                failure = SMBPreviewFailure(text: "系统暂不支持预览这个格式。", retry: false)
                return
            }
            document = opened
        } catch {
            if !Task.isCancelled { failure = .opening(error) }
        }
    }
}

private func finishMovieDrag(_ delta: CGSize, step: (Int) -> Void, close: () -> Void) {
    let dx = delta.width, dy = delta.height
    if abs(dx) > 60, abs(dx) > abs(dy) * 1.4 {
        step(dx < 0 ? 1 : -1)
    } else if dy > 85, dy > abs(dx) * 1.5 {
        close()
    }
}

// 方向属于本次预览，切换文件时不随 AVPlayer 重建。只操作画布所在的窗口。
@MainActor
private final class MovieOrientation: ObservableObject {
    weak var window: UIWindow?
    @Published private(set) var manualLandscape: Bool?
    private var original: UIInterfaceOrientationMask?
    private var pending: Task<Void, Never>?

    func turn(landscape: Bool) {
        pending?.cancel()
        if manualLandscape != nil {
            manualLandscape = nil
            return
        }
        guard #available(iOS 16, *), let scene = window?.windowScene else {
            manualLandscape = landscape
            return
        }
        let target: UIInterfaceOrientationMask = landscape ? .landscape : .portrait
        if original == nil {
            original = scene.interfaceOrientation.isLandscape ? .landscape : .portrait
        }
        scene.requestGeometryUpdate(.iOS(interfaceOrientations: target)) { _ in }
        // 方向锁定或系统拒绝旋转时，在当前播放器内转动画面和控制层。
        pending = Task { [weak self, weak scene] in
            do { try await Task.sleep(nanoseconds: 650_000_000) } catch { return }
            guard let scene, scene.interfaceOrientation.isLandscape != landscape else { return }
            self?.manualLandscape = landscape
        }
    }

    func restore() {
        pending?.cancel()
        if #available(iOS 16, *), let scene = window?.windowScene, let original {
            scene.requestGeometryUpdate(.iOS(interfaceOrientations: original)) { _ in }
        }
        original = nil
    }
}

private struct MovieSystemOverlays: ViewModifier {
    let controls: Bool

    @ViewBuilder func body(content: Content) -> some View {
        if #available(iOS 16, *) {
            content.persistentSystemOverlays(controls ? .automatic : .hidden)
        } else {
            content
        }
    }
}

// 旋转、缩放和拖动只改变布局，保留同一个播放器和播放位置。
private struct SMBMoviePlayer: View {
    let player: AVPlayer
    let entry: SMBEntry
    let folder: SMBFolder
    let before: SMBEntry?
    let after: SMBEntry?
    @ObservedObject var orientation: MovieOrientation
    @Binding var speed: Float
    let step: (Int) -> Void
    let close: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @State private var controls = true
    @State private var playing = true
    @State private var elapsed = 0.0
    @State private var duration = 0.0
    @State private var scrubbing = false
    @State private var seekID: UUID?
    @State private var lastTouch = Date()
    @State private var choosingSpeed = false
    @State private var ended = false
    @State private var manuallyPaused = false
    @State private var waiting = true
    @State private var spinner = false
    @State private var zoomed = false
    @State private var zoomCommand = 0
    @AppStorage("smbLoopMovie") private var loop = true
    @AppStorage("smb.video.leveling") private var leveling = true
    @State private var audioGain = PlaybackGain()

    var body: some View {
        GeometryReader { proxy in
            let size = proxy.size
            let wide = size.width > size.height
            let landscape = orientation.manualLandscape ?? wide
            let rotated = landscape != wide
            surface(landscape: landscape)
                .frame(width: rotated ? size.height : size.width, height: rotated ? size.width : size.height)
                .rotationEffect(.degrees(rotated ? (landscape ? 90 : -90) : 0))
                .position(x: size.width / 2, y: size.height / 2)
                .animation(reduceMotion ? nil : .easeInOut(duration: 0.27), value: orientation.manualLandscape)
        }
        .modifier(MovieSystemOverlays(controls: controls))
        .task(id: leveling) {
            // 关闭时让原声通过，重新开启时复用当前视频的音频回调。
            audioGain.update(leveling ? .leveling : .fixed(1))
            if leveling { await audioGain.install(on: player) }
        }
        .onReceive(player.publisher(for: \.rate).receive(on: DispatchQueue.main)) { playing = $0 != 0 }
        .onReceive(player.publisher(for: \.timeControlStatus).receive(on: DispatchQueue.main)) { status in
            waiting = status == .waitingToPlayAtSpecifiedRate
        }
        .task(id: waiting) {
            spinner = false
            guard waiting else { return }
            do { try await Task.sleep(nanoseconds: 350_000_000) } catch { return }
            spinner = true
        }
        .onReceive(NotificationCenter.default.publisher(for: .AVPlayerItemDidPlayToEndTime,
                                                         object: player.currentItem)
            .receive(on: DispatchQueue.main)) { notification in
            guard let item = notification.object as? AVPlayerItem, item === player.currentItem else { return }
            if loop && !manuallyPaused && !scrubbing && seekID == nil {
                elapsed = 0
                player.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero)
                player.playImmediately(atRate: speed)
            } else {
                ended = true
                controls = true
            }
        }
    }

    private func surface(landscape: Bool) -> some View {
        ZStack {
            VideoCanvas(player: player, folder: folder, entry: entry, before: before, after: after,
                        orientation: orientation, zoomCommand: zoomCommand, zoomed: $zoomed,
                        step: step, close: close) {
                lastTouch = Date()
                controls.toggle()
            }.ignoresSafeArea()
            if spinner { ProgressView().tint(.white).allowsHitTesting(false) }
            if controls {
                VStack(spacing: 0) {
                    HStack(spacing: 0) {
                        TimelineView(.everyMinute) { context in
                            Text(context.date, style: .time)
                                .font(.body.weight(.semibold)).monospacedDigit()
                                .padding(.horizontal, 12).frame(height: 36)
                                .background(.black.opacity(0.46), in: Capsule())
                                .accessibilityIdentifier("smb.video.clock")
                        }.allowsHitTesting(false)
                        Spacer(minLength: 0)
                        HStack(spacing: 0) {
                            Button {
                                lastTouch = Date()
                                zoomCommand += 1
                            } label: {
                                Image(systemName: zoomed ? "rectangle.compress.vertical" : "aspectratio")
                                    .frame(width: 44, height: 44).contentShape(Rectangle())
                            }
                            .accessibilityLabel(zoomed ? "恢复适屏" : "铺满屏幕")
                            .accessibilityIdentifier("smb.video.fit")
                            Button {
                                lastTouch = Date()
                                leveling.toggle()
                            } label: {
                                Text("音量均衡")
                                    .font(.system(size: 13, weight: .semibold)).fixedSize()
                                    .foregroundColor(leveling ? .black : .white.opacity(0.75))
                                    .padding(.horizontal, 8).frame(height: 28)
                                    .background(leveling ? Color.white : .clear, in: Capsule())
                                    .frame(height: 44).contentShape(Rectangle())
                            }
                            .accessibilityValue(leveling ? "已开启" : "已关闭")
                            .accessibilityIdentifier("smb.video.leveling")
                            Button {
                                lastTouch = Date()
                                loop.toggle()
                            } label: {
                                Image(systemName: loop ? "repeat.1" : "repeat")
                                    .foregroundColor(loop ? .white : .white.opacity(0.6))
                                    .frame(width: 44, height: 44).contentShape(Rectangle())
                            }
                            .accessibilityLabel("单集循环")
                            .accessibilityValue(loop ? "已开启" : "已关闭")
                            AirPlay().frame(width: 44, height: 44)
                        }.font(.body.weight(.medium))
                            .padding(.horizontal, 4).background(.black.opacity(0.46), in: Capsule())
                    }.padding(.horizontal, 14).padding(.top, 8)
                    Spacer(minLength: 0)
                    transport(landscape: landscape)
                        .padding(.horizontal, 16).padding(.bottom, 8).padding(.top, 32)
                        .background(LinearGradient(colors: [.clear, .black.opacity(0.72), .black.opacity(0.86)],
                                                   startPoint: .top, endPoint: .bottom).ignoresSafeArea())
                }.tint(.white).foregroundColor(.white)
                    .transition(.opacity)
                    .onAppear { updateTime() }
                    .onReceive(Timer.publish(every: 0.25, on: .main, in: .common).autoconnect()) { now in
                        guard !scrubbing, seekID == nil else { return }
                        updateTime()
                        if playing && !waiting && !voiceOver && !choosingSpeed && now.timeIntervalSince(lastTouch) > 3.5 {
                            controls = false
                        }
                    }
            }
        }.animation(reduceMotion ? nil : .easeOut(duration: 0.17), value: controls)
    }

    private func updateTime() {
        if let seconds = player.currentItem?.duration.seconds, seconds.isFinite, seconds != duration {
            duration = seconds
        }
        let current = player.currentTime().seconds
        if current.isFinite, current != elapsed { elapsed = max(0, current) }
    }

    private func transport(landscape: Bool) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Text(clockText(elapsed))
                Slider(value: $elapsed, in: 0...max(1, duration)) { editing in
                    scrubbing = editing
                    if !editing { seek(elapsed) }
                }.disabled(duration <= 0).accessibilityLabel("视频进度")
                Text(clockText(duration))
            }.font(.caption.monospacedDigit()).lineLimit(1)
            HStack(spacing: 0) {
                Button { choosingSpeed = true } label: {
                    Text(String(format: "%g×", speed)).font(.subheadline.bold()).frame(width: 48, height: 44)
                        .contentShape(Rectangle())
                }
                .onChange(of: choosingSpeed) { _ in lastTouch = Date() }
                .confirmationDialog("播放倍速", isPresented: $choosingSpeed) {
                    ForEach([Float(0.5), 1, 1.25, 1.5, 2], id: \.self) { rate in
                        Button(String(format: "%g×", rate)) {
                            speed = rate
                            if playing { player.rate = rate }
                        }
                    }
                    Button("取消", role: .cancel) {}
                }
                Spacer(minLength: 0)
                HStack(spacing: 18) {
                    Button { seek(elapsed - 10) } label: {
                        Image(systemName: "gobackward.10").frame(width: 44, height: 44).contentShape(Rectangle())
                    }.buttonStyle(TransportPress(turn: -12)).accessibilityLabel("后退十秒")
                    Button {
                        lastTouch = Date()
                        manuallyPaused = playing
                        if playing { player.pause() }
                        else {
                            if ended { seek(0) }
                            player.playImmediately(atRate: speed)
                        }
                    } label: {
                        TransportSymbol(name: playing ? "pause.fill" : "play.fill").font(.title)
                            .frame(width: 48, height: 48).contentShape(Rectangle())
                    }.buttonStyle(TransportPress()).accessibilityLabel(playing ? "暂停视频" : "播放视频")
                    Button { seek(elapsed + 10) } label: {
                        Image(systemName: "goforward.10").frame(width: 44, height: 44).contentShape(Rectangle())
                    }.buttonStyle(TransportPress(turn: 12)).accessibilityLabel("前进十秒")
                }
                Spacer(minLength: 0)
                Button {
                    lastTouch = Date()
                    orientation.turn(landscape: !landscape)
                } label: {
                    Image(systemName: landscape ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                        .font(.title3.weight(.semibold)).frame(width: 48, height: 44).contentShape(Rectangle())
                }
                .accessibilityLabel(landscape ? "退出横屏全屏" : "横屏全屏")
                .accessibilityIdentifier("smb.video.fullscreen")
            }.font(.title2)
        }
    }

    private func seek(_ time: Double) {
        lastTouch = Date()
        ended = false
        elapsed = min(max(0, time), duration)
        let id = UUID()
        seekID = id
        // 默认容差可能在关键帧稀疏的视频上偏出数秒。只在松开滑块时精确定位。
        let target = CMTime(seconds: elapsed, preferredTimescale: 600)
        player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero) { finished in
            DispatchQueue.main.async {
                guard seekID == id else { return }
                if finished && !scrubbing { updateTime() }
                seekID = nil
            }
        }
    }
}

private struct VideoCanvas: UIViewRepresentable {
    let player: AVPlayer
    let folder: SMBFolder
    let entry: SMBEntry
    let before: SMBEntry?
    let after: SMBEntry?
    let orientation: MovieOrientation
    let zoomCommand: Int
    @Binding var zoomed: Bool
    let step: (Int) -> Void
    let close: () -> Void
    let toggle: () -> Void

    func makeUIView(context: Context) -> Canvas {
        let view = Canvas()
        view.orientation = orientation
        view.accessibilityLabel = entry.name
        view.load(player, poster: folder.thumbnails.get(folder.thumbnailKey(entry))?.image)
        return view
    }

    func updateUIView(_ view: Canvas, context: Context) {
        view.step = step
        view.close = close
        view.toggle = toggle
        view.neighbor = { direction in
            guard let target = direction < 0 ? before : after else { return (false, nil) }
            return (true, folder.thumbnails.get(folder.thumbnailKey(target))?.image)
        }
        view.zoomChanged = { zoomed = $0 }
        if view.command != zoomCommand {
            view.command = zoomCommand
            DispatchQueue.main.async { [weak view] in view?.toggleFill() }
        }
    }

    static func dismantleUIView(_ view: Canvas, coordinator: ()) { view.unload() }

    final class Canvas: UIView {
        weak var orientation: MovieOrientation?
        var step: ((Int) -> Void)?
        var close: (() -> Void)?
        var toggle: (() -> Void)?
        var neighbor: ((Int) -> (Bool, UIImage?))?
        var zoomChanged: ((Bool) -> Void)?
        var command = 0

        private let track = UIView()
        private let neighborView = UIImageView()
        private let poster = UIImageView()
        private let video = AVPlayerLayer()
        private var ready: NSKeyValueObservation?
        private var zoom: CGFloat = 1 {
            didSet { if (oldValue > 1) != (zoom > 1) { zoomChanged?(zoom > 1) } }
        }
        private var offset = CGPoint.zero
        private var pinchAnchor = CGPoint.zero
        private var startZoom: CGFloat = 1
        private var panStart = CGPoint.zero
        private var fitted = CGSize.zero
        private enum Drag { case horizontal, down, pan }
        private var drag: Drag?
        private var adjacent = 0
        private var canStep = false
        private var completing = false

        override init(frame: CGRect) {
            super.init(frame: frame)
            clipsToBounds = true
            isAccessibilityElement = true
            accessibilityIdentifier = "smb.video.canvas"
            accessibilityTraits = [.image, .button]
            accessibilityHint = "轻点显示或隐藏控制，左右滑动换片，下滑返回"
            track.isUserInteractionEnabled = false
            addSubview(track)
            video.videoGravity = .resizeAspect
            track.layer.addSublayer(video)
            for image in [poster, neighborView] {
                image.contentMode = .scaleAspectFit
                image.backgroundColor = .black
                track.addSubview(image)
            }
            neighborView.isHidden = true
            addGestureRecognizer(UIPinchGestureRecognizer(target: self, action: #selector(pinch)))
            let drag = UIPanGestureRecognizer(target: self, action: #selector(pan))
            drag.maximumNumberOfTouches = 1
            addGestureRecognizer(drag)
            let twice = UITapGestureRecognizer(target: self, action: #selector(doubleTap))
            twice.numberOfTapsRequired = 2
            addGestureRecognizer(twice)
            let once = UITapGestureRecognizer(target: self, action: #selector(singleTap))
            once.require(toFail: twice)
            addGestureRecognizer(once)
        }
        required init?(coder: NSCoder) { fatalError() }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if let window { orientation?.window = window }
        }

        func load(_ player: AVPlayer, poster image: UIImage?) {
            poster.image = image
            video.player = player
            ready = video.observe(\.isReadyForDisplay, options: [.initial, .new]) { [weak self] layer, _ in
                guard layer.isReadyForDisplay else { return }
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.video.player != nil, self.video.isReadyForDisplay else { return }
                    self.ready = nil
                    self.setNeedsLayout()
                    UIView.animate(withDuration: UIAccessibility.isReduceMotionEnabled ? 0 : 0.14) {
                        self.poster.alpha = 0
                    } completion: { _ in self.poster.image = nil }
                }
            }
        }

        func unload() {
            ready = nil
            video.player = nil
            step = nil
            close = nil
            toggle = nil
            neighbor = nil
            zoomChanged = nil
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            guard bounds.width > 0, bounds.height > 0 else { return }
            let size = video.player?.currentItem?.presentationSize ?? .zero
            let next = size.width > 0 && size.height > 0
                ? AVMakeRect(aspectRatio: size, insideRect: bounds).size : bounds.size
            if fitted.width > 0, fitted.height > 0, next != fitted {
                // 同一个视频坐标在旋转前后尽量留在屏幕中心。
                offset.x *= next.width / fitted.width
                offset.y *= next.height / fitted.height
            }
            fitted = next
            track.bounds = bounds
            track.center = CGPoint(x: bounds.midX, y: bounds.midY)
            poster.frame = bounds
            apply()
        }

        private func apply(animated: Bool = false) {
            let x = max(0, fitted.width * zoom - bounds.width) / 2
            let y = max(0, fitted.height * zoom - bounds.height) / 2
            offset.x = min(x, max(-x, offset.x))
            offset.y = min(y, max(-y, offset.y))
            let animate = animated && !UIAccessibility.isReduceMotionEnabled
            let current = video.presentation() ?? video
            let position = current.position
            let transform = current.transform
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            video.bounds = CGRect(origin: .zero, size: bounds.size)
            video.position = CGPoint(x: bounds.midX + offset.x, y: bounds.midY + offset.y)
            video.setAffineTransform(CGAffineTransform(scaleX: zoom, y: zoom))
            if animate {
                let move = CABasicAnimation(keyPath: "position")
                move.fromValue = position
                let scale = CABasicAnimation(keyPath: "transform")
                scale.fromValue = NSValue(caTransform3D: transform)
                let group = CAAnimationGroup()
                group.animations = [move, scale]
                group.duration = 0.22
                group.timingFunction = CAMediaTimingFunction(name: .easeOut)
                video.add(group, forKey: "zoom")
            }
            CATransaction.commit()
        }

        private func reset(animated: Bool = false) {
            zoom = 1
            offset = .zero
            apply(animated: animated)
        }

        func toggleFill() {
            guard zoom == 1 else { reset(animated: true); return }
            guard fitted.width > 0, fitted.height > 0 else { return }
            let fill = max(bounds.width / fitted.width, bounds.height / fitted.height)
            zoom = fill > 1.01 ? min(8, fill) : 1.5
            apply(animated: true)
        }

        @objc private func pinch(_ gesture: UIPinchGestureRecognizer) {
            guard !completing else { return }
            let point = gesture.location(in: self)
            switch gesture.state {
            case .began:
                video.removeAnimation(forKey: "zoom")
                startZoom = zoom
                pinchAnchor = CGPoint(x: (point.x - bounds.midX - offset.x) / zoom,
                                      y: (point.y - bounds.midY - offset.y) / zoom)
            case .changed:
                guard gesture.numberOfTouches == 2 else { return }
                zoom = min(8, max(1, startZoom * gesture.scale))
                offset = CGPoint(x: point.x - bounds.midX - pinchAnchor.x * zoom,
                                 y: point.y - bounds.midY - pinchAnchor.y * zoom)
                apply()
            case .ended, .cancelled:
                if zoom < 1.03 { reset() }
            default: break
            }
        }

        // 分页只移动当前图层和相邻缩略图，确认切换后才打开下一条视频。
        private func slide(_ dx: CGFloat) {
            let direction = dx < 0 ? 1 : -1
            let distance = bounds.width + 12
            if direction != adjacent {
                adjacent = direction
                let (exists, image) = neighbor?(direction) ?? (false, nil)
                canStep = exists
                neighborView.image = image
                neighborView.frame = bounds.offsetBy(dx: CGFloat(direction) * distance, dy: 0)
                neighborView.isHidden = !exists
            }
            guard !UIAccessibility.isReduceMotionEnabled else { return }
            let x = canStep ? min(distance, max(-distance, dx)) : dx * 0.14
            track.transform = CGAffineTransform(translationX: x, y: 0)
        }

        @objc private func pan(_ gesture: UIPanGestureRecognizer) {
            guard !completing else { return }
            let delta = gesture.translation(in: self)
            let velocity = gesture.velocity(in: self)
            switch gesture.state {
            case .began:
                video.removeAnimation(forKey: "zoom")
                panStart = offset
                if zoom > 1 { drag = .pan }
                else if abs(velocity.x) > abs(velocity.y) * 1.15 { drag = .horizontal }
                else if velocity.y > abs(velocity.x) * 1.15 { drag = .down }
                else { drag = nil }
            case .changed:
                switch drag {
                case .pan:
                    offset = CGPoint(x: panStart.x + delta.x, y: panStart.y + delta.y)
                    apply()
                case .horizontal:
                    slide(delta.x)
                case .down where !UIAccessibility.isReduceMotionEnabled:
                    let dy = max(0, delta.y)
                    track.transform = CGAffineTransform(translationX: 0, y: dy * 0.75)
                    track.alpha = 1 - min(0.45, dy / max(1, bounds.height))
                default: break
                }
            case .ended, .cancelled, .failed:
                defer { drag = nil }
                let ended = gesture.state == .ended
                if drag == .horizontal { slide(delta.x) }
                if ended, drag == .down, delta.y > 85 || (delta.y > 32 && velocity.y > 720) {
                    close?()
                    return
                }
                guard drag == .horizontal || drag == .down else { return }
                let flip = ended && drag == .horizontal && canStep &&
                    (abs(delta.x) > min(100, bounds.width * 0.19) ||
                     (abs(delta.x) > 24 && velocity.x * CGFloat(adjacent) < -650))
                let target = flip ? -CGFloat(adjacent) * (bounds.width + 12) : 0
                completing = flip
                UIView.animate(withDuration: UIAccessibility.isReduceMotionEnabled ? 0 : 0.18,
                               delay: 0, options: [.curveEaseOut, .beginFromCurrentState, .allowUserInteraction]) {
                    self.track.transform = CGAffineTransform(translationX: target, y: 0)
                    self.track.alpha = 1
                } completion: { [weak self] _ in
                    guard let self else { return }
                    if flip { self.step?(self.adjacent) }
                }
            default: break
            }
        }

        override func accessibilityActivate() -> Bool { toggle?(); return true }
        @objc private func singleTap() { toggle?() }

        @objc private func doubleTap(_ gesture: UITapGestureRecognizer) {
            guard zoom == 1 else { reset(animated: true); return }
            let point = gesture.location(in: self)
            zoom = 2.5
            offset = CGPoint(x: (bounds.midX - point.x) * zoom, y: (bounds.midY - point.y) * zoom)
            apply(animated: true)
        }
    }
}

private struct SMBPhoto: View {
    let folder: SMBFolder
    let item: SMBEntry
    let zoomChanged: (Bool) -> Void
    @State private var image: UIImage?
    @Environment(\.dismiss) private var dismiss
    @State private var failure: SMBPreviewFailure?
    @State private var attempt = 0

    var body: some View {
        let preview = image ?? folder.thumbnails.get(folder.thumbnailKey(item))?.image
        ZStack {
            if let preview { ZoomPhoto(image: preview, zoomChanged: zoomChanged) }
            if let failure {
                VStack(spacing: 12) {
                    Text(failure.text).multilineTextAlignment(.center)
                    if failure.retry { Button("重试") { attempt += 1 }.buttonStyle(.bordered) }
                    else { Button("返回文件列表") { dismiss() }.buttonStyle(.bordered) }
                }
                .padding().background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16))
                .padding()
            } else if preview == nil { ProgressView() }
        }
        .task(id: attempt) {
            guard image == nil else { return }
            failure = nil
            do {
                if attempt > 0 { try await folder.reconnect() }
                let decoded = try await photoImage(folder, item, pixels: 3840)
                try Task.checkCancellation()
                image = decoded
            } catch {
                if !Task.isCancelled { failure = .opening(error) }
            }
        }
        .onDisappear { image = nil }
    }
}

private struct ZoomPhoto: UIViewRepresentable {
    let image: UIImage
    let zoomChanged: (Bool) -> Void

    final class PhotoScrollView: UIScrollView, UIScrollViewDelegate {
        private let photo = UIImageView()
        private var viewport = CGSize.zero
        private var focus = CGPoint(x: 0.5, y: 0.5)
        private var fitting = false
        private var zoomed = false
        var zoomChanged: ((Bool) -> Void)?

        override init(frame: CGRect) {
            super.init(frame: frame)
            delegate = self
            maximumZoomScale = 6
            bouncesZoom = false
            contentInsetAdjustmentBehavior = .never
            showsVerticalScrollIndicator = false
            showsHorizontalScrollIndicator = false
            photo.contentMode = .scaleAspectFit
            addSubview(photo)
            let tap = UITapGestureRecognizer(target: self, action: #selector(doubleTap))
            tap.numberOfTapsRequired = 2
            addGestureRecognizer(tap)
        }

        required init?(coder: NSCoder) { fatalError() }

        func display(_ image: UIImage) {
            guard photo.image !== image else { return }
            if photo.image != nil, window != nil, !UIAccessibility.isReduceMotionEnabled {
                let fade = CATransition()
                fade.type = .fade
                fade.duration = 0.16
                photo.layer.add(fade, forKey: "detail")
            }
            photo.image = image
            fitImage()
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            if viewport != bounds.size { fitImage() }
        }

        // 只缩放实际图像区域，避免将横图上下或长图左右的黑边也放大、滚动。
        private func fitImage() {
            guard !fitting, let image = photo.image, bounds.width > 0, bounds.height > 0 else { return }
            let size = AVMakeRect(aspectRatio: image.size, insideRect: bounds).size
            // 高清图替换缩略图时忽略取整误差，避免打断正在进行的手势。
            if viewport == bounds.size, abs(size.width - photo.bounds.width) < 1,
               abs(size.height - photo.bounds.height) < 1 { return }
            fitting = true
            defer { fitting = false }
            let scale = zoomScale
            viewport = bounds.size
            setZoomScale(1, animated: false)
            photo.frame = CGRect(origin: .zero, size: size)
            contentSize = size
            if scale > 1 { setZoomScale(scale, animated: false) }
            centerImage()
            // 旋转或替换图片时，尽量让原来屏幕中心的像素仍在中心。
            func offset(_ fraction: CGFloat, _ extent: CGFloat, _ window: CGFloat) -> CGFloat {
                if extent <= window { return (extent - window) / 2 }
                return min(extent - window, max(0, fraction * extent - window / 2))
            }
            contentOffset = CGPoint(x: offset(focus.x, photo.frame.width, viewport.width),
                                    y: offset(focus.y, photo.frame.height, viewport.height))
        }

        private func centerImage() {
            let x = max(0, (bounds.width - photo.frame.width) / 2)
            let y = max(0, (bounds.height - photo.frame.height) / 2)
            let inset = UIEdgeInsets(top: y, left: x, bottom: y, right: x)
            if contentInset != inset { contentInset = inset }
        }

        func scrollViewDidScroll(_ scrollView: UIScrollView) {
            guard !fitting, viewport == bounds.size, photo.frame.width > 0, photo.frame.height > 0 else { return }
            focus = CGPoint(x: bounds.midX / photo.frame.width, y: bounds.midY / photo.frame.height)
        }

        func scrollViewDidZoom(_ scrollView: UIScrollView) {
            guard !fitting else { return }
            centerImage()
            let active = zoomScale > minimumZoomScale + 0.01
            if zoomed != active {
                zoomed = active
                zoomChanged?(active)
            }
        }

        func viewForZooming(in scrollView: UIScrollView) -> UIView? { photo }

        @objc private func doubleTap(_ gesture: UITapGestureRecognizer) {
            let animate = !UIAccessibility.isReduceMotionEnabled
            if zoomed { setZoomScale(1, animated: animate); return }
            let point = gesture.location(in: photo)
            let scale = min(maximumZoomScale, max(2.5, bounds.width / max(1, photo.bounds.width)))
            let size = CGSize(width: bounds.width / scale, height: bounds.height / scale)
            zoom(to: CGRect(x: point.x - size.width / 2, y: point.y - size.height / 2,
                            width: size.width, height: size.height), animated: animate)
        }
    }

    func makeUIView(context: Context) -> PhotoScrollView { PhotoScrollView(frame: .zero) }

    func updateUIView(_ scroll: PhotoScrollView, context: Context) {
        scroll.zoomChanged = zoomChanged
        scroll.display(image)
    }

    static func dismantleUIView(_ scroll: PhotoScrollView, coordinator: ()) {
        if scroll.zoomScale > 1 { scroll.zoomChanged?(false) }
        scroll.zoomChanged = nil
    }
}

// PDF 的索引常在文件末尾。让 Core Graphics 按需读取索引和第一页，不下载整本书。
private final class PDFCoverSource: @unchecked Sendable {
    private let folder: SMBFolder
    private let item: SMBEntry
    private let progress = Progress(totalUnitCount: 1)
    // 同一 provider 可能从多个线程回调，分块缓存和失败状态共用这一把锁。
    private let lock = NSLock()
    private var blocks: [Int64: Data] = [:]
    private var failed = false

    init(_ folder: SMBFolder, _ item: SMBEntry) {
        self.folder = folder
        self.item = item
    }

    func thumbnail() async -> UIImage? {
        guard item.size > 0 else { return nil }
        // CGDataProvider 的回调必须同步返回。只在后台 GCD 线程等待读取，避开主线程和 Swift 协作线程池。
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .utility).async {
                    continuation.resume(returning: autoreleasepool { self.render() })
                }
            }
        } onCancel: { progress.cancel() }
    }

    private func copy(_ target: UnsafeMutableRawPointer, from offset: Int64, count: Int) -> Int {
        lock.lock()
        defer { lock.unlock() }
        guard !failed, offset >= 0, offset < item.size else { return 0 }
        let length = min(count, Int(item.size - offset))
        let blockSize: Int64 = 256 * 1024
        var copied = 0
        while copied < length {
            guard !progress.isCancelled else { return 0 }
            let position = offset + Int64(copied)
            let base = position - position % blockSize
            if blocks[base] == nil {
                // 单个封面最多取 32 MiB。异常文件、断线或取消时不缓存残缺渲染。
                guard blocks.count < 128 else { failed = true; return 0 }
                let range = base..<(base + min(blockSize, item.size - base))
                let result = ReadResult()
                let read = Task.detached(priority: .utility) { [folder, item] in
                    result.data = try? await folder.read(item, range: range)
                    result.ready.signal()
                }
                while result.ready.wait(timeout: .now() + .milliseconds(100)) == .timedOut {
                    if progress.isCancelled { read.cancel(); return 0 }
                }
                guard let data = result.data, data.count == range.count else { failed = true; return 0 }
                blocks[base] = data
            }
            guard let data = blocks[base] else { return 0 }
            let start = Int(position - base)
            let size = min(length - copied, data.count - start)
            data.copyBytes(to: target.advanced(by: copied).assumingMemoryBound(to: UInt8.self),
                           from: start..<(start + size))
            copied += size
        }
        return copied
    }

    // 只写一次，读取方等待 ready 后才访问 data。
    private final class ReadResult: @unchecked Sendable {
        let ready = DispatchSemaphore(value: 0)
        var data: Data?
    }

    private func render() -> UIImage? {
        var callbacks = CGDataProviderDirectCallbacks(
            version: 0, getBytePointer: nil, releaseBytePointer: nil,
            getBytesAtPosition: { info, buffer, offset, count in
                guard let info else { return 0 }
                return Unmanaged<PDFCoverSource>.fromOpaque(info).takeUnretainedValue()
                    .copy(buffer, from: offset, count: count)
            },
            releaseInfo: { info in
                if let info { Unmanaged<PDFCoverSource>.fromOpaque(info).release() }
            })
        let ref = Unmanaged.passRetained(self)
        guard let provider = CGDataProvider(directInfo: ref.toOpaque(), size: item.size, callbacks: &callbacks)
        else { ref.release(); return nil }
        guard !progress.isCancelled, let document = CGPDFDocument(provider),
              document.isUnlocked, let page = document.page(at: 1) else { return nil }
        let box = page.getBoxRect(.cropBox)
        let edge = max(box.width, box.height)
        guard !box.isEmpty, edge.isFinite, edge > 0 else { return nil }
        let rotated = page.rotationAngle % 180 != 0
        let width = max(1, Int((420 * ((rotated ? box.height : box.width) / edge)).rounded()))
        let height = max(1, Int((420 * ((rotated ? box.width : box.height) / edge)).rounded()))
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        let rect = CGRect(x: 0, y: 0, width: width, height: height)
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(rect)
        context.concatenate(page.getDrawingTransform(.cropBox, rect: rect, rotate: 0, preserveAspectRatio: true))
        context.drawPDFPage(page)
        lock.lock()
        defer { lock.unlock() }
        guard !failed, !progress.isCancelled, let image = context.makeImage() else { return nil }
        return UIImage(cgImage: image)
    }
}

private struct SMBPDFView: UIViewRepresentable {
    let file: SMBPreviewDocument
    let toggleControls: () -> Void

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        let file: SMBPreviewDocument
        let toggle: () -> Void
        init(file: SMBPreviewDocument, toggle: @escaping () -> Void) {
            self.file = file
            self.toggle = toggle
        }
        @objc func tapped() { toggle() }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldRequireFailureOf other: UIGestureRecognizer) -> Bool {
            (other as? UITapGestureRecognizer)?.numberOfTapsRequired == 2
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(file: file, toggle: toggleControls) }

    func makeUIView(context: Context) -> PDFView {
        let view = PDFView()
        view.displayMode = .singlePageContinuous
        view.displayDirection = .vertical
        view.backgroundColor = .systemGray5
        view.overrideUserInterfaceStyle = .light
        view.document = file.pdf
        view.autoScales = true
        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.tapped))
        tap.cancelsTouchesInView = false
        tap.delegate = context.coordinator
        view.addGestureRecognizer(tap)
        return view
    }

    func updateUIView(_ view: PDFView, context: Context) {}
}

private struct SMBQuickLook: UIViewControllerRepresentable {
    let file: SMBPreviewDocument
    class Coordinator: NSObject, QLPreviewControllerDataSource {
        let file: SMBPreviewDocument
        init(_ file: SMBPreviewDocument) { self.file = file }
        func numberOfPreviewItems(in controller: QLPreviewController) -> Int { 1 }
        func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> QLPreviewItem {
            file.url as NSURL
        }
    }
    func makeCoordinator() -> Coordinator { Coordinator(file) }
    func makeUIViewController(context: Context) -> QLPreviewController {
        let controller = QLPreviewController()
        controller.dataSource = context.coordinator
        return controller
    }
    func updateUIViewController(_ controller: QLPreviewController, context: Context) {}
}
