import SwiftUI
import Combine

// 播客和资料库共用单集列表，仅播客导航栈需要为播放栏留出空间。
private enum MiniPlayerVisible: EnvironmentKey {
    static let defaultValue = false
}

private extension EnvironmentValues {
    var showsMiniPlayer: Bool {
        get { self[MiniPlayerVisible.self] }
        set { self[MiniPlayerVisible.self] = newValue }
    }
}

private struct MiniPlayerInset: ViewModifier {
    @Environment(\.showsMiniPlayer) private var showsMiniPlayer
    @EnvironmentObject private var library: Library

    func body(content: Content) -> some View {
        content.safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 0) {
                if let undo = library.undo {
                    HStack(spacing: 10) {
                        Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                        Text("已标记 \(undo.previous.count) 集完播").font(.subheadline)
                        Spacer(minLength: 0)
                        Button("撤销", action: library.undoComplete).font(.headline).frame(minHeight: 44)
                        Button(action: library.dismissUndo) {
                            Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                                .frame(width: 40, height: 44)
                        }.accessibilityLabel("关闭提示")
                    }
                    .padding(.leading, 14).padding(.trailing, 4).padding(.vertical, 3)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
                    .shadow(color: .black.opacity(0.10), radius: 10, y: 3)
                    .padding(.horizontal, 12).padding(.bottom, 8)
                }
                if showsMiniPlayer && library.current != nil {
                    Color.clear.frame(height: MiniPlayer.height + MiniPlayer.bottomSpacing)
                        .allowsHitTesting(false)
                }
            }
        }
        .onDisappear { library.dismissUndo() }
    }
}

extension View {
    // 整行长按菜单和拖动排序会抢走滚动条的手势。只缩进行内容，保留系统滚动条的位置。
    @ViewBuilder func scrollableList() -> some View {
        if #available(iOS 17, *) {
            listStyle(.plain).contentMargins(.trailing, TimelineLayout.indicatorMargin, for: .scrollContent)
        } else {
            listStyle(.inset)
        }
    }

    @ViewBuilder func alignSeparatorToContent() -> some View {
        if #available(iOS 16, *) { alignedSeparator(insets: nil, hideBottom: false) }
        else { self }
    }

    @available(iOS 16, *)
    fileprivate func alignedSeparator(insets: EdgeInsets?, hideBottom: Bool) -> some View {
        alignmentGuide(.listRowSeparatorLeading) { _ in
            insets == nil ? 0 : TimelineLayout.margin
        }
        .alignmentGuide(.listRowSeparatorTrailing) { size in
            insets == nil ? size[.listRowSeparatorTrailing] : size.width
        }
        .listRowSeparator(hideBottom ? .hidden : .automatic, edges: .bottom)
    }

    func reservingMiniPlayer() -> some View { modifier(MiniPlayerInset()) }

    func firstListRow(_ first: Bool = true) -> some View {
        listRowSeparator(first ? .hidden : .automatic, edges: .top)
    }
}

extension Color {
    static func control(active: Bool) -> Color {
        active ? .podcast : .secondary
    }

    static let podcast = Color(uiColor: UIColor { trait in
        trait.userInterfaceStyle == .dark
            ? UIColor(red: 0x4F / 255, green: 0x8C / 255, blue: 1, alpha: 1)
            : UIColor(red: 0x2F / 255, green: 0x6F / 255, blue: 0xE4 / 255, alpha: 1)
    })
}

func length(_ duration: Double) -> String {
    let seconds = max(1, Int(exactly: duration.rounded(.towardZero)) ?? 0)
    if seconds < 60 { return "\(seconds) 秒" }
    if seconds < 3600 { return "\(seconds / 60) 分钟" }
    let rest = seconds / 60 % 60
    return "\(seconds / 3600) 小时" + (rest > 0 ? " \(rest) 分" : "")
}

func fileSize(_ bytes: Int64) -> String {
    ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
}

struct SourceArtwork: View {
    let title: String
    let seed: String

    private var tint: Color {
        let colors: [Color] = [.indigo, .teal, .blue, .orange, .purple, .mint, .pink]
        return colors[seed.utf8.reduce(0) { ($0 * 31 + Int($1)) % colors.count }]
    }

    var body: some View {
        let initials = String(title.displayText.trimmingCharacters(in: .whitespacesAndNewlines).prefix(2))
        GeometryReader { geo in
            let size = min(geo.size.width, geo.size.height)
            LinearGradient(colors: [tint, tint.opacity(0.65)], startPoint: .topLeading, endPoint: .bottomTrailing)
                .overlay(Color.black.opacity(0.12))
                .overlay {
                    if initials.isEmpty {
                        Image(systemName: "dot.radiowaves.left.and.right")
                    } else {
                        Text(initials).lineLimit(1)
                    }
                }
                .font(.system(size: size * 0.34, weight: .bold, design: .rounded))
                .foregroundStyle(.white)
        }
        .accessibilityHidden(true)
    }
}

struct Cover: View {
    let episode: Episode
    var radius: CGFloat = 8
    var fadeIn = false
    var sizeForArtwork: ((CGSize) -> CGSize)?
    @State private var loaded: (url: URL, image: UIImage)?

    private var artwork: UIImage? {
        guard let url = episode.artwork else { return nil }
        // 展开时首帧就复用迷你播放器缓存的图片，避免背景先显示占位色。
        return loaded?.url == url ? loaded?.image : PodcastArtwork.cached(url)
    }

    var body: some View {
        let image = artwork
        let size = sizeForArtwork?(image?.size ?? CGSize(width: 1, height: 1))
        Color(uiColor: .secondarySystemBackground).overlay {
            if let art = image {
                Image(uiImage: art).resizable().scaledToFill()
            } else {
                SourceArtwork(title: episode.artist, seed: episode.feed)
            }
        }
        // 同一张图只改变裁切框的大小，避免原图和方形缩略图之间变成两个视图交叉淡化。
        .frame(width: size?.width, height: size?.height)
        .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: radius, style: .continuous).stroke(.primary.opacity(0.08)))
        .accessibilityHidden(true)
        .task(id: episode.artwork) {
            guard let url = episode.artwork else { loaded = nil; return }
            guard loaded?.url != url else { return }
            if let cached = PodcastArtwork.cached(url) {
                loaded = (url, cached)
                return
            }
            loaded = nil
            guard let image = await PodcastArtwork.image(for: url), !Task.isCancelled else { return }
            withAnimation(fadeIn ? .easeOut(duration: 0.16) : nil) { loaded = (url, image) }
        }
        .onDisappear { loaded = nil }
    }
}

// 只有呈现面板的外层需要观察这个状态，切换播放器时无需重建单集列表。
private final class PlayerPresentation: ObservableObject {
    @Published var showing = false
}

struct LibraryView: View {
    @EnvironmentObject private var library: Library
    @EnvironmentObject private var playlists: Playlists
    @State private var downloadMessage: String?
    @StateObject private var presentation = PlayerPresentation()

    var body: some View {
        episodeDialogs(LibraryTabs(presentation: presentation), inPlayer: false)
            .onChange(of: library.current?.id) { if $0 == nil { presentation.showing = false } }
            .fullScreenCover(isPresented: $presentation.showing) {
                let player = episodeDialogs(PlayerView(), inPlayer: true)
                if #available(iOS 16.4, *) {
                    player.presentationBackground(.clear)
                } else {
                    player
                }
            }
            .onReceive(library.downloads.$message) { downloadMessage = $0 }
    }

    // 弹窗由当前可见的页面呈现，避免在播放器下方弹出。
    private func episodeDialogs(_ content: some View, inPlayer: Bool) -> some View {
        let active = presentation.showing == inPlayer
        return content
            .sheet(item: active ? $playlists.adding : .constant(nil)) { episode in
                AddToPlaylistView(episode: episode)
            }
            .alert("下载出错", isPresented: Binding(
                get: { active && downloadMessage != nil },
                set: { if !$0 { library.downloads.message = nil } }
            )) {
                Button("好", role: .cancel) {}
            } message: { Text(downloadMessage ?? "") }
    }
}

