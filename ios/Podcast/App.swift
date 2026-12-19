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
            LibraryView()
                .environmentObject(library)
                .environmentObject(playlists)
                .environmentObject(library.now)
                .environmentObject(library.downloads)
                .preferredColorScheme(appearance == "dark" ? .dark : appearance == "light" ? .light : nil)
                .environment(\.locale, Locale(identifier: "zh_CN"))
                .tint(.podcast)
                .onChange(of: phase) { phase in
                    if phase == .active {
                        warmPodcastRoute()
                        Task { await library.refreshIfNeeded() }
                    } else if phase == .background {
                        library.checkpoint()
                        if library.needsBackgroundRefresh { LatestRefresh.schedule(enabled: true) }
                    }
                }
                .task {
                    if phase == .active { await library.refreshIfNeeded() }
                }
        }
    }
}

enum LatestRefresh {
    static let identifier = "com.yangqian.podcast.latest"

    static func schedule(enabled: Bool) {
        let scheduler = BGTaskScheduler.shared
        guard enabled else {
            scheduler.cancel(taskRequestWithIdentifier: identifier)
            return
        }
        let request = BGAppRefreshTaskRequest(identifier: identifier)
        request.earliestBeginDate = Date(timeIntervalSinceNow: 3600)
        // 系统关闭后台刷新时，仍会在前台刷新订阅后下载。
        do { try scheduler.submit(request) }
        catch { NSLog("无法安排订阅后台刷新 %@", error.localizedDescription) }
    }
}

@MainActor
final class AppDelegate: NSObject, UIApplicationDelegate {
    lazy var library = Library()

    func application(_ application: UIApplication, didFinishLaunchingWithOptions options: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
        BGTaskScheduler.shared.register(forTaskWithIdentifier: LatestRefresh.identifier, using: .main) { [self] task in
            let refresh = Task { @MainActor in
                guard library.needsBackgroundRefresh else {
                    task.setTaskCompleted(success: true)
                    return
                }
                LatestRefresh.schedule(enabled: true)
                library.cleanFinishedItems()
                if library.downloadLatest {
                    warmPodcastRoute()
                    await library.refresh(force: false)
                }
                task.setTaskCompleted(success: !Task.isCancelled && (!library.downloadLatest || library.notice == nil))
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
