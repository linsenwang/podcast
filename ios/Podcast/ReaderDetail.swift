import SwiftUI
import WebKit
import AVKit
import SafariServices

// 进入未读文章后，列表行可能消失。保留打开时的文章，状态仍以共享数据为准。
struct ReaderDetail: View {
    let snapshot: ReaderArticle
    @ObservedObject var store: ReaderStore
    @State private var opened = false
    @State private var browser: ArticleLink?

    var body: some View {
        let feed = store.feeds.first { $0.url == snapshot.feedURL }
        let article = feed?.articles.first { $0.guid == snapshot.guid } ?? snapshot
        ArticleWebView(article: article, source: feed?.title.displayText ?? "",
                       sourceURL: feed?.sourceURL, browser: $browser)
            .id(article.id)
            .navigationTitle(feed?.title.displayText ?? "文章")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button { store.toggleRead(article) } label: {
                        Image(systemName: article.isRead ? "circle" : "circle.inset.filled")
                    }
                    .accessibilityIdentifier("reader.read")
                    .accessibilityLabel(article.isRead ? "标为未读" : "标为已读")
                    .accessibilityValue(article.isRead ? "已读" : "未读")
                }
            }
            .fullScreenCover(item: $browser) { link in
                ArticleBrowser(url: link.url).ignoresSafeArea()
            }
            .onAppear {
                if !opened {
                    opened = true
                    store.markRead([article])
                }
            }
    }
}

private struct ArticleLink: Identifiable {
    let url: URL
    var id: URL { url }
}

private struct ArticleBrowser: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> SFSafariViewController {
        let view = SFSafariViewController(url: url)
        view.preferredControlTintColor = UIColor(Color.podcast)
        view.dismissButtonStyle = .done
        return view
    }

    func updateUIViewController(_ controller: SFSafariViewController, context: Context) {}
}

// 只有影响正文展示的属性参与比较。切换已读、星标时保留阅读位置和正在播放的媒体。
struct ReaderArticlePage: Equatable {
    private let body: String
    private let isHTML: Bool
    let title: String
    private let date: Date?
    private let link: URL?
    private let base: URL?

    init(article: ReaderArticle, sourceURL: URL?) {
        if let html = article.html, !html.isEmpty {
            body = html
            isHTML = true
        } else {
            body = article.text.isEmpty ? "此订阅源没有提供正文。" : article.text
            isHTML = false
        }
        title = article.title.displayText
        date = article.date
        link = ReaderSource.webURL(article.link?.absoluteString)
        // 使用解析正文媒体时的同一基址。只有旧缓存需要回退到订阅源地址。
        base = link ?? ReaderSource.contentBase(article.contentBase)
            ?? ReaderSource.contentBase(sourceURL) ?? ReaderSource.contentBase(article.feedURL)
    }