@MainActor @ViewBuilder
private func tabNavigation<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
    if #available(iOS 16, *) { NavigationStack { content() } }
    else { NavigationView { content() }.navigationViewStyle(.stack) }
}

private struct LibraryTabs: View {
    private enum Tab { case reader, podcasts, library, files }
    @EnvironmentObject private var library: Library
    let presentation: PlayerPresentation
    @State private var selected = Tab.reader
    @State private var completing: Feed?

    var body: some View {
        TabView(selection: $selected) {
            navigation { ReaderHome() }
                .background {
                    TabPreparation()
                    if #available(iOS 18, *) {
                        InstantTabSwitch().frame(width: 0, height: 0).allowsHitTesting(false)
                    }
                }
                .tabItem { Label("阅读", systemImage: "newspaper.fill") }
                .tag(Tab.reader)
            navigation(showsPlayer: true) { EpisodesView() }
                .tabItem { Label("播客", systemImage: "antenna.radiowaves.left.and.right") }
                .tag(Tab.podcasts)
            navigation { CollectionView() }
                .tabItem { Label("资料库", systemImage: "books.vertical.fill") }
                .tag(Tab.library)
            navigation { SMBFilesView() }
                .modifier(FileTabLock(selection: $selected))
                .tabItem { Label("文件", systemImage: "folder.fill") }
                .tag(Tab.files)
        }
        .modifier(FileTabAccess(selection: $selected))
        .environment(\.pendingShowCompletion, $completing)
        .confirmationDialog("将「\(completing?.title.displayText ?? "")」的所有单集标为已完播？",
                            isPresented: Binding(get: { completing != nil }, set: { if !$0 { completing = nil } }),
                            titleVisibility: .visible, presenting: completing) { feed in
            Button("全部标为已完播") { library.complete(feed) }
        }
    }

    // 在标签栏外持续监听离开和后台事件。仅文件保护层读取选中值，避免切页时重建所有列表。
    private struct FileTabAccess: ViewModifier {
        @Binding var selection: Tab
        @Environment(\.scenePhase) private var phase
        @StateObject private var files = SMBAccess()

        func body(content: Content) -> some View {
            let active = selection == .files
            content
                .environmentObject(files)
                .onChange(of: active) { files.update(selected: $0, phase: phase) }
                .onChange(of: phase) { files.update(selected: active, phase: $0) }
                .modifier(SMBPrivacyCover(enabled: active))
        }
    }

    // 锁定时移除整个导航栈，防止再次进入时直接恢复子目录或全屏预览。
    private struct FileTabLock: ViewModifier {
        @Binding var selection: Tab
        @Environment(\.scenePhase) private var phase
        @EnvironmentObject private var files: SMBAccess

        func body(content: Content) -> some View {
            if selection == .files, phase != .background, files.state == .unlocked {
                content
            } else {
                SMBLockView(access: files)
            }
        }
    }

    private func navigation<Content: View>(showsPlayer: Bool = false, @ViewBuilder _ content: () -> Content) -> some View {
        let hasPlayer = showsPlayer && library.current != nil
        return tabNavigation(content)
            .environment(\.showsMiniPlayer, showsPlayer)
            .overlay(alignment: .bottom) {
                // 播放栏和渐变背景随播客页一起切换，避免短暂出现在其他标签上。
                ZStack(alignment: .bottom) {
                    Color.clear
                        .frame(height: hasPlayer ? MiniPlayer.height + MiniPlayer.bottomSpacing : 0)
                        .background { BottomBarBackdrop(hasPlayer: hasPlayer) }
                        .allowsHitTesting(false)
                    if showsPlayer {
                        PlayerDock(presentation: presentation)
                    }
                }
                .frame(maxHeight: .infinity, alignment: .bottom)
                .ignoresSafeArea(.keyboard, edges: .bottom)
            }
            .onDisappear { library.dismissUndo() }
    }
}

// iOS 18 起，系统标签转场由 UIKit 驱动，关闭 SwiftUI 动画仍会等待交叉淡化。
// 只替换当前标签栏的转场，选中回调和重复点击标签等行为继续交给 SwiftUI。
@available(iOS 18, *)
private struct InstantTabSwitch: UIViewControllerRepresentable {
    final class Installer: UIViewController {
        let proxy = Delegate()
        weak var tabs: UITabBarController?

        override func viewWillAppear(_ animated: Bool) {
            super.viewWillAppear(animated)
            guard let controller = tabBarController, let delegate = controller.delegate,
                  !(delegate is Delegate) else { return }
            detach()
            tabs = controller
            proxy.original = delegate
            controller.delegate = proxy
        }

        func detach() {
            if let tabs, tabs.delegate === proxy { tabs.delegate = proxy.original }
            tabs = nil
        }
    }

    final class Delegate: NSObject, UITabBarControllerDelegate {
        weak var original: UITabBarControllerDelegate?

        override func responds(to selector: Selector!) -> Bool {
            super.responds(to: selector) || original?.responds(to: selector) == true
        }

        override func forwardingTarget(for selector: Selector!) -> Any? {
            original?.responds(to: selector) == true ? original : super.forwardingTarget(for: selector)
        }

        func tabBarController(_ tabBarController: UITabBarController,
                              animationControllerForTransitionFrom fromVC: UIViewController,
                              to toVC: UIViewController) -> UIViewControllerAnimatedTransitioning? {
            Transition()
        }
    }

    final class Transition: NSObject, UIViewControllerAnimatedTransitioning {
        func transitionDuration(using context: UIViewControllerContextTransitioning?) -> TimeInterval { 0 }

        func animateTransition(using context: UIViewControllerContextTransitioning) {
            guard let view = context.view(forKey: .to), let target = context.viewController(forKey: .to) else {
                context.completeTransition(false)
                return
            }
            view.frame = context.finalFrame(for: target)
            context.containerView.addSubview(view)
            context.completeTransition(!context.transitionWasCancelled)
        }
    }

    func makeUIViewController(context: Context) -> Installer { Installer() }
    func updateUIViewController(_ controller: Installer, context: Context) {}
    static func dismantleUIViewController(_ controller: Installer, coordinator: ()) { controller.detach() }
}

// 首次布局搜索栏和设置控件开销较大。在阅读页显示后分开准备，不加载封面或启动管理轮询。
private struct TabPreparation: View {
    private enum Step { case waiting, library, playback, settings, finished }
    @State private var step = Step.waiting
    @Environment(\.scenePhase) private var phase

    var body: some View {
        if step != .finished {
            ZStack {
                if step == .library {
                    tabNavigation { CollectionView(preparing: true) }
                } else if step == .playback || step == .settings {
                    // 先测量顶部播放控件，再让 List 生成其余首屏行。
                    tabNavigation { List { SettingsSections() } }
                        .frame(maxHeight: step == .playback ? 220 : .infinity)
                }
                Color(uiColor: .systemBackground)
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            // 默认运行循环模式在跟踪滚动手势时暂停。离开阅读页立即释放预布局内容。
            .onReceive(Timer.publish(every: 0.32, on: .main, in: .default).autoconnect()) { _ in
                guard phase == .active else { return }
                switch step {
                case .waiting: step = .library
                case .library: step = .playback
                case .playback: step = .settings
                case .settings, .finished: step = .finished
                }
            }
            .onDisappear { step = .finished }
        }
    }
}

private struct PlayerDock: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @EnvironmentObject private var library: Library
    let presentation: PlayerPresentation

