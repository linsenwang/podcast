import SwiftUI
import Network
import BackgroundTasks

@main
struct PodcastApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @StateObject private var playlists = Playlists()
    private var library: Library { delegate.library }
    @Environment(\.scenePhase) private var phase
    @AppStorage("appearance") private var appearance = "auto"

    init() {
        UserDefaults.standard.register(defaults: ["downloadLatest": true, "latestCount": 1, "keepFinishedHours": 24, "unpinDays": 3])
        // 由列表底部的同一层材质覆盖迷你播放器和标签栏，避免系统再叠加一层分隔线和模糊。
        let tabAppearance = UITabBarAppearance()
        tabAppearance.configureWithTransparentBackground()
        tabAppearance.shadowColor = .clear
        UITabBar.appearance().standardAppearance = tabAppearance
        UITabBar.appearance().scrollEdgeAppearance = tabAppearance
    }

    var body: some Scene {
        WindowGroup {
            if AppDelegate.runningUnitTests {
                Color.clear
            } else {
                rootView
            }
        }
    }

    private var rootView: some View {
        LibraryView()
            .environmentObject(library)
            .environmentObject(delegate.reader)
            .environmentObject(playlists)
            .environmentObject(library.now)
            .environmentObject(library.downloads)
            .preferredColorScheme(appearance == "dark" ? .dark : appearance == "light" ? .light : nil)
            .environment(\.locale, Locale(identifier: "zh_CN"))
            .tint(.podcast)
            .onChange(of: phase) { phase in
                if phase == .active {
                    warmPodcastRoute()
                    Task { await delegate.refreshForeground() }
                } else if phase == .background {
                    library.checkpoint()
                    LatestRefresh.schedule(enabled: library.needsBackgroundRefresh)
                }
            }
            .task {
                if phase == .active { await delegate.refreshForeground() }
            }
    }
}

enum LatestRefresh {
    static let identifier = "com.yangqian.podcast.latest"

    // iOS 只允许同时排队一个 App 刷新任务。冷启动时，阅读数据可能尚未从磁盘载入。
    static func schedule(enabled podcastEnabled: Bool) {
        let scheduler = BGTaskScheduler.shared
        let reading = ReaderStore.backgroundEnabled
        guard podcastEnabled || reading else {
            scheduler.cancel(taskRequestWithIdentifier: identifier)
            return
        }
        let request = BGAppRefreshTaskRequest(identifier: identifier)
        request.earliestBeginDate = Date(timeIntervalSinceNow: reading ? 1800 : 3600)
        // 系统关闭后台刷新时，仍会在前台刷新订阅后下载。
        do {
            try scheduler.submit(request)
            #if DEBUG && !targetEnvironment(simulator)
            scheduler.getPendingTaskRequests { requests in
                let next = requests.first { $0.identifier == identifier }?.earliestBeginDate
                UserDefaults.standard.set(next, forKey: "debug.nextSubscriptionRefresh")
            }
            #endif
        } catch { NSLog("无法安排订阅后台刷新 %@", error.localizedDescription) }
    }
}

@MainActor
final class AppDelegate: NSObject, UIApplicationDelegate {
    // 单元测试宿主不打开用户订阅、触发后台下载或连接真实服务。
    #if DEBUG
    static let runningUnitTests = NSClassFromString("XCTestCase") != nil
    #else
    static let runningUnitTests = false
    #endif
    lazy var library = Library()
    lazy var reader = ReaderStore()

    private var didSchedule = false

    func refreshForeground() async {
        async let podcasts: Void = library.refreshIfNeeded()
        await reader.open()
        if !didSchedule && ReaderStore.backgroundEnabled {
            didSchedule = true
            LatestRefresh.schedule(enabled: library.needsBackgroundRefresh)
        }
        await podcasts
    }

    private func refreshPodcasts() async -> Bool {
        guard library.needsBackgroundRefresh else { return true }
        // 只开启自动清理时，不为未到期的条目联网。到期后走同一条同步、复查流程。
        guard library.downloadLatest || library.hasExpiredItems else { return true }
        warmPodcastRoute()
        await library.refresh(force: false)
        return library.notice == nil && !library.syncError
    }

    func refreshSubscriptions() async -> Bool {
        async let podcasts = refreshPodcasts()
        let articles = ReaderStore.backgroundEnabled ? await reader.refreshInBackground() : true
        let podcastsOK = await podcasts
        return !Task.isCancelled && articles && podcastsOK
    }

    func application(_ application: UIApplication, didFinishLaunchingWithOptions options: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
        guard !Self.runningUnitTests else { return true }
        BGTaskScheduler.shared.register(forTaskWithIdentifier: LatestRefresh.identifier, using: .main) { [self] task in
            let refresh = Task { @MainActor in
                LatestRefresh.schedule(enabled: library.needsBackgroundRefresh)
                let success = await refreshSubscriptions()
                task.setTaskCompleted(success: success)
            }
            task.expirationHandler = { refresh.cancel() }
        }
        #if DEBUG && !targetEnvironment(simulator)
        cacheDevelopmentBuild()
        #endif
        warmPodcastRoute()
        return true
    }

    func application(_ application: UIApplication, handleEventsForBackgroundURLSession identifier: String,
                     completionHandler: @escaping () -> Void) {
        Downloads.shared.handleEvents(completionHandler)
    }
}

// 先触发 Shadowrocket 的 IP 路由，不依赖 MagicDNS。只握手，不发送应用数据。
// 地址对应 nginx.conf 的 Tailscale IP，实际请求仍使用原域名和 HTTPS。
func warmPodcastRoute() {
    guard Server.base.host == "powerlinux.taild6a905.ts.net" else { return }
    let connection = NWConnection(host: "100.97.117.78", port: 10000, using: .tcp)
    connection.stateUpdateHandler = { [weak connection] state in
        switch state {
        case .ready, .failed: connection?.cancel()
        default: break
        }
    }
    connection.start(queue: .main)
    DispatchQueue.main.asyncAfter(deadline: .now() + 3) { connection.cancel() }
}

// Keep the installed development build available for the paired Mac to re-sign.
private func cacheDevelopmentBuild() {
    DispatchQueue.global(qos: .utility).async {
        let files = FileManager.default
        let app = Bundle.main.bundleURL
        guard let caches = files.urls(for: .cachesDirectory, in: .userDomainMask).first else { return }
        let root = caches.appendingPathComponent("DevelopmentSigning", isDirectory: true)
        let key = app.deletingLastPathComponent().lastPathComponent
        let target = root.appendingPathComponent(key)
        if files.fileExists(atPath: target.path) { return }
        let temp = root.appendingPathComponent(UUID().uuidString)
        do {
            try files.createDirectory(at: temp, withIntermediateDirectories: true)
            try files.copyItem(at: app, to: temp.appendingPathComponent(app.lastPathComponent))
            try files.moveItem(at: temp, to: target)
            for old in try files.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
                where old.lastPathComponent != key {
                try? files.removeItem(at: old)
            }
        } catch {
            try? files.removeItem(at: temp)
        }
    }
}