    func script() throws -> String {
        // 纯文本和图文共用同一套排版，纯文本须先转义再保留换行。
        let html = isHTML ? body : ReaderBody.plainHTML(body)
        let values = [html, title, date?.formatted(date: .long, time: .shortened) ?? "",
                      link?.absoluteString ?? "", base?.absoluteString ?? ""]
        let data = try JSONEncoder().encode(values)
        let script = """
        const [body, title, time, link, base] = \(String(decoding: data, as: UTF8.self));
        const heading = document.querySelector('h1');
        heading.textContent = title;
        document.querySelector('time').textContent = time;
        if (link) {
            const anchor = document.createElement('a');
            anchor.href = link;
            anchor.textContent = title;
            heading.replaceChildren(anchor);
        }
        const template = document.createElement('template');
        template.innerHTML = body;
        const root = template.content;
        root.querySelectorAll('script,style,link,base,meta,object,embed,form,svg,template,noscript').forEach(el => el.remove());
        // 清除源站的 id 和 name 前保留脚注目标，往返跳转无需打开 Safari。
        const targets = new Map();
        for (const el of root.querySelectorAll('[id],a[name]')) {
            const key = el.id || el.getAttribute('name');
            if (key && !targets.has(key)) targets.set(key, el);
        }
        const lead = root.querySelector('img');
        for (const el of root.querySelectorAll('*')) {
            const size = el.matches('img') && [Number(el.getAttribute('width')), Number(el.getAttribute('height'))];
            for (const attr of Array.from(el.attributes)) {
                if (!['href','src','srcset','alt','title','poster','type','colspan','rowspan','lang','dir'].includes(attr.name))
                    el.removeAttribute(attr.name);
            }
            if (el.matches('a[href]')) {
                try {
                    const raw = el.getAttribute('href').trim();
                    if (raw.startsWith('#')) {
                        const target = targets.get(decodeURIComponent(raw.slice(1)));
                        if (target) {
                            el.setAttribute('href', '#');
                            el.addEventListener('click', event => {
                                event.preventDefault();
                                target.scrollIntoView();
                            });
                            continue;
                        }
                        if (!link) throw new Error();
                    }
                    const dest = new URL(!base && raw.startsWith('//') ? 'https:' + raw : raw, base || undefined);
                    if (!raw || !['http:', 'https:'].includes(dest.protocol) || dest.username || dest.password)
                        throw new Error();
                    el.href = dest.href;
                } catch { el.removeAttribute('href'); }
            }
            if (size) {
                // 保留合理的固有宽高，让 WebKit 在图片到达之前就能按比例留位。
                if (size.every(n => Number.isInteger(n) && n > 0 && n <= 16384)) {
                    el.width = size[0];
                    el.height = size[1];
                }
                if (el !== lead) el.loading = 'lazy';
                el.decoding = 'async';
            }
            if (el.matches('iframe')) {
                el.setAttribute('sandbox','allow-scripts allow-same-origin allow-presentation');
                el.setAttribute('allowfullscreen','');
                el.setAttribute('allow','picture-in-picture; fullscreen; encrypted-media');
                el.referrerPolicy = 'origin';
            }
            if (el.matches('video,audio')) {
                el.controls = true;
                el.playsInline = true;
                el.preload = 'metadata';
            }
        }
        targets.clear();
        // IT 之家快讯一条新闻对应一张两列表格。图片列不能跟着标题长短伸缩。
        for (const table of root.querySelectorAll('table')) {
            if (table.rows.length !== 1) continue;
            const cells = table.rows[0].cells;
            if (cells.length === 2 && cells[0].querySelector('img') &&
                !cells[0].textContent.trim() && cells[1].querySelector('a') && cells[1].textContent.trim()) {
                table.className = 'digest';
            }
        }
        document.querySelector('article').append(root);

        // 原生播放器使用文档坐标，滚动由 WKWebView 自己处理。图片载入或旋转时才重新定位。
        let unwatch;
        window.stopWatchingReaderVideo = id => unwatch?.(id);
        window.watchReaderVideo = (index, embedded, id) => {
            unwatch?.();
            const target = embedded
                ? Array.from(document.querySelectorAll('iframe')).find(f => f.contentWindow === window.frames[index])
                : document.querySelectorAll('video')[index];
            if (!target) return null;
            const rect = () => {
                const r = target.getBoundingClientRect();
                return {id, x:r.left + scrollX, y:r.top + scrollY, width:r.width, height:r.height,
                        scale:window.visualViewport?.scale ?? 1};
            };
            // 多张图片常在同一帧完成加载，合并布局读取，只在视频移动时跨进程传递坐标。
            let last = rect(), pending;
            const update = () => {
                if (pending != null) return;
                pending = requestAnimationFrame(() => {
                    pending = null;
                    const next = rect();
                    if (last.x === next.x && last.y === next.y && last.scale === next.scale &&
                        last.width === next.width && last.height === next.height) return;
                    last = next;
                    window.webkit?.messageHandlers?.readerMovie?.postMessage(next).catch(() => {});
                });
            };
            const observer = new ResizeObserver(update);
            observer.observe(document.body);
            observer.observe(target);
            window.addEventListener('resize', update);
            window.visualViewport?.addEventListener('resize', update);
            document.addEventListener('load', update, true);
            unwatch = stopped => {
                if (stopped && id !== stopped) return;
                unwatch = null;
                if (pending != null) cancelAnimationFrame(pending);
                observer.disconnect();
                window.removeEventListener('resize', update);
                window.visualViewport?.removeEventListener('resize', update);
                document.removeEventListener('load', update, true);
            };
            return last;
        };
        """
        return script
    }
}