    var body: some View {
        VStack(spacing: 8) {
            if let message = library.queueNotice {
                Label(message, systemImage: "checkmark.circle.fill")
                    .font(.subheadline.weight(.medium)).padding(.vertical, 10).padding(.horizontal, 16)
                    .background(.regularMaterial, in: Capsule()).padding(.bottom, 4)
                    .transition(.opacity.combined(with: .offset(y: 6)))
            }
            if let episode = library.current {
                MiniPlayer(episode: episode) { presentation.showing = true }
                    .padding(.horizontal, 12).padding(.bottom, MiniPlayer.bottomSpacing)
                    .transition(.opacity.combined(with: .offset(y: 10)))
            }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: library.queueNotice)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: library.current != nil)
    }
}

private struct BottomBarBackdrop: View {
    let hasPlayer: Bool

    var body: some View {
        Rectangle()
            .fill(.regularMaterial)
            .overlay(Color(uiColor: .systemBackground).opacity(0.36))
            .mask {
                VStack(spacing: 0) {
                    if hasPlayer {
                        LinearGradient(colors: [.clear, .black.opacity(0.35), .black],
                                       startPoint: .top, endPoint: .bottom)
                            .frame(height: MiniPlayer.height)
                    }
                    Color.black
                }
            }
            .ignoresSafeArea(.container, edges: .bottom)
            .allowsHitTesting(false)
    }
}

private struct ManagementLink: View {
    @Binding var active: Bool

    var body: some View {
        NavigationLink(isActive: $active) { Management() } label: { EmptyView() }
    }
}

private struct SettingsMenu<Options: View>: View {
    let title: String
    @Binding var management: Bool
    @ViewBuilder var options: () -> Options

    var body: some View {
        Menu {
            options()
            Divider()
            Button { management = true } label: { menuLabel(Management.title, systemImage: "gearshape") }
        } label: {
            Image(systemName: "ellipsis")
        }.accessibilityLabel(title)
    }
}

private struct CollectionView: View {
    @EnvironmentObject private var library: Library
    @EnvironmentObject private var reader: ReaderStore
    @State private var management = false
    @State private var readerPresentation = ReaderLibraryPresentation()
    var preparing = false
    @EnvironmentObject private var downloads: Downloads
    @AppStorage("libraryOldest") private var oldest = false
    @AppStorage("libraryGrid") private var grid = false
    @State private var expanded = true

    @State private var query = ""

    var body: some View {
        Group {
            let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
            if text.isEmpty { collection }
            else { LibrarySearchResults(text: text) }
        }
        .reservingMiniPlayer()
        .background { ManagementLink(active: $management) }
        .modifier(ReaderLibraryDialogs(presentation: $readerPresentation))
        .navigationTitle("资料库").navigationBarTitleDisplayMode(.large)
        .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .automatic), prompt: "搜索资料库")
        .toolbar {
            SettingsMenu(title: "资料库选项与设置", management: $management) {
                showOrder
                Button { grid.toggle() } label: {
                    menuLabel(grid ? "显示为列表" : "显示为网格", systemImage: grid ? "list.bullet" : "square.grid.2x2")
                }
                Divider()
                Toggle(isOn: $library.downloadLatest) {
                    menuLabel("自动下载最新单集", systemImage: "arrow.down.circle")
                }
            }
        }
    }

    private var showOrder: some View {
        Button { oldest.toggle() } label: {
            menuLabel(oldest ? "最近更新" : "最早更新", systemImage: oldest ? "arrow.down" : "arrow.up")
        }
    }

    private var collection: some View {
        List {
            if !preparing { ReaderLibrary(presentation: $readerPresentation) }
            Section {
                entry("节目", icon: "square.stack", count: library.feeds.count) { Subscriptions() }
                entry("播放列表", icon: "music.note.list") { PlaylistsView() }
                entry("收藏", icon: "heart.fill", color: .pink, count: library.favorites.count) { FavoritesView() }
                entry("置顶", icon: "pin.fill", color: .orange, count: library.pinnedEpisodes.count) { PinnedView() }
                entry("已下载", icon: "arrow.down.circle", count: downloads.readyCount) { OfflineView() }
                entry("最新单集", icon: "clock") { LatestView() }
            } header: {
                Text("播客").textCase(nil).font(.headline).foregroundColor(.primary)
                    .frame(minHeight: 36)
            }
            Section {
                if expanded && !preparing {
                    if library.feeds.isEmpty {
                        if library.refreshing {
                            ProgressView("正在读取订阅…").frame(maxWidth: .infinity)
                        } else {
                            Button { Task { await library.refresh() } } label: {
                                Label(library.notice ?? "刷新订阅", systemImage: "arrow.clockwise.icloud")
                            }
                        }
                    } else if grid {
                        ShowGrid(oldest: oldest)
                            .listRowInsets(EdgeInsets()).listRowBackground(Color.clear)
                    } else {
                        ForEach(library.shows(oldest: oldest)) { feed in
                            NavigationLink { EpisodesView(feed: feed) } label: {
                                ShowRow(feed: feed, compact: true)
                            }.contextMenu { CompleteShowButton(feed: feed) }
                        }
                    }
                }
            } header: {
                HStack {
                    Button { oldest.toggle() } label: {
                        HStack(spacing: 6) {
                            Text(oldest ? "最早更新" : "最近更新").font(.headline).foregroundColor(.primary)
                            Image(systemName: oldest ? "arrow.up" : "arrow.down").font(.subheadline.bold())
                                .accessibilityHidden(true)
                        }.frame(minHeight: 36)
                    }.accessibilityHint("更改节目排序")
                    Spacer()
                    Button {
                        withAnimation(.easeInOut(duration: 0.18)) { expanded.toggle() }
                    } label: {
                        Image(systemName: "chevron.down").font(.subheadline.bold())
                            .rotationEffect(.degrees(expanded ? 0 : -90)).frame(width: 40, height: 36)
                            .contentShape(Rectangle())
                    }.accessibilityLabel(expanded ? "收起节目" : "展开节目")
                }.textCase(nil).foregroundColor(.podcast).buttonStyle(.borderless)
            }
        }
        .listStyle(.insetGrouped)
        .refreshable {
            async let audio: Void = library.refresh()
            async let articles: Void = reader.refresh()
            _ = await (audio, articles)
        }
    }

    private func entry<Destination: View>(_ text: String, icon: String, color: Color = .podcast, count: Int? = nil,
                                          @ViewBuilder destination: () -> Destination) -> some View {
        NavigationLink(destination: destination()) {
            HStack(spacing: 8) {
                Image(systemName: icon).font(.title3).foregroundStyle(color).frame(width: 24)
                Text(text)
                Spacer()
                if let count, count > 0 {
                    Text("\(count)").monospacedDigit().foregroundStyle(.secondary).accessibilityHidden(true)
                }
            }.frame(minHeight: 32)
        }
        .accessibilityLabel(text)
        .accessibilityValue(count.map(String.init) ?? "")
    }
}

private struct ShowGrid: View {
    @EnvironmentObject private var library: Library
    let oldest: Bool
    private let columns = [GridItem(.adaptive(minimum: 138), spacing: 16)]
    @State private var selection: Feed?

