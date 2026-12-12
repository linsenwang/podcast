import UIKit
import WebKit
import Network

@main
final class AppDelegate: UIResponder, UIApplicationDelegate {
    var window: UIWindow?

    func application(_ application: UIApplication, didFinishLaunchingWithOptions options: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
        cacheDevelopmentBuild()
        let window = UIWindow(frame: UIScreen.main.bounds)
        window.rootViewController = PodcastViewController()
        window.makeKeyAndVisible()
        self.window = window
        return true
    }

    func applicationDidEnterBackground(_ application: UIApplication) {
        (window?.rootViewController as? PodcastViewController)?.savePlayback()
    }

    func applicationDidBecomeActive(_ application: UIApplication) {
        Task { await PodcastRoute.prepare() }
        (window?.rootViewController as? PodcastViewController)?.sendPlayback()
    }
}

// 先触发 Shadowrocket 的 IP 路由，不依赖 MagicDNS。只握手，不发送应用数据。
// 地址对应 nginx.conf 的 Tailscale IP，实际请求仍使用原域名和 HTTPS。
func warmPodcastRoute() {
    guard let server = Bundle.main.object(forInfoDictionaryKey: "PodcastServerURL") as? String,
          URL(string: server)?.host == "powerlinux.taild6a905.ts.net" else { return }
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

// IP 握手触发路由，域名 HTTPS 请求确认 App 实际使用的入口。多个调用共享检查。
@MainActor
enum PodcastRoute {
    private static var pending: Task<Void, Never>?

    static func prepare() async {
        if let pending { return await pending.value }
        guard let server = Bundle.main.object(forInfoDictionaryKey: "PodcastServerURL") as? String,
              let url = URL(string: server) else { return }
        let task = Task {
            for attempt in 0..<3 {
                warmPodcastRoute()
                var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData,
                                         timeoutInterval: 2)
                request.httpMethod = "HEAD"
                if let (_, response) = try? await URLSession.shared.data(for: request),
                   let http = response as? HTTPURLResponse, (200..<400).contains(http.statusCode) { return }
                if attempt < 2 { try? await Task.sleep(nanoseconds: 400_000_000) }
            }
            // 探测失败仍允许真实请求，避免 HEAD 不可用时锁死播放。
        }
        pending = task
        await task.value
        pending = nil
    }
}

final class LocalFont: NSObject, WKURLSchemeHandler {
    func webView(_ webView: WKWebView, start task: WKURLSchemeTask) {
        guard let url = task.request.url,
              let file = Bundle.main.url(forResource: "SarasaMonoSC-Regular", withExtension: "woff2"),
              let data = try? Data(contentsOf: file, options: .mappedIfSafe),
              let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
                  headerFields: ["Content-Type": "font/woff2", "Access-Control-Allow-Origin": "*"]) else {
            task.didFailWithError(URLError(.fileDoesNotExist))
            return
        }
        task.didReceive(response)
        task.didReceive(data)
        task.didFinish()
    }

    func webView(_ webView: WKWebView, stop task: WKURLSchemeTask) {}
}

@MainActor
final class PodcastViewController: UIViewController, WKNavigationDelegate, WKScriptMessageHandler {
    private struct Message: Decodable {
        let action: String
        let sequence: Int?
        let episode: Episode?
        let episodes: [Episode]?
        let id: String?
        let speed: Double?
        let volume: Double?
        let mixesWithMusic: Bool?
        let position: Double?
        let revision: Int?
    }

    private static let channel = "podcastPlayback"
    private let playback = Playback()
    private var webView: WKWebView!
    private var home: URL?
    private var pageReady = false
    private var sending = false
    private var needsSnapshot = false
    private var pageGeneration = 0

    override func loadView() {
        let configuration = WKWebViewConfiguration()
        configuration.setURLSchemeHandler(LocalFont(), forURLScheme: "podcast-font")
        configuration.userContentController.add(self, name: Self.channel)
        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.navigationDelegate = self
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        // 列表在网页内部滚动，外层回弹会把底部播放器一起拉走。
        webView.scrollView.bounces = false
        webView.isOpaque = false
        webView.backgroundColor = UIColor(white: 0.09, alpha: 1)
        self.webView = webView
        view = webView
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        playback.onChange = { [weak self] in self?.sendPlayback() }
        loadInterface()
    }