// 正文与播放器不共享应用或 Safari 的登录态。订阅内容仅在受限的主页面里展示。
private struct ArticleWebView: UIViewControllerRepresentable {
    @EnvironmentObject private var library: Library
    @Environment(\.scenePhase) private var phase
    let article: ReaderArticle
    let source: String
    let sourceURL: URL?
    @Binding var browser: ArticleLink?

    func makeCoordinator() -> Coordinator { Coordinator(browser: $browser) }

    func makeUIViewController(context: Context) -> ArticleController {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.allowsInlineMediaPlayback = true
        configuration.allowsPictureInPictureMediaPlayback = true
        configuration.userContentController.addScriptMessageHandler(context.coordinator,
            contentWorld: .defaultClient, name: "readerMovie")
        configuration.mediaTypesRequiringUserActionForPlayback = .all
        let view = WKWebView(frame: .zero, configuration: configuration)
        view.isOpaque = false
        view.backgroundColor = .systemBackground
        view.navigationDelegate = context.coordinator
        let host = ArticleController(webView: view, playback: library.player)
        context.coordinator.host = host
        return host
    }

    func updateUIViewController(_ host: ArticleController, context: Context) {
        let view = host.webView
        context.coordinator.active = phase == .active
        let page = ReaderArticlePage(article: article, sourceURL: sourceURL)
        host.articleTitle = page.title
        host.source = source
        // 返回前台的自动刷新可能更新同一篇文章，不能中断仍由 AVKit 接管的视频。
        guard context.coordinator.page != page, !host.hasVideo,
              let script = try? page.script() else {
            context.coordinator.restoreIfNeeded()
            return
        }
        let controller = view.configuration.userContentController
        controller.removeAllUserScripts()
        // 用隔离的脚本环境处理惰性模板，先去掉活动内容，再挂到页面上。
        controller.addUserScript(WKUserScript(source: script, injectionTime: .atDocumentEnd,
                                              forMainFrameOnly: true, in: .defaultClient))
        // 只有用户实际播放的直链视频和自建播放器才交接给 AVKit。第三方 iframe 仍使用网页播放器。
        #if targetEnvironment(simulator)
        let localMedia = "url => url.protocol === 'http:' && url.hostname === '127.0.0.1'"
        #else
        let localMedia = "url => false"
        #endif
        let playback = """
        (() => {
            const localMedia = \(localMedia);
            if (window !== top && !localMedia(location) && !['https://powerlinux.taild6a905.ts.net:9443',
                                    'https://huygens.taild6a905.ts.net:8443'].includes(location.origin)) return;
            if (window !== top) {
                const inline = event => {
                    if (event.target instanceof HTMLVideoElement) event.target.playsInline = true;
                };
                document.addEventListener('loadedmetadata', inline, true);
                document.addEventListener('play', inline, true);
                document.addEventListener('DOMContentLoaded', () => {
                    document.querySelectorAll('video').forEach(v => v.playsInline = true);
                });
            }
            document.addEventListener('play', async event => {
                const video = event.target;
                if (!(video instanceof HTMLVideoElement) || !event.isTrusted || video.paused) return;
                const src = video.currentSrc || video.src;
                if (!src || video.mediaKeys || video.webkitPresentationMode === 'picture-in-picture') return;
                const dest = new URL(src, document.baseURI);
                if (dest.protocol !== 'https:' && !localMedia(dest)) return;
                if (window !== top && dest.origin !== location.origin) return;
                if (video.dataset.webOnly) return;
                let index = -1;
                if (window === top) index = Array.from(document.querySelectorAll('video')).indexOf(video);
                else for (let i = 0; i < top.length; i++) {
                    if (top.frames[i] === window) { index = i; break; }
                }
                if (index < 0) return;
                const info = {src:dest.href, position:video.currentTime, rate:video.playbackRate, index};
                video.pause();
                try {
                    const time = await window.webkit.messageHandlers.readerMovie.postMessage(info);
                    if (Number.isFinite(time)) video.currentTime = time;
                } catch {
                    video.dataset.webOnly = 'true';
                    video.controls = true;
                }
            }, true);
        })();
        """
        controller.addUserScript(WKUserScript(source: playback, injectionTime: .atDocumentStart,
                                              forMainFrameOnly: false, in: .defaultClient))
        context.coordinator.display(page, in: view)
    }