    var body: some View {
        LazyVGrid(columns: columns, alignment: .leading, spacing: 20) {
            ForEach(library.shows(oldest: oldest)) { feed in
                Button { selection = feed } label: {
                    VStack(alignment: .leading, spacing: 5) {
                        if let latest = feed.latest { Cover(episode: latest, radius: 10).aspectRatio(1, contentMode: .fit) }
                        Text(feed.title.displayText).font(.subheadline.weight(.medium)).lineLimit(1)
                        let count = library.unfinishedCount(feed)
                        Text(count == 0 ? "全部听完" : "\(count) 集未完播")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }.buttonStyle(.plain)
                    .contextMenu { CompleteShowButton(feed: feed) }
            }
        }
        // 同一 List 行中的多个 NavigationLink 会共用整行点击区域。
        .background {
            NavigationLink(isActive: Binding(get: { selection != nil }, set: { if !$0 { selection = nil } })) {
                if let selection { EpisodesView(feed: selection) }
            } label: { EmptyView() }.hidden()
        }
    }
}

// 探针所在的行可能被回收，只弱引用列表本身。
final class ScrollIndicatorTarget {
    weak var scroll: UIScrollView?
}

struct ScrollIndicatorProbe: UIViewRepresentable {
    final class Probe: UIView {
        weak var target: ScrollIndicatorTarget?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard window != nil else { return }
            var ancestor = superview
            while let view = ancestor {
                if let scroll = view as? UIScrollView {
                    target?.scroll = scroll
                    return
                }
                ancestor = view.superview
            }
        }
    }

    let target: ScrollIndicatorTarget
    func makeUIView(context: Context) -> Probe {
        let probe = Probe()
        probe.target = target
        return probe
    }
    func updateUIView(_ view: Probe, context: Context) {}
}

// 让滚动条的拖动区域独立于行的长按菜单，不必缩进整张列表。
struct ScrollIndicatorHandle: View {
    let target: ScrollIndicatorTarget
    @GestureState private var grip: CGFloat?

    var body: some View {
        GeometryReader { geometry in
            Color.clear.contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 0)
                    .updating($grip) { value, grip, _ in
                        guard let scroll = target.scroll else { return }
                        let insets = scroll.adjustedContentInset
                        let height = scroll.bounds.height - insets.top - insets.bottom
                        let range = scroll.contentSize.height - height
                        let track = geometry.size.height
                        guard height > 0, range > 0, track > 38 else { return }
                        let thumb = max(38, track * height / scroll.contentSize.height)
                        let travel = track - thumb
                        if grip == nil {
                            let fraction = (scroll.contentOffset.y + insets.top) / range
                            grip = min(thumb, max(0, value.startLocation.y - fraction * travel))
                        }
                        // 列表和网格的高度会随内容加载改变，用当前内容高度换算。
                        let fraction = min(1, max(0, (value.location.y - (grip ?? 0)) / travel))
                        scroll.contentOffset.y = fraction * range - insets.top
                        scroll.flashScrollIndicators()
                    })
        }
        .frame(width: 14)
        .accessibilityHidden(true)
    }
}

private enum TimelineScrollTarget: EnvironmentKey {
    static let defaultValue: ScrollIndicatorTarget? = nil
}

private extension EnvironmentValues {
    var timelineScrollTarget: ScrollIndicatorTarget? {
        get { self[TimelineScrollTarget.self] }
        set { self[TimelineScrollTarget.self] = newValue }
    }
}

struct TimelineList: ViewModifier {
    @State private var target = ScrollIndicatorTarget()

    func body(content: Content) -> some View {
        content
            .listStyle(.plain)
            .environment(\.timelineScrollTarget, target)
            .overlay(alignment: .trailing) { ScrollIndicatorHandle(target: target) }
            .onDisappear(perform: closeSwipeActions)
    }

    private func closeSwipeActions() {
        // 仅重置已侧滑的行，保留列表的滚动位置和其余行的状态。
        if let list = target.scroll as? UICollectionView {
            let paths = list.visibleCells.filter { $0.configurationState.isSwiped }
                .compactMap { list.indexPath(for: $0) }
            if !paths.isEmpty {
                UIView.performWithoutAnimation { list.reloadItems(at: paths) }
            }
        } else if let table = target.scroll as? UITableView {
            table.setEditing(false, animated: false)
        }
    }
}

// 把完整列表交给系统计算滚动条范围，每项固定一行，让 List 按需创建行视图。
struct ListRows<Item: Identifiable, Row: View>: View {
    @Environment(\.timelineScrollTarget) private var target
    let items: ArraySlice<Item>
    var insets: EdgeInsets? = nil
    var hideLastSeparator = false
    @ViewBuilder let row: (Item) -> Row

    var body: some View {
        // 系统版本和分隔线样式要在 ForEach 外判断。行内分支会让 List 为统计行数遍历构建每一行。
        if #available(iOS 16, *) {
            ForEach(items) { item in
                content(item).alignedSeparator(insets: insets, hideBottom: hideLastSeparator && item.id == items.last?.id)
            }
        } else if let insets {
            ForEach(items) { item in
                content(item).listRowSeparator(.hidden)
                    .listRowBackground(Group {
                        if !hideLastSeparator || item.id != items.last?.id {
                            Divider().padding(.horizontal, insets.trailing)
                                .frame(maxHeight: .infinity, alignment: .bottom)
                        }
                    })
            }
        } else {
            ForEach(items, content: content)
        }
    }

    private func content(_ item: Item) -> some View {
        let first = item.id == items.first?.id
        return VStack(spacing: 0) { row(item) }
            .background {
                if let target, first {
                    ScrollIndicatorProbe(target: target).allowsHitTesting(false)
                }
            }
            .listRowInsets(insets)
            .firstListRow(first)
    }
}

private struct FavoritesView: View {
    @EnvironmentObject private var library: Library
    var body: some View {
        List {
            if library.favorites.isEmpty {
                Placeholder(symbol: "heart", title: "还没有收藏单集", detail: "长按单集，轻点「收藏」。")
                    .listRowSeparator(.hidden)
            }
            ListRows(items: library.favorites[...], insets: TimelineLayout.insets) { episode in
                EpisodeRow(episode: episode, favoritesOnly: true)
            }
        }.modifier(TimelineList()).reservingMiniPlayer().navigationTitle("收藏")
    }
}

private struct PinnedView: View {
    @EnvironmentObject private var library: Library
    var body: some View {
        List {
            if library.pinnedEpisodes.isEmpty {
                Placeholder(symbol: "pin", title: "还没有置顶单集", detail: "长按单集，轻点「置顶」。")
                    .listRowSeparator(.hidden)
            }
            ListRows(items: library.pinnedEpisodes[...], insets: TimelineLayout.insets) { episode in
                EpisodeRow(episode: episode, pinsOnly: true)
            }
        }.modifier(TimelineList()).reservingMiniPlayer().navigationTitle("置顶")
        .toolbar {
            if library.hasFinishedPins {
                Button("取消已完播置顶") { library.unpinFinished() }
            }
        }
    }
}

private struct LatestView: View {
    @EnvironmentObject private var library: Library
    var body: some View {
        List {
            if library.ordered.isEmpty {
                Placeholder(symbol: "clock", title: "暂无单集", detail: "下拉刷新订阅").listRowSeparator(.hidden)
            }
            let latest = library.latestEpisodes
            ListRows(items: latest[...], insets: TimelineLayout.insets) { episode in
                EpisodeRow(episode: episode, latest: true)
            }
        }
        .modifier(TimelineList()).reservingMiniPlayer().navigationTitle("最新单集")
        .refreshable { await library.refresh() }
    }
}