    private func loadInterface() {
        pageReady = false
        sending = false
        needsSnapshot = false
        pageGeneration += 1
        playback.sequence = 0
        guard let server = Bundle.main.object(forInfoDictionaryKey: "PodcastServerURL") as? String,
              let url = URL(string: server), url.scheme == "https", url.host != nil,
              let html = resource("index", "html"), let script = resource("app", "js"),
              var css = resource("style", "css") else {
            webView.loadHTMLString("<meta charset='utf-8'>无法读取播客界面或服务器配置。", baseURL: nil)
            return
        }
        home = url
        for file in Bundle.main.urls(forResourcesWithExtension: "svg", subdirectory: "icons") ?? [] {
            guard let data = try? Data(contentsOf: file) else { continue }
            css = css.replacingOccurrences(of: "url(icons/\(file.lastPathComponent))",
                with: "url(data:image/svg+xml;base64,\(data.base64EncodedString()))")
        }
        css = css.replacingOccurrences(of: "url(\"fonts/", with: "url(\"podcast-font://local/")
        let document = html
            .replacingOccurrences(of: "<link rel=\"stylesheet\" href=\"style.css\">",
                                  with: "<meta http-equiv=\"Content-Security-Policy\" content=\"media-src 'none'\"><style>\(css)</style>")
            .replacingOccurrences(of: "<script src=\"app.js\"></script>",
                                  with: "<script>document.documentElement.classList.add('standalone');\n\(script)</script>")
        webView.loadSimulatedRequest(URLRequest(url: url), responseHTML: document)
    }

    private func resource(_ name: String, _ ext: String) -> String? {
        guard let url = Bundle.main.url(forResource: name, withExtension: ext) else { return nil }
        return try? String(contentsOf: url, encoding: .utf8)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        loadInterface()
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard let url = action.request.url, url != home else {
            decisionHandler(.allow)
            return
        }
        decisionHandler(.cancel)
        if action.navigationType == .linkActivated, ["https", "http"].contains(url.scheme) {
            UIApplication.shared.open(url)
        }
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.name == Self.channel, message.frameInfo.isMainFrame,
              message.frameInfo.request.url == home,
              JSONSerialization.isValidJSONObject(message.body),
              let data = try? JSONSerialization.data(withJSONObject: message.body),
              let command = try? JSONDecoder().decode(Message.self, from: data) else { return }

        if let sequence = command.sequence {
            guard sequence > playback.sequence else { return }
            playback.sequence = sequence
        }
        switch command.action {
        case "warmRoute":
            let generation = pageGeneration
            Task {
                await PodcastRoute.prepare()
                guard generation == pageGeneration else { return }
                webView.evaluateJavaScript("window.podcastRouteReady?.()", completionHandler: nil)
            }
        case "ready":
            pageReady = true
            sendPlayback()
        case "load":
            if let episode = command.episode, let speed = command.speed { playback.load(episode, speed: speed) }
        case "queue":
            if let id = command.id, let episodes = command.episodes { playback.replaceQueue(after: id, with: episodes) }
        case "play": playback.play()
        case "pause": playback.pause()
        case "clear": playback.clear()
        case "seek":
            if let position = command.position { playback.seek(to: position) }
        case "speed":
            if let speed = command.speed { playback.setSpeed(speed) }
        case "volume":
            if let volume = command.volume { playback.setVolume(volume) }
        case "mixing":
            if let enabled = command.mixesWithMusic { playback.setMixesWithMusic(enabled) }
        case "ack":
            if let revision = command.revision { playback.acknowledge(revision) }
        default: break
        }
    }

    func savePlayback() {
        playback.checkpoint()
        sendPlayback()
    }

    func sendPlayback() {
        guard pageReady else { return }
        guard !sending else { needsSnapshot = true; return }
        guard let data = try? JSONEncoder().encode(playback.snapshot),
              let value = try? JSONSerialization.jsonObject(with: data) else { return }
        sending = true
        let generation = pageGeneration
        webView.callAsyncJavaScript("window.receivePodcastPlayback(state)", arguments: ["state": value],
                                   in: nil, in: .page) { [weak self] _ in
            guard let self, self.pageGeneration == generation else { return }
            self.sending = false
            if self.needsSnapshot {
                self.needsSnapshot = false
                self.sendPlayback()
            }
        }
    }
}

// Keep the installed development build available for the paired Mac to re-sign.
private func cacheDevelopmentBuild() {
    guard _isDebugAssertConfiguration() else { return }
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