    private static func loadPage(_ view: WKWebView) {
        #if targetEnvironment(simulator)
        view.loadHTMLString(Self.page, baseURL: nil)
        #else
        view.loadHTMLString(Self.page, baseURL: URL(string: "https://reader.invalid/"))
        #endif
    }

    static func dismantleUIViewController(_ host: ArticleController, coordinator: Coordinator) {
        host.stopVideo()
        coordinator.host = nil
        let view = host.webView
        view.configuration.userContentController.removeAllUserScripts()
        view.configuration.userContentController.removeScriptMessageHandler(forName: "readerMovie", contentWorld: .defaultClient)
        view.pauseAllMediaPlayback()
        view.stopLoading()
        view.navigationDelegate = nil
    }

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate, WKScriptMessageHandlerWithReply {
        private(set) var page: ReaderArticlePage?
        private var recovery: (offset: CGFloat, loading: Bool)?
        var active = false
        weak var host: ArticleController?
        let browser: Binding<ArticleLink?>

        init(browser: Binding<ArticleLink?>) { self.browser = browser }

        func display(_ page: ReaderArticlePage, in webView: WKWebView) {
            if self.page != nil {
                recovery = (recovery?.offset ?? webView.scrollView.contentOffset.y, true)
            }
            self.page = page
            ArticleWebView.loadPage(webView)
        }

        // iOS 可能在后台单独回收 WebKit。等文章重新可见再用原有脚本恢复，避免反复拉起进程。
        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            guard page != nil else { return }
            let wasLoading = recovery?.loading == true
            recovery = (recovery?.offset ?? webView.scrollView.contentOffset.y, false)
            if !wasLoading { restoreIfNeeded() }
        }

        func restoreIfNeeded() {
            guard active, recovery?.loading == false, let host, host.webView.window != nil else { return }
            recovery?.loading = true
            ArticleWebView.loadPage(host.webView)
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            guard let saved = recovery, saved.loading else { return }
            recovery = nil
            let scroll = webView.scrollView
            let bottom = scroll.contentSize.height - scroll.bounds.height + scroll.adjustedContentInset.bottom
            let y = max(-scroll.adjustedContentInset.top, min(bottom, saved.offset))
            scroll.setContentOffset(CGPoint(x: 0, y: y), animated: false)
            host?.restoreVideoFrame()
        }

        func userContentController(_ userContentController: WKUserContentController,
                                   didReceive message: WKScriptMessage,
                                   replyHandler: @escaping @MainActor @Sendable (Any?, String?) -> Void) {
            guard let host, let info = message.body as? [String: Any] else {
                replyHandler(nil, "页面已关闭")
                return
            }
            if message.frameInfo.isMainFrame, info["id"] != nil {
                host.updateVideoFrame(info)
                replyHandler(nil, nil)
                return
            }
            guard host.webView.window != nil, let index = info["index"] as? Int, index >= 0,
                  let url = ReaderSource.webURL(info["src"] as? String),
                  let position = info["position"] as? Double, position.isFinite,
                  let rate = info["rate"] as? Double, rate.isFinite,
                  Self.supports(url, in: message.frameInfo) else {
                replyHandler(nil, "保留网页播放")
                return
            }
            host.play(url: url, position: max(0, position), rate: Float(min(4, max(0.25, rate))),
                      index: index, embedded: !message.frameInfo.isMainFrame, reply: replyHandler)
        }