private struct LibrarySearchResults: View {
    @EnvironmentObject private var library: Library
    @EnvironmentObject private var reader: ReaderStore
    let text: String
    @State private var result: (query: EpisodeSearch, episodes: [Episode])?

    var body: some View {
        let query = EpisodeSearch(text: text, revision: library.orderRevision)
        let episodes = library.ordered
        let searching = result?.query != query
        let shows = library.feeds.filter { $0.title.localizedCaseInsensitiveContains(text) }
        let podcasts = PodcastSearchSections(text: text, shows: shows, searching: searching,
                                             matches: searching ? [] : result?.episodes ?? [])
        ReaderResults(store: reader, articles: reader.articles, search: text,
                      sources: reader.feeds.filter { $0.title.localizedCaseInsensitiveContains(text) },
                      podcasts: podcasts)
            .task(id: query) {
                guard searching else { return }
                do {
                    try await Task.sleep(nanoseconds: 120_000_000)
                    let matches = try await query.matches(in: episodes)
                    try Task.checkCancellation()
                    result = (query, matches)
                } catch { return }
            }
    }
}

struct PodcastSearchSections: View {
    let text: String
    let shows: [Feed]
    let searching: Bool
    let matches: [Episode]
    var isEmpty: Bool { shows.isEmpty && matches.isEmpty }

    var body: some View {
        if !shows.isEmpty {
            Section("节目") {
                ForEach(shows) { feed in
                    NavigationLink { EpisodesView(feed: feed) } label: {
                        ShowRow(feed: feed)
                    }.contextMenu { CompleteShowButton(feed: feed) }
                        .firstListRow(feed.id == shows.first?.id)
                }
            }
        }
        if !matches.isEmpty {
            Section("单集 \(matches.count)") {
                ListRows(items: matches[...], insets: TimelineLayout.insets) { episode in
                    EpisodeRow(episode: episode, search: text)
                }.id(text)
            }
        }
    }
}

struct Placeholder: View {
    let symbol: String
    let title: String
    let detail: String
    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: symbol).font(.system(size: 44)).foregroundStyle(.secondary)
            Text(title).font(.title3.bold())
            Text(detail).font(.subheadline).foregroundStyle(.secondary)
        }.multilineTextAlignment(.center).frame(maxWidth: .infinity).padding(.vertical, 64)
    }
}

struct TimelineLayout {
    static let titleLines = 2
    static let lineHeightMultiple: CGFloat = 1.5
    static let thumbnailRadius: CGFloat = 5
    static let textSpacing: CGFloat = 12
    static let margin: CGFloat = 20

    static var indicatorMargin: CGFloat {
        if #available(iOS 17, *) { return 14 }
        return 0
    }
    // 右侧留白放在行内。缩进整个列表会让系统把侧滑按钮绘成圆角。
    static let insets = EdgeInsets(top: 12, leading: 0, bottom: 12, trailing: margin)

    let titleFont: UIFont
    let metadataFont: UIFont
    let lineSpacing: CGFloat
    let topInset: CGFloat
    let bottomInset: CGFloat
    let thumbnailSize: CGFloat

    init(typeSize: DynamicTypeSize) {
        let traits = UITraitCollection(preferredContentSizeCategory: UIContentSizeCategory(typeSize))
        titleFont = .preferredFont(forTextStyle: .headline, compatibleWith: traits)
        metadataFont = .preferredFont(forTextStyle: .footnote, compatibleWith: traits)
        // SwiftUI 只需要额外的间距，标题基线间距按字号的倍数计算。
        lineSpacing = max(0, titleFont.pointSize * Self.lineHeightMultiple - titleFont.lineHeight)
        // 扣除首尾字体自带的留白，让封面对齐两行标题和一行来源的可见边缘。
        topInset = ceil((titleFont.lineHeight - titleFont.pointSize) / 2)
        bottomInset = ceil((metadataFont.lineHeight - metadataFont.pointSize) / 2)
        let titleHeight = (titleFont.lineHeight + lineSpacing) * CGFloat(Self.titleLines)
        thumbnailSize = (titleHeight + metadataFont.lineHeight - topInset - bottomInset).rounded()
    }
}

struct TimelineRow<Artwork: View, Metadata: View>: View {
    let title: String
    var titleColor: Color = .primary
    let dot: String?
    var starred = false
    var pinned = false
    var favorite = false
    @ViewBuilder let artwork: () -> Artwork
    @ViewBuilder let metadata: () -> Metadata
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let layout = TimelineLayout(typeSize: typeSize)
        let accessible = typeSize.isAccessibilitySize
        HStack(alignment: .top, spacing: TimelineLayout.textSpacing) {
            cover(size: layout.thumbnailSize)
            VStack(alignment: .leading, spacing: layout.lineSpacing) {
                Text(title.displayText)
                    .font(Font(layout.titleFont))
                    .foregroundStyle(titleColor)
                    .lineLimit(accessible ? nil : TimelineLayout.titleLines)
                    .lineSpacing(layout.lineSpacing)
                metadata().font(Font(layout.metadataFont))
            }
            .padding(.top, accessible ? 0 : -layout.topInset)
            .padding(.bottom, accessible ? 0 : -layout.bottomInset)
            .frame(maxWidth: .infinity, minHeight: accessible ? nil : layout.thumbnailSize, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
        }.multilineTextAlignment(.leading).contentShape(Rectangle())
    }

    // 蓝点占用列表原有的左边距，切换已读状态时封面和标题保持对齐。
    @ViewBuilder private func cover(size: CGFloat) -> some View {
        if typeSize.isAccessibilitySize {
            VStack(spacing: 4) {
                statusDot
                badges
            }.frame(width: TimelineLayout.margin).padding(.top, 5)
        } else {
            HStack(alignment: .top, spacing: 0) {
                ZStack { statusDot }.frame(width: TimelineLayout.margin)
                artwork().frame(width: size, height: size)
                    .overlay(alignment: .topLeading) {
                        HStack(spacing: 2) { badges }
                            .padding(3).allowsHitTesting(false)
                    }
            }
        }
    }

    @ViewBuilder private var statusDot: some View {
        if let dot {
            Circle().fill(Color.podcast).frame(width: 10, height: 10)
                .accessibilityLabel(dot)
        }
    }

    @ViewBuilder private var badges: some View {
        if starred { badge("star.fill", color: .yellow, label: "已加星标") }
        if pinned { badge("pin.fill", color: .podcast, label: "已置顶") }
        if favorite { badge("heart.fill", color: .pink, label: "已收藏") }
    }

    private func badge(_ symbol: String, color: Color, label: String) -> some View {
        Image(systemName: symbol).font(.system(size: 10, weight: .bold))
            .foregroundStyle(color).frame(width: 15, height: 15)
            .background(.white, in: Circle()).accessibilityLabel(label)
    }
}

struct TimelineFilter: View {
    let active: Bool
    var compact = true
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: compact ? "line.3.horizontal.decrease" :
                    active ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle")
                .foregroundStyle(Color.control(active: active))
        }
    }
}

private struct EpisodesView: View {
    @EnvironmentObject private var library: Library
    @State private var management = false
    var feed: Feed?
    @AppStorage("hideFinished") private var hideFinished = true
    @AppStorage("collapsePins") private var collapsed = false
    @AppStorage(EpisodeSwipeAction.key) private var swipes = EpisodeSwipeAction.defaults
    @State private var done = false
    @State private var query = ""

    private var show: Feed? {
        guard let feed else { return nil }
        return library.feed(id: feed.id) ?? feed
    }

