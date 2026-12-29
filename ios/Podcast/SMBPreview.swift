import SwiftUI
@preconcurrency import AVFoundation
import AVKit
import QuickLook
import ImageIO
import CryptoKit

// AVFoundation 给出偏移量和长度。拖动进度条时，立即终止旧请求的后续分段。
private final class SMBStream: NSObject, AVAssetResourceLoaderDelegate {
    let asset: AVURLAsset
    private let folder: SMBFolder
    private let item: SMBEntry
    private var reads: [ObjectIdentifier: Task<Void, Never>] = [:]

    init(_ folder: SMBFolder, _ item: SMBEntry) {
        self.folder = folder
        self.item = item
        asset = AVURLAsset(url: URL(string: "podcast-smb://local/")!.appendingPathComponent(item.name))
        super.init()
        asset.resourceLoader.setDelegate(self, queue: .main)
    }

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader,
                        shouldWaitForLoadingOfRequestedResource request: AVAssetResourceLoadingRequest) -> Bool {
        if let info = request.contentInformationRequest {
            info.contentLength = item.size
            info.contentType = item.type.identifier
            info.isByteRangeAccessSupported = true
        }
        guard let data = request.dataRequest else { request.finishLoading(); return true }
        let key = ObjectIdentifier(request)
        reads[key] = Task { @MainActor [weak self, folder, item] in
            defer { self?.reads[key] = nil }
            var offset = max(data.currentOffset, data.requestedOffset)
            let end = data.requestsAllDataToEndOfResource ? item.size :
                min(item.size, data.requestedOffset + Int64(data.requestedLength))
            do {
                while offset < end {
                    try Task.checkCancellation()
                    let range = offset..<min(end, offset + 512 * 1024)
                    let piece: Data = try await folder.read(item, range: range)
                    guard !request.isCancelled, !Task.isCancelled else { return }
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

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader, didCancel request: AVAssetResourceLoadingRequest) {
        reads.removeValue(forKey: ObjectIdentifier(request))?.cancel()
    }

    deinit { for read in reads.values { read.cancel() } }

    func poster() async throws -> UIImage {
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 480, height: 480)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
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
            kCGImageSourceCreateThumbnailFromImageIfAbsent: !embedded,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: pixels
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        return UIImage(cgImage: cg)
    }
    // 先尝试 JPEG 的 EXIF 内嵌缩略图，避免一次读完整张原片。
    if pixels <= 480, item.size > 512 * 1024, ["jpg", "jpeg"].contains(item.ext) {
        let header: Data = try await folder.read(item, range: 0..<131072)
        if let image = decode(header, embedded: true) { return image }
    }
    guard item.size > 0 else { throw SMBError.unreadable }
    guard item.size <= 64 * 1024 * 1024 else { throw SMBError.tooLarge }
    try Task.checkCancellation()
    let data: Data = try await folder.read(item, range: 0..<item.size)
    try Task.checkCancellation()
    guard let image = decode(data, embedded: false) else { throw SMBError.unreadable }
    return image
}

// 内存只属于当前浏览会话。空封面也有记录，避免重复枚举没有照片的目录。
final class SMBThumbnail {
    let key: String
    let image: UIImage?
    init(_ key: String, _ image: UIImage?) {
        self.key = key
        self.image = image
    }
}

final class SMBThumbnailMemory {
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
    private static let noMedia = Data("no-photo-or-video".utf8)
    private let directory = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("SMBThumbnails", isDirectory: true)

    private final class Request {
        let folder: SMBFolder
        let item: SMBEntry
        let key: String
        var running = false
        var waiters: [UUID: CheckedContinuation<SMBThumbnail?, Never>] = [:]

        init(_ folder: SMBFolder, _ item: SMBEntry, _ key: String) {
            self.folder = folder
            self.item = item
            self.key = key
        }
    }

    private var requests: [String: Request] = [:]
    private var pending: [String] = []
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
        // 2.2.2 的零字节记录只表示没有图片，仍需检查一次是否有视频。
        if data == noMedia { return SMBThumbnail(key, nil) }
        guard !data.isEmpty else { return nil }
        guard let image = UIImage(data: data) else { return nil }
        return SMBThumbnail(key, image.preparingForDisplay() ?? image)
    }

    func image(_ folder: SMBFolder, _ item: SMBEntry, key: String) async -> SMBThumbnail? {
        guard !Task.isCancelled else { return nil }
        if let hit = folder.thumbnails.get(key) { return hit }
        let id = folder.thumbnails.session + key
        if requests[id] == nil {
            if let value = await Self.local(folder, key, in: cacheDirectory(folder.identity)) {
                folder.thumbnails.insert(value)
                return value
            }
            if let hit = folder.thumbnails.get(key) { return hit }
        }
        guard !Task.isCancelled else { return nil }
        let waiter = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if let request = requests[id] {
                    request.waiters[waiter] = continuation
                } else {
                    let request = Request(folder, item, key)
                    request.waiters[waiter] = continuation
                    requests[id] = request
                    pending.append(id)
                    startNext()
                }
            }
        } onCancel: {
            Task { await self.cancel(id, waiter) }
        }
    }

    private func cancel(_ id: String, _ waiter: UUID) {
        guard let request = requests[id] else { return }
        request.waiters.removeValue(forKey: waiter)?.resume(returning: nil)
        // 已开始的读取继续填充缓存。尚未开始且已离屏的项目直接出队。
        if request.waiters.isEmpty && !request.running {
            requests[id] = nil
            pending.removeAll { $0 == id }
        }
    }

    private func startNext() {
        while active < 3 && !pending.isEmpty {
            let id = pending.removeFirst()
            guard let request = requests[id] else { continue }
            active += 1
            request.running = true
            Task {
                let value = await Self.generate(request, in: cacheDirectory(request.folder.identity))
                active -= 1
                startNext()
                guard requests[id] === request else { return }
                if let value { request.folder.thumbnails.insert(value) }
                for waiter in request.waiters.values { waiter.resume(returning: value) }
                requests[id] = nil
                if let value, request.folder.cache {
                    let stamp = generation
                    let data = await Self.encoded(value, item: request.item)
                    if stamp == generation, let data { save(data, for: request) }
                }
            }
        }
    }

    private static func generate(_ request: Request, in location: URL) async -> SMBThumbnail? {
        let folder = request.folder, item = request.item, key = request.key
        if item.directory {
            let child = folder.child(item)
            // 父目录已连上该共享，无需为每张封面再做一次网络握手。
            guard let entries = try? await child.list(alreadyConnected: !folder.share.isEmpty) else { return nil }
            let photos = entries.filter(\.photo)
            let candidates = (photos.isEmpty ? entries.filter(\.movie) : photos).sorted(by: SMBEntry.newestFirst)
            if candidates.isEmpty { return SMBThumbnail(key, nil) }
            for entry in candidates.prefix(4) {
                let childKey = child.thumbnailKey(entry)
                if let cached = await local(child, childKey, in: location), let image = cached.image {
                    child.thumbnails.insert(cached)
                    return SMBThumbnail(key, image)
                }
                if let image = await mediaImage(child, entry) {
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
        let directory = cacheDirectory(folder.identity)
        await Task.detached(priority: .userInitiated) {
            for item in entries where item.directory {
                let key = folder.thumbnailKey(item)
                folder.thumbnails.remove(key)
                if folder.cache {
                    try? FileManager.default.removeItem(at: directory.appendingPathComponent(Self.digest(key)))
                }
            }
        }.value
    }

    func clear(_ id: String) {
        generation += 1
        for (key, request) in requests where request.folder.identity == id {
            requests[key] = nil
            for waiter in request.waiters.values { waiter.resume(returning: nil) }
        }
        pending.removeAll { requests[$0] == nil }
        try? FileManager.default.removeItem(at: cacheDirectory(id))
    }
}

struct SMBPreview: View {
    let folder: SMBFolder
    let item: SMBEntry
    let siblings: [SMBEntry]
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var library: Library
    @State private var page: Int
    @State private var zoomedPages: Set<Int> = []
    @State private var stream: SMBStream?
    @State private var player: AVPlayer?
    @State private var localURL: URL?
    @State private var failure: String?

    init(folder: SMBFolder, item: SMBEntry, visible: [SMBEntry]) {
        self.folder = folder
        self.item = item
        siblings = item.movie ? visible.filter(\.movie) : visible.filter(\.photo)
        _page = State(initialValue: siblings.firstIndex { $0.id == item.id } ?? 0)
    }

    var body: some View {
        ZStack {
            if let failure {
                Text(failure).padding()
            } else if item.photo {
                TabView(selection: $page) {
                    ForEach(siblings.indices, id: \.self) { index in
                        SMBPhoto(folder: folder, item: siblings[index]) { zoomed in
                            if zoomed { zoomedPages.insert(index) }
                            else { zoomedPages.remove(index) }
                        }.tag(index)
                    }
                }.tabViewStyle(.page(indexDisplayMode: .never)).ignoresSafeArea()
            } else if let player {
                Group {
                    if item.movie { SMBMoviePlayer(player: player, step: stepMovie) { dismiss() } }
                    else { VideoPlayer(player: player) }
                }
                    .onReceive(player.publisher(for: \.currentItem?.status)) { status in
                        if self.player === player, status == .failed { failure = player.currentItem?.error?.localizedDescription ?? "无法播放这个格式。" }
                    }
                    .onReceive(NotificationCenter.default.publisher(for: .AVPlayerItemFailedToPlayToEndTime,
                                                                    object: player.currentItem)) { _ in
                        guard self.player === player else { return }
                        failure = "播放中断，请检查网络后重新打开。"
                    }
                    .id(ObjectIdentifier(player))
            } else if let localURL {
                SMBQuickLook(url: localURL)
            } else {
                ProgressView("正在打开…")
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.black.ignoresSafeArea())
        .statusBar(hidden: true)
        .contentShape(Rectangle())
        .simultaneousGesture(DragGesture(minimumDistance: 18).onEnded { drag in
            if item.movie {
                if failure != nil {
                    finishMovieDrag(drag.translation, step: stepMovie) { dismiss() }
                }
                return
            }
            let dx = drag.translation.width, dy = drag.translation.height
            // 侧滑退出也适用于放大的图片和可上下滚动的文档。
            if drag.startLocation.x < 24, dx > 80, dx > abs(dy) * 1.5 {
                dismiss()
                return
            }
            guard !zoomedPages.contains(page), dy > 85, dy > abs(dx) * 1.5 else { return }
            if localURL == nil || drag.startLocation.y < 80 { dismiss() }
        })
        .accessibilityAction(.escape) { dismiss() }
        .preferredColorScheme(.dark).foregroundColor(.white)
        .task {
            if item.photo { return }
            if item.movie || item.sound {
                play(item)
            } else {
                await openDocument()
            }
        }
        .onDisappear {
            player?.pause()
            player?.replaceCurrentItem(with: nil)
            stream = nil
            if let localURL { try? FileManager.default.removeItem(at: localURL.deletingLastPathComponent()) }
        }
    }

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
        if library.now.state.playing { library.toggle() }
        player = next
        next.play()
    }

    private func openDocument() async {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let url = dir.appendingPathComponent(item.name)
        do {
            guard item.size < 128 * 1024 * 1024 else { throw SMBError.tooLarge }
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try await folder.download(item, to: url)
            try Task.checkCancellation()
            guard QLPreviewController.canPreview(url as NSURL) else {
                try? FileManager.default.removeItem(at: dir)
                failure = "系统暂不支持预览这个格式。"
                return
            }
            localURL = url
        } catch {
            try? FileManager.default.removeItem(at: dir)
            failure = error.localizedDescription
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

// 单独变换视频图层。播放、拖动进度和暂停时始终复用同一个 AVPlayer。
private struct SMBMoviePlayer: View {
    let player: AVPlayer
    let step: (Int) -> Void
    let close: () -> Void
    @State private var controls = false
    @State private var playing = true
    @State private var elapsed = 0.0
    @State private var duration = 0.0
    @State private var scrubbing = false
    @State private var lastTouch = Date()
    @State private var speed: Float = 1
    @State private var choosingSpeed = false
    @State private var ended = false
    @State private var manuallyPaused = false
    @AppStorage("smbLoopMovie") private var loop = true

    var body: some View {
        ZStack(alignment: .bottom) {
            VideoCanvas(player: player, step: step, close: close) {
                lastTouch = Date()
                controls.toggle()
            }.ignoresSafeArea()
            if controls {
                transport
                    .padding(.horizontal, 16).padding(.bottom, 8)
                    .background(LinearGradient(colors: [.clear, .black.opacity(0.8)],
                                               startPoint: .top, endPoint: .bottom).ignoresSafeArea())
                    .transition(.opacity)
            }
        }
        .animation(.easeOut(duration: 0.16), value: controls)
        .onReceive(player.publisher(for: \.rate)) { playing = $0 != 0 }
        .onReceive(NotificationCenter.default.publisher(for: .AVPlayerItemDidPlayToEndTime,
                                                         object: player.currentItem)
            .receive(on: DispatchQueue.main)) { notification in
            guard let item = notification.object as? AVPlayerItem, item === player.currentItem else { return }
            if loop && !manuallyPaused && !scrubbing {
                elapsed = 0
                player.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero)
                player.playImmediately(atRate: speed)
            } else {
                ended = true
                controls = true
            }
        }
        .onReceive(Timer.publish(every: 0.25, on: .main, in: .common).autoconnect()) { now in
            if let seconds = player.currentItem?.duration.seconds, seconds.isFinite { duration = seconds }
            guard controls, !scrubbing else { return }
            let current = player.currentTime().seconds
            if current.isFinite { elapsed = max(0, current) }
            if playing && !choosingSpeed && now.timeIntervalSince(lastTouch) > 3.5 { controls = false }
        }
    }

    private var transport: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Text(clockText(elapsed))
                Slider(value: $elapsed, in: 0...max(1, duration)) { editing in
                    scrubbing = editing
                    if !editing { seek(elapsed) }
                }.disabled(duration <= 0).accessibilityLabel("视频进度")
                Text(clockText(duration))
                Button {
                    lastTouch = Date()
                    loop.toggle()
                } label: {
                    Image(systemName: loop ? "repeat.1" : "repeat")
                        .font(.body.weight(.medium))
                        .foregroundColor(loop ? .white : .white.opacity(0.6))
                        .frame(width: 44, height: 44)
                }
                .accessibilityLabel("单集循环")
                .accessibilityValue(loop ? "已开启" : "已关闭")
            }.font(.caption.monospacedDigit())
            HStack(spacing: 16) {
                Button { choosingSpeed = true } label: {
                    Text(String(format: "%g×", speed)).font(.subheadline.bold()).frame(width: 48, height: 44)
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
                Button { seek(elapsed - 10) } label: { Image(systemName: "gobackward.10") }
                    .accessibilityLabel("后退十秒")
                Button {
                    lastTouch = Date()
                    manuallyPaused = playing
                    if playing { player.pause() }
                    else {
                        if ended { seek(0) }
                        player.playImmediately(atRate: speed)
                    }
                } label: {
                    Image(systemName: playing ? "pause.fill" : "play.fill").frame(width: 44, height: 44)
                }.accessibilityLabel(playing ? "暂停视频" : "播放视频")
                Button { seek(elapsed + 10) } label: { Image(systemName: "goforward.10") }
                    .accessibilityLabel("前进十秒")
                Spacer(minLength: 0)
                AirPlay().frame(width: 48, height: 44)
            }.font(.title2)
        }.tint(.white)
    }

    private func seek(_ time: Double) {
        lastTouch = Date()
        ended = false
        elapsed = min(max(0, time), duration)
        player.seek(to: CMTime(seconds: elapsed, preferredTimescale: 600))
    }
}

private struct VideoCanvas: UIViewRepresentable {
    let player: AVPlayer
    let step: (Int) -> Void
    let close: () -> Void
    let toggle: () -> Void

    func makeUIView(context: Context) -> Canvas {
        let view = Canvas()
        view.video.player = player
        return view
    }

    func updateUIView(_ view: Canvas, context: Context) {
        view.step = step
        view.close = close
        view.toggle = toggle
    }

    static func dismantleUIView(_ view: Canvas, coordinator: ()) { view.video.player = nil }

    final class Canvas: UIView {
        let video = AVPlayerLayer()
        var step: ((Int) -> Void)?
        var close: (() -> Void)?
        var toggle: (() -> Void)?
        private var zoom: CGFloat = 1
        private var offset = CGPoint.zero
        private var pinchAnchor = CGPoint.zero
        private var startZoom: CGFloat = 1
        private var panStart = CGPoint.zero
        private var previousSize = CGSize.zero

        override init(frame: CGRect) {
            super.init(frame: frame)
            clipsToBounds = true
            video.videoGravity = .resizeAspect
            layer.addSublayer(video)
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

        override func layoutSubviews() {
            super.layoutSubviews()
            if bounds.size != previousSize {
                if previousSize.width > 0, previousSize.height > 0 {
                    offset.x *= bounds.width / previousSize.width
                    offset.y *= bounds.height / previousSize.height
                }
                previousSize = bounds.size
                apply()
            }
        }

        private func apply() {
            // 只在画面超出窗口的方向允许平移。
            let size = video.player?.currentItem?.presentationSize ?? .zero
            let fit = size.width > 0 && size.height > 0 ? AVMakeRect(aspectRatio: size, insideRect: bounds) : bounds
            let x = max(0, fit.width * zoom - bounds.width) / 2
            let y = max(0, fit.height * zoom - bounds.height) / 2
            offset.x = min(x, max(-x, offset.x))
            offset.y = min(y, max(-y, offset.y))
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            video.bounds = CGRect(origin: .zero, size: bounds.size)
            video.position = CGPoint(x: bounds.midX + offset.x, y: bounds.midY + offset.y)
            video.setAffineTransform(CGAffineTransform(scaleX: zoom, y: zoom))
            CATransaction.commit()
        }

        private func reset() {
            zoom = 1
            offset = .zero
            apply()
        }

        @objc private func pinch(_ gesture: UIPinchGestureRecognizer) {
            let point = gesture.location(in: self)
            switch gesture.state {
            case .began:
                startZoom = zoom
                // 保存双指中心对应的视频坐标，手指移动时保持该点跟随。
                pinchAnchor = CGPoint(x: (point.x - bounds.midX - offset.x) / zoom,
                                      y: (point.y - bounds.midY - offset.y) / zoom)
            case .changed:
                guard gesture.numberOfTouches == 2 else { return }
                zoom = min(8, max(1, startZoom * gesture.scale))
                offset = CGPoint(x: point.x - bounds.midX - pinchAnchor.x * zoom,
                                 y: point.y - bounds.midY - pinchAnchor.y * zoom)
                apply()
            case .ended, .cancelled:
                if abs(zoom - 1) < 0.03 { reset() }
            default: break
            }
        }

        @objc private func pan(_ gesture: UIPanGestureRecognizer) {
            let delta = gesture.translation(in: self)
            switch gesture.state {
            case .began: panStart = offset
            case .changed where zoom != 1:
                offset = CGPoint(x: panStart.x + delta.x, y: panStart.y + delta.y)
                apply()
            case .ended where zoom == 1:
                if let step, let close {
                    finishMovieDrag(CGSize(width: delta.x, height: delta.y), step: step, close: close)
                }
            default: break
            }
        }

        @objc private func singleTap() { toggle?() }

        @objc private func doubleTap(_ gesture: UITapGestureRecognizer) {
            guard zoom == 1 else { reset(); return }
            let point = gesture.location(in: self)
            zoom = 2.5
            offset = CGPoint(x: (bounds.midX - point.x) * zoom, y: (bounds.midY - point.y) * zoom)
            apply()
        }
    }
}

private struct SMBPhoto: View {
    let folder: SMBFolder
    let item: SMBEntry
    let zoomChanged: (Bool) -> Void
    @State private var image: UIImage?
    @State private var failure: String?

    var body: some View {
        Group {
            if let image { ZoomPhoto(image: image, zoomChanged: zoomChanged) }
            else if let failure { Text(failure).padding() }
            else { ProgressView() }
        }
        .task {
            guard image == nil else { return }
            do { image = try await photoImage(folder, item, pixels: 3840) }
            catch { if !Task.isCancelled { failure = error.localizedDescription } }
        }
    }
}

private struct ZoomPhoto: UIViewRepresentable {
    let image: UIImage
    let zoomChanged: (Bool) -> Void

    final class Coordinator: NSObject, UIScrollViewDelegate {
        let photo = UIImageView()
        var zoomChanged: ((Bool) -> Void)?
        private var zoomed = false

        func scrollViewDidZoom(_ scrollView: UIScrollView) {
            let active = scrollView.zoomScale > scrollView.minimumZoomScale + 0.01
            if zoomed != active {
                zoomed = active
                zoomChanged?(active)
            }
        }

        func viewForZooming(in scrollView: UIScrollView) -> UIView? { photo }

        @objc func doubleTap(_ gesture: UITapGestureRecognizer) {
            guard let view = gesture.view as? UIScrollView else { return }
            if view.zoomScale > 1 { view.setZoomScale(1, animated: true); return }
            let point = gesture.location(in: photo)
            let size = CGSize(width: view.bounds.width / 2.5, height: view.bounds.height / 2.5)
            view.zoom(to: CGRect(x: point.x - size.width / 2, y: point.y - size.height / 2,
                                 width: size.width, height: size.height), animated: true)
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeUIView(context: Context) -> UIScrollView {
        let scroll = UIScrollView()
        context.coordinator.zoomChanged = zoomChanged
        scroll.delegate = context.coordinator
        scroll.maximumZoomScale = 6
        scroll.showsVerticalScrollIndicator = false
        scroll.showsHorizontalScrollIndicator = false
        let photo = context.coordinator.photo
        photo.image = image
        photo.contentMode = .scaleAspectFit
        photo.frame = scroll.bounds
        photo.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        scroll.addSubview(photo)
        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.doubleTap))
        tap.numberOfTapsRequired = 2
        scroll.addGestureRecognizer(tap)
        return scroll
    }
    func updateUIView(_ scroll: UIScrollView, context: Context) {
        context.coordinator.zoomChanged = zoomChanged
    }

    static func dismantleUIView(_ scroll: UIScrollView, coordinator: Coordinator) {
        if scroll.zoomScale > 1 { coordinator.zoomChanged?(false) }
    }
}

private struct SMBQuickLook: UIViewControllerRepresentable {
    let url: URL
    class Coordinator: NSObject, QLPreviewControllerDataSource {
        let url: URL
        init(_ url: URL) { self.url = url }
        func numberOfPreviewItems(in controller: QLPreviewController) -> Int { 1 }
        func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> QLPreviewItem {
            url as NSURL
        }
    }
    func makeCoordinator() -> Coordinator { Coordinator(url) }
    func makeUIViewController(context: Context) -> QLPreviewController {
        let controller = QLPreviewController()
        controller.dataSource = context.coordinator
        return controller
    }
    func updateUIViewController(_ controller: QLPreviewController, context: Context) {}
}