        private static func supports(_ url: URL, in frame: WKFrameInfo) -> Bool {
            #if targetEnvironment(simulator)
            if url.host == "127.0.0.1" && url.scheme == "http" {
                let source = frame.securityOrigin
                return frame.isMainFrame || (source.host == url.host && source.protocol == "http" && source.port == url.port)
            }
            #endif
            guard url.scheme == "https" else { return false }
            if frame.isMainFrame { return true }
            let origin = frame.securityOrigin
            return origin.protocol == "https" && origin.host == url.host && origin.port == url.port &&
                ((origin.host == "powerlinux.taild6a905.ts.net" && origin.port == 9443) ||
                 (origin.host == "huygens.taild6a905.ts.net" && origin.port == 8443))
        }

        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                     decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void) {
            let url = action.request.url
            if action.targetFrame?.isMainFrame == false {
                decisionHandler(.allow)
            } else if action.navigationType == .other, action.targetFrame != nil,
                      url?.absoluteString == "about:blank" || url?.absoluteString == "https://reader.invalid/" {
                decisionHandler(.allow)
            } else {
                decisionHandler(.cancel)
                if action.navigationType == .linkActivated, let link = ReaderSource.webURL(url?.absoluteString) {
                    browser.wrappedValue = ArticleLink(url: link)
                }
            }
        }
    }

    private static var page: String {
        #if targetEnvironment(simulator)
        let local = "http://127.0.0.1:*"
        #else
        let local = ""
        #endif
        let players = """
        https://*.ts.net:9443 https://*.ts.net:8443 https://www.bilibili.com https://player.bilibili.com \
        https://www.youtube-nocookie.com https://youtube.com https://www.youtube.com \
        https://player.vimeo.com https://platform.twitter.com
        """
        return """
        <!doctype html><html lang="zh-Hans"><head><meta charset="utf-8">
        <meta name="viewport" content="width=device-width,initial-scale=1">
        <meta name="referrer" content="no-referrer">
        <meta http-equiv="Content-Security-Policy" content="default-src 'none'; base-uri 'none'; form-action 'none';
        style-src 'unsafe-inline'; img-src https: data: \(local); media-src https: \(local); frame-src \(players) \(local)">
        <style>
        :root { color-scheme:light dark; font:-apple-system-body; -webkit-text-size-adjust:100% }
        body { margin:20px; overflow-wrap:anywhere }
        h1 { font:-apple-system-title3; font-weight:bold; margin:0 0 12px }
        h1 a { color:inherit }
        a { color:#2f6fe4; text-decoration:none }
        @media (prefers-color-scheme:dark) { a { color:#4f8cff } }
        time { font:-apple-system-subheadline; opacity:0.65 }
        body, h1, time, table { font-family:"PingFang SC", -apple-system, sans-serif; line-height:1.5 }
        article { border-top:0.5px solid #8886; padding-top:16px; margin-top:16px }
        article > :first-child { margin-top:0 }
        figure { margin:1em 0 }
        blockquote { margin:1em 0; padding-left:1em; border-left:3px solid #8886 }
        pre, table { display:block; overflow-x:auto }
        img, video, iframe, audio { display:block; max-width:100%; height:auto; margin:12px auto }
        table.digest { display:table; table-layout:fixed; width:100%; border-collapse:collapse }
        .digest + .digest { border-top:0.5px solid #8886 }
        .digest td { vertical-align:top; padding:16px 0 }
        .digest td:first-child { width:clamp(108px, 38%, 200px); padding-right:12px }
        .digest img { width:100%; aspect-ratio:4/3; object-fit:cover; border-radius:6px; margin:2px 0 0 }
        .digest p { font-size:0.91rem; margin:0 }
        .digest p:first-child { font-size:1rem }
        .digest p:first-child a { color:inherit }
        iframe, video { width:100%; aspect-ratio:16/9; border:0; background:#111 }
        </style></head><body><h1></h1><time></time><article></article>
        </body></html>
        """
    }
}

// 让 AVKit 成为文章的子控制器。只有用户点全屏键时才由系统展开。
private final class ArticleController: UIViewController {
    let webView: WKWebView
    private let playback: Playback
    var articleTitle = ""
    var source = ""
    private var video: (id: String, index: Int, embedded: Bool)?
    var hasVideo: Bool { video != nil }
    private var controller: AVPlayerViewController?
    private var reply: (@MainActor @Sendable (Any?, String?) -> Void)?
    private var status: NSKeyValueObservation?
    private var playing: NSKeyValueObservation?
    private var videoRect = CGRect.zero