    private var search: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var visible: [Episode] {
        let text = search
        let results = library.episodes(feed: feed?.id, hideFinished: hideFinished, done: done)
        return text.isEmpty ? results : results.filter { $0.title.localizedCaseInsensitiveContains(text) }
    }

    var body: some View {
        if let show {
            episodeList
                .navigationTitle(show.title.displayText)
                .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .automatic), prompt: "搜索单集")
        } else {
            episodeList.navigationTitle("播客")
                .background { ManagementLink(active: $management) }
        }
    }

    private var pinToggle: some View {
        Button { withAnimation(.easeInOut(duration: 0.18)) { collapsed.toggle() } } label: {
            Image(systemName: collapsed ? "pin" : "pin.fill")
        }
        .accessibilityLabel(collapsed ? "展开置顶" : "收起置顶")
        .accessibilityIdentifier("togglePins")
    }

    private var episodeList: some View {
        let episodes = visible
        let pins = episodes.prefix { !done && library.pinned($0) }
        let rows = episodes.dropFirst(collapsed && search.isEmpty ? pins.count : 0)
        return List {
            if let notice = library.notice, !library.refreshing {
                Button { Task { await library.refresh() } } label: {
                    HStack {
                        Label(notice, systemImage: "icloud.slash")
                            .font(.subheadline).foregroundStyle(.secondary)
                        Spacer()
                        Text("重试").font(.subheadline.weight(.medium))
                    }
                }.firstListRow()
            }
            ListRows(items: rows, insets: TimelineLayout.insets) { row($0) }
                .id(search)
            if episodes.isEmpty { emptyState.listRowSeparator(.hidden) }
        }
        .modifier(TimelineList())
        .reservingMiniPlayer()
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await library.refresh() }
        .toolbar {
            ToolbarItemGroup(placement: .navigationBarLeading) {
                if feed == nil {
                    more
                    if !pins.isEmpty { pinToggle }
                }
            }
            ToolbarItemGroup(placement: .navigationBarTrailing) {
                if feed != nil && !pins.isEmpty && search.isEmpty { pinToggle }
                if !done {
                    TimelineFilter(active: hideFinished, compact: feed == nil) { hideFinished.toggle() }
                        .accessibilityLabel(hideFinished ? "显示已完播" : "隐藏已完播")
                }
                if feed != nil { more }
            }
        }
    }

    private func row(_ episode: Episode) -> some View {
        EpisodeRow(episode: episode, feed: feed?.id, swipes: feed == nil ? swipes : EpisodeSwipeAction.library, search: search)
    }

    @ViewBuilder private var emptyState: some View {
        if library.refreshing && library.feeds.isEmpty {
            ProgressView("正在读取订阅…").frame(maxWidth: .infinity).padding(.top, 100)
        } else if !search.isEmpty {
            Placeholder(symbol: "magnifyingglass", title: "没有找到相关单集", detail: "试试其他关键词")
        } else if done {
            Placeholder(symbol: "clock", title: "还没有完播记录", detail: "听完的单集会显示在这里")
        } else if hideFinished && !(show?.episodes ?? library.ordered).isEmpty {
            VStack {
                Placeholder(symbol: "checkmark.circle", title: "全部听完了", detail: "下拉刷新，看看有没有新单集")
                Button("查看全部单集") { hideFinished = false }.buttonStyle(.bordered)
            }
        } else {
            Placeholder(symbol: "headphones", title: "暂无单集", detail: "下拉刷新订阅")
        }
    }

    private var order: some View {
        Button { library.newestFirst.toggle() } label: {
            menuLabel(library.newestFirst ? "最早在前" : "最新在前",
                      systemImage: library.newestFirst ? "arrow.up" : "arrow.down")
        }
    }

    @ViewBuilder private var more: some View {
        if let show {
            Menu {
                Picker("单集", selection: $done) {
                    Text("单集列表").tag(false)
                    Text("最近完播").tag(true)
                }
                if !done { order }
                Divider()
                CompleteShowButton(feed: show)
            } label: {
                Image(systemName: "ellipsis")
            }.accessibilityLabel("筛选和排序")
        } else {
            SettingsMenu(title: "筛选与设置", management: $management) {
                order
                Divider()
                AudioMixingToggle(inMenu: true)
                if library.hasFinishedPins {
                    Button { library.unpinFinished() } label: {
                        menuLabel("取消已完播置顶", systemImage: "pin.slash")
                    }
                }
            }
        }
    }
}

// 菜单图标会继承全局蓝色，使用与菜单文字相同的系统颜色。
func menuLabel(_ title: String, systemImage icon: String, color: UIColor = .label) -> some View {
    Label {
        Text(title)
    } icon: {
        if let symbol = UIImage(systemName: icon) {
            Image(uiImage: symbol.withTintColor(color, renderingMode: .alwaysOriginal))
        }
    }
}

func destructiveLabel(_ title: String, icon: String = "trash") -> some View {
    menuLabel(title, systemImage: icon, color: .systemRed)
}

// 确认框由标签页容器呈现，长按菜单收起或来源行离屏后仍能确认。
private enum PendingShowCompletion: EnvironmentKey {
    static let defaultValue: Binding<Feed?>? = nil
}

private extension EnvironmentValues {
    var pendingShowCompletion: Binding<Feed?>? {
        get { self[PendingShowCompletion.self] }
        set { self[PendingShowCompletion.self] = newValue }
    }
}

private struct CompleteShowButton: View {
    @Environment(\.pendingShowCompletion) private var pending
    @EnvironmentObject private var library: Library
    let feed: Feed
    var includeTitle = false

    var body: some View {
        if let pending {
            Button { pending.wrappedValue = feed } label: {
                menuLabel(includeTitle ? "将「\(feed.title.displayText)」全部标为已完播" : "全部标为已完播",
                          systemImage: "checkmark.circle")
            }.disabled(library.unfinishedCount(feed) == 0)
        }
    }
}

struct EpisodeActions: View {
    @EnvironmentObject private var library: Library
    @EnvironmentObject private var downloads: Downloads
    let episode: Episode
    var body: some View {
        if library.canEnqueue(episode: episode) {
            if library.current != nil {
                Button { library.enqueue(episode, next: true) } label: {
                    menuLabel("插播", systemImage: "text.insert")
                }
            }
            Button { library.enqueue(episode, next: false) } label: {
                menuLabel("添加到队列末尾", systemImage: "text.append")
            }
        }
        Button { library.toggleFavorite(episode) } label: {
            menuLabel(library.favorite(episode) ? "取消收藏" : "收藏",
                      systemImage: library.favorite(episode) ? "heart.slash" : "heart")
        }
        PlaylistMenu(episode: episode)
        Divider()
        Button {
            library.togglePin(episode)
        } label: {
            menuLabel(library.pinned(episode) ? "取消置顶" : "置顶", systemImage: library.pinned(episode) ? "pin.slash" : "pin")
        }
        Button { library.toggleDone(episode) } label: {
            menuLabel(library.finished(episode) ? "标为未播放" : "标为已完播",
                  systemImage: library.finished(episode) ? "arrow.uturn.backward" : "checkmark.circle")
        }
        if let feed = library.feed(id: episode.feed) {
            CompleteShowButton(feed: feed, includeTitle: true)
        }
        Divider()
        if let item = downloads.items[episode.id] {
            if item.error != nil {
                Button { library.download(episode) } label: { menuLabel("重新下载", systemImage: "arrow.clockwise") }
            }
            Button(role: .destructive) { library.remove(item) } label: {
                destructiveLabel(item.ready ? "移除下载" : item.error == nil ? "取消下载" : "移除任务")
            }.tint(.red)
        } else {
            Button { library.download(episode) } label: { menuLabel("下载单集", systemImage: "arrow.down.circle") }
        }
    }
}