    init(webView: WKWebView, playback: Playback) {
        self.webView = webView
        self.playback = playback
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError() }
    override func loadView() { view = webView }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        (webView.navigationDelegate as? ArticleWebView.Coordinator)?.restoreIfNeeded()
    }

    func play(url: URL, position: Double, rate: Float, index: Int, embedded: Bool,
              reply: @escaping @MainActor @Sendable (Any?, String?) -> Void) {
        stopVideo()
        video = (UUID().uuidString, index, embedded)
        self.reply = reply
        watchVideoFrame { [weak self] in
            self?.startVideo(url: url, position: position, rate: rate)
        }
    }

    func restoreVideoFrame() {
        // 内容进程重启不影响 AVPlayer。只恢复坐标监听，不重新加载媒体。
        if controller != nil { watchVideoFrame() }
    }

    private func watchVideoFrame(onReady: (() -> Void)? = nil) {
        guard let video else { return }
        webView.callAsyncJavaScript("return window.watchReaderVideo(index, embedded, id)",
                                    arguments: ["index": video.index, "embedded": video.embedded, "id": video.id],
                                    in: nil, in: .defaultClient) { [weak self] result in
            guard let self, self.video?.id == video.id else { return }
            guard case let .success(value) = result, let info = value as? [String: Any],
                  self.updateVideoFrame(info) else {
                if self.controller == nil { self.stopVideo(failed: true) }
                return
            }
            onReady?()
        }
    }

    @discardableResult func updateVideoFrame(_ info: [String: Any]) -> Bool {
        guard let id = info["id"] as? String, id == video?.id,
              let x = info["x"] as? Double, let y = info["y"] as? Double,
              let width = info["width"] as? Double, let height = info["height"] as? Double,
              x.isFinite, y.isFinite, width.isFinite, height.isFinite, width > 0, height > 0 else { return false }
        videoRect = CGRect(x: x, y: y, width: width, height: height)
        layoutPlayer()
        return true
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        layoutPlayer()
    }

    private func layoutPlayer() {
        guard let controller, controller.view.superview === webView.scrollView else { return }
        let scale = webView.scrollView.zoomScale
        controller.view.frame = videoRect.applying(CGAffineTransform(scaleX: scale, y: scale))
    }

    private func startVideo(url: URL, position: Double, rate: Float) {
        let controller = AVPlayerViewController()
        self.controller = controller
        controller.entersFullScreenWhenPlaybackBegins = false
        controller.allowsPictureInPicturePlayback = true
        controller.updatesNowPlayingInfoCenter = false
        addChild(controller)
        controller.view.accessibilityIdentifier = "reader.video"
        webView.scrollView.addSubview(controller.view)
        layoutPlayer()
        controller.didMove(toParent: self)
        let player = AVPlayer(url: url)
        playback.prepareVideo(player, title: articleTitle, artist: source)
        controller.player = player
        // 播客可能在另一个标签页接管了系统媒体控制，回到文章再次播放时取回。
        playing = player.observe(\.rate, options: [.new]) { [weak self] player, change in
            guard let rate = change.newValue, rate > 0 else { return }
            Task { @MainActor in
                guard let self, self.controller?.player === player, player.rate > 0 else { return }
                self.playback.prepareVideo(player, title: self.articleTitle, artist: self.source)
            }
        }
        status = player.currentItem?.observe(\.status, options: [.initial, .new]) { [weak self] item, _ in
            guard item.status == .failed else { return }
            Task { @MainActor in
                if self?.controller?.player?.currentItem === item { self?.stopVideo(failed: true) }
            }
        }
        if position > 0 { player.seek(to: CMTime(seconds: position, preferredTimescale: 600)) }
        if #available(iOS 16, *) { player.defaultRate = rate }
        player.playImmediately(atRate: rate)
    }

    func stopVideo(failed: Bool = false) {
        // 切换视频时新监听会替换旧监听，页面关闭时无需再启动 WebKit 执行脚本。
        if failed, let video {
            webView.callAsyncJavaScript("window.stopWatchingReaderVideo?.(id)", arguments: ["id": video.id],
                                        in: nil, in: .defaultClient, completionHandler: nil)
        }
        video = nil
        status = nil
        playing = nil
        let player = controller?.player
        let time = player?.currentTime().seconds ?? 0
        player?.pause()
        controller?.player = nil
        controller?.willMove(toParent: nil)
        controller?.view.removeFromSuperview()
        controller?.removeFromParent()
        controller = nil
        if let player { playback.finishVideo(player) }
        if failed { reply?(nil, "请在网页中重试") }
        else { reply?(time.isFinite ? time : 0, nil) }
        reply = nil
    }
}