private struct DownloadRing: View {
    @ObservedObject var transfer: DownloadProgress
    let id: String
    private var progress: Double? { transfer.values[id] }

    var body: some View {
        ZStack {
            Circle().stroke(.secondary.opacity(0.28), lineWidth: 2)
            Circle().trim(from: 0, to: progress ?? 0)
                .stroke(Color.podcast, lineWidth: 2)
                .rotationEffect(.degrees(-90))
        }
        .accessibilityElement()
        .accessibilityLabel("下载中")
        .accessibilityValue(progress.map { $0.formatted(.percent.precision(.fractionLength(0))) } ?? "")
    }
}

struct DownloadStatus: View {
    @EnvironmentObject private var downloads: Downloads
    let episode: Episode
    var body: some View {
        if let item = downloads.items[episode.id] {
            if item.ready {
                Image(systemName: "arrow.down.circle.fill").foregroundStyle(.secondary)
                    .accessibilityLabel("已下载")
            } else if item.waitingToRetry {
                Image(systemName: "clock.arrow.circlepath").accessibilityLabel(downloads.statusText(item))
            } else if item.error != nil {
                Image(systemName: "exclamationmark.circle").foregroundStyle(.orange)
                    .accessibilityLabel("下载失败")
            } else {
                DownloadRing(transfer: downloads.progress, id: item.id)
                    .frame(width: 14, height: 14)
            }
        }
    }
}

struct DownloadButton: View {
    @EnvironmentObject private var downloads: Downloads
    @EnvironmentObject private var library: Library
    let episode: Episode
    var body: some View {
        let item = downloads.items[episode.id]
        Group {
            if let item, item.ready {
                Menu {
                    Button(role: .destructive) { library.remove(item) } label: { destructiveLabel("移除下载") }
                        .tint(.red)
                } label: { Image(systemName: "checkmark.circle.fill").foregroundStyle(Color.podcast) }
                    .accessibilityLabel("已下载")
            } else if let item, item.error == nil {
                Button { library.remove(item) } label: {
                    DownloadRing(transfer: downloads.progress, id: item.id)
                        .frame(width: 22, height: 22)
                        .overlay(Image(systemName: "stop.fill").font(.system(size: 9)))
                }.accessibilityLabel("取消下载")
            } else {
                Button { library.download(episode) } label: {
                    Image(systemName: item == nil ? "arrow.down.circle" : "arrow.clockwise.circle")
                        .foregroundStyle(item == nil ? Color.secondary : item?.waitingToRetry == true ? .podcast : .orange)
                }.accessibilityLabel(item == nil ? "下载单集" : "重新下载")
            }
        }.font(.title3).frame(width: 40, height: 44).contentShape(Rectangle()).buttonStyle(.borderless)
    }
}

private struct TransferStatus: View {
    @EnvironmentObject private var downloads: Downloads
    let item: Download
    @ObservedObject var transfer: DownloadProgress

    var body: some View {
        Text(downloads.statusText(item))
            .font(.caption).foregroundStyle(item.error == nil || item.waitingToRetry ? Color.secondary : .orange)
        if let progress = transfer.values[item.id] {
            ProgressView(value: progress).accessibilityHidden(true)
        }
    }
}

private struct ActiveEpisode<Content: View>: View {
    @ObservedObject var now: NowPlaying
    let content: (PlaybackSnapshot) -> Content

    var body: some View { content(now.state) }
}

enum EpisodeSwipeAction: String, SwipeChoice {
    static let key = "podcast.swipeActions"
    static let defaults = SwipeLayout<Self>(left: [.completeShow, .download, .pin], right: [.done, .next])
    static let library = SwipeLayout<Self>(left: [.remove, .download, .pin], right: [.done, .favorite])

    case done, next, completeShow, pin, download, remove, favorite, none

    func label(active: Bool) -> Label<Text, Image> {
        switch self {
        case .done: return SwipeLabels.single("听", active: active)
        case .next: return Label("下一个播放", systemImage: "text.insert")
        case .completeShow: return SwipeLabels.all("听")
        case .pin: return SwipeLabels.toggle("置顶", symbol: "pin", active: active)
        case .download: return Label("下载", systemImage: "arrow.down.circle.fill")
        case .remove: return Label("移除下载", systemImage: "trash.fill")
        case .favorite: return SwipeLabels.toggle("收藏", symbol: "heart", active: active)
        case .none: return Label("无", systemImage: "minus.circle")
        }
    }

    var defaultColor: Color {
        switch self {
        case .done, .download: return .podcast
        case .next: return .purple
        case .completeShow: return .green
        case .pin: return .orange
        case .remove: return .red
        case .favorite: return .pink
        case .none: return .secondary
        }
    }
}

private struct EpisodeRow: View {
    @EnvironmentObject private var library: Library
    @EnvironmentObject private var downloads: Downloads
    @Environment(\.pendingShowCompletion) private var pendingCompletion
    let episode: Episode
    var feed: String?
    var offline = false
    var pinsOnly = false
    var swipes = EpisodeSwipeAction.library
    var favoritesOnly = false
    var latest = false
    var search = ""

    private var date: String {
        let day = Date(timeIntervalSince1970: episode.published / 1000)
        let calendar = Calendar.current
        if calendar.isDateInToday(day) { return "今天" }
        if calendar.isDateInYesterday(day) { return "昨天" }
        let format = Date.FormatStyle.dateTime.month().day().locale(Locale(identifier: "zh_CN"))
        return day.formatted(calendar.isDate(day, equalTo: Date(), toGranularity: .year) ? format : format.year())
    }

    // 只有当前行订阅播放计时和音量，避免每秒重算所有可见行的日期和标题。
    var body: some View {
        if library.current?.id == episode.id {
            ActiveEpisode(now: library.now) { row($0) }
        } else {
            row(nil)
        }
    }

    private func row(_ state: PlaybackSnapshot?) -> some View {
        let selected = state != nil
        let finished = library.finished(episode)
        let elapsed = state?.position ?? library.history.progress[episode.id]?.p ?? 0
        let unplayed = !finished && !selected && elapsed == 0
        let duration = state.flatMap { $0.duration > 0 ? $0.duration : nil } ?? episode.duration
        let remaining = elapsed > 0 && elapsed < duration && (!finished || selected)
        let item = downloads.items[episode.id]
        return HStack(spacing: 8) {
            Button {
                if offline, let item, !item.ready {
                    if item.error != nil { library.download(episode) }
                } else {
                    library.play(episode, feed: feed, offline: offline, pinsOnly: pinsOnly, latest: latest, search: search,
                                 favoritesOnly: favoritesOnly)
                }
            } label: {
                TimelineRow(title: episode.title,
                            titleColor: selected ? .podcast : finished ? .secondary : .primary,
                            dot: unplayed ? "未收听" : nil, pinned: library.pinned(episode),
                            favorite: library.favorite(episode)) {
                    Cover(episode: episode, radius: TimelineLayout.thumbnailRadius)
                } metadata: {
                    HStack(spacing: 5) {
                        if unplayed {
                            Text(episode.artist.displayText)
                        } else if selected {
                            PlaybackIndicator()
                        } else if finished {
                            Image(systemName: "checkmark.circle.fill")
                            Text("已完播")
                        }
                        if remaining {
                            ProgressView(value: elapsed, total: duration)
                                .frame(maxWidth: 42).accessibilityHidden(true)
                        }
                        if duration > 0 {
                            Text(remaining ? "剩余 " + length(duration - elapsed) : length(duration))
                                .minimumScaleFactor(0.82).layoutPriority(1)
                        }
                        if !offline || item?.ready == true { DownloadStatus(episode: episode) }
                        Spacer(minLength: 0)
                        if episode.published > 0 && !offline {
                            Text(date).minimumScaleFactor(0.82).layoutPriority(2)
                        } else if offline, let item, item.ready {
                            Text(fileSize(item.bytes)).layoutPriority(2)
                        }
                    }.lineLimit(1).foregroundStyle(.secondary)
                    if offline, let item, !item.ready {
                        TransferStatus(item: item, transfer: downloads.progress)
                    }
                }
            }.buttonStyle(.plain).accessibilityIdentifier("episode." + episode.id)
                .disabled(offline && item?.ready != true && item?.error == nil)
                .accessibilityHint(offline && item?.ready != true ? "重新下载" :
                                    state?.playing == true ? "暂停播放" : finished ? "重新播放" : "播放单集")
            if offline, let item, !item.ready {
                DownloadButton(episode: episode)
            }
        }
        .contextMenu { EpisodeActions(episode: episode) }
        .swipeActions(edge: .leading, allowsFullSwipe: true) {
            swipeButtons(swipes.left, item: item, finished: finished)
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
            swipeButtons(swipes.right, item: item, finished: finished)
        }
    }

    private func swipeButtons(_ actions: [SwipeSlot<EpisodeSwipeAction>], item: Download?, finished: Bool) -> some View {
        ForEach(actions.indices, id: \.self) { index in
            let slot = actions[index]
            let action = slot.action
            switch action {
            case .completeShow:
                if let show = library.feed(id: episode.feed), let pendingCompletion {
                    Button { pendingCompletion.wrappedValue = show } label: {
                        action.label
                    }.tint(slot.color).disabled(library.unfinishedCount(show) == 0)
                }
            case .download:
                if item == nil || item?.error != nil {
                    Button { library.download(episode) } label: {
                        item == nil ? action.label : Label("重试", systemImage: "arrow.clockwise.circle.fill")
                    }.tint(slot.color)
                } else if let item, !item.ready {
                    Button(role: .destructive) { library.remove(item) } label: {
                        Label("取消下载", systemImage: "xmark.circle.fill")
                    }.tint(slot.tint.color(default: .red))
                }
            case .remove:
                if let item, item.ready || item.error != nil {
                    Button(role: .destructive) { library.remove(item) } label: {
                        item.ready ? action.label : Label("移除任务", systemImage: "trash.fill")
                    }.tint(slot.color)
                }
            case .pin:
                let pinned = library.pinned(episode)
                Button { library.togglePin(episode) } label: {
                    action.label(active: pinned)
                }.tint(slot.color)
            case .done:
                Button { library.toggleDone(episode) } label: {
                    action.label(active: finished)
                }.tint(slot.color)
            case .next:
                if library.canEnqueue(episode: episode) {
                    Button { library.enqueue(episode, next: true) } label: {
                        action.label
                    }.tint(slot.color)
                }
            case .favorite:
                let favorite = library.favorite(episode)
                Button { library.toggleFavorite(episode) } label: {
                    action.label(active: favorite)
                }.tint(slot.color)
            case .none:
                EmptyView()
            }
        }
    }
}

// 对齐 NetNewsWire 的 MainFeedCollectionViewCell：24 点图标、8 点间距、尾部显示未完播数。
private struct ShowRow: View {
    @EnvironmentObject private var library: Library
    let feed: Feed
    var compact = false

    var body: some View {
        let count = library.unfinishedCount(feed)
        let size: CGFloat = compact ? 24 : 44
        HStack(spacing: 8) {
            if let episode = feed.latest {
                Cover(episode: episode, radius: 4).frame(width: size, height: size)
            } else {
                Image(systemName: "mic").foregroundStyle(Color.podcast).frame(width: size)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(feed.title.displayText).lineLimit(2)
                if !compact {
                    Text(count == 0 && !feed.episodes.isEmpty ? "全部听完" : "共 \(feed.episodes.count) 集")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 0)
            if let error = feed.err, !error.isEmpty {
                Image(systemName: "icloud.slash").foregroundStyle(.orange).accessibilityLabel("更新失败")
            }
            if count > 0 {
                Text("\(count)").monospacedDigit().foregroundStyle(.secondary)
                    .accessibilityLabel("\(count) 集未完播")
            }
        }.frame(minHeight: 32)
    }
}

private struct Subscriptions: View {
    @EnvironmentObject private var library: Library
    @State private var query = ""
    var body: some View {
        List {
            let shows = query.isEmpty ? library.feeds : library.feeds.filter { $0.title.localizedCaseInsensitiveContains(query) }
            if shows.isEmpty && !library.refreshing {
                Placeholder(symbol: query.isEmpty ? "square.stack" : "magnifyingglass",
                            title: query.isEmpty ? "暂无节目" : "没有找到节目",
                            detail: query.isEmpty ? "下拉刷新订阅" : "试试其他关键词")
                    .listRowSeparator(.hidden)
            }
            ForEach(shows) { feed in
                NavigationLink {
                    EpisodesView(feed: feed)
                } label: {
                    ShowRow(feed: feed)
                }.contextMenu { CompleteShowButton(feed: feed) }
                    .firstListRow(feed.id == shows.first?.id)
            }
        }.scrollableList().reservingMiniPlayer().navigationTitle("节目")
            .searchable(text: $query, prompt: "搜索订阅")
            .refreshable { await library.refresh() }
    }
}

private struct OfflineView: View {
    @EnvironmentObject private var downloads: Downloads
    @EnvironmentObject private var library: Library
    @State private var clear = false
    @State private var management = false

    var body: some View {
        let (ready, other) = downloads.sections
        List {
            if downloads.items.isEmpty {
                Placeholder(symbol: "arrow.down.circle", title: "还没有下载",
                            detail: "长按单集，轻点「下载单集」即可离线收听。").listRowSeparator(.hidden)
            }
            if !other.isEmpty {
                Section("下载任务 \(other.count)") {
                    ListRows(items: other[...], insets: TimelineLayout.insets) { item in
                        EpisodeRow(episode: item.episode, offline: true)
                    }
                }
            }
            if !ready.isEmpty {
                Section("已下载 \(ready.count) 集，\(fileSize(downloads.total))") {
                    ListRows(items: ready[...], insets: TimelineLayout.insets) { item in
                        EpisodeRow(episode: item.episode, offline: true)
                    }
                }
            }
        }.modifier(TimelineList()).reservingMiniPlayer().navigationTitle("已下载")
            .background { ManagementLink(active: $management) }
            .refreshable { await library.refresh() }
            .toolbar {
                Menu {
                    let failed = other.filter { $0.error != nil }
                    if !failed.isEmpty {
                        Button { failed.forEach { library.download($0.episode) } } label: {
                            menuLabel("重试 \(failed.count) 个下载", systemImage: "arrow.clockwise")
                        }
                    }
                    Button { management = true } label: { menuLabel("下载设置", systemImage: "gearshape") }
                    Button(role: .destructive) { clear = true } label: {
                        destructiveLabel("移除所有下载")
                    }.tint(.red).disabled(ready.isEmpty)
                } label: { Image(systemName: "ellipsis.circle") }.accessibilityLabel("下载管理")
            }
            .confirmationDialog("移除 \(ready.count) 集下载，释放 \(fileSize(downloads.total))？收听记录将保留。",
                                isPresented: $clear, titleVisibility: .visible) {
                Button("移除所有下载", role: .destructive) { library.removeDownloads(ready) }
            }
    }
}
