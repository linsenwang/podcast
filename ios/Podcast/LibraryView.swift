import SwiftUI
import Combine

// NavigationStack 外层的安全区不会可靠地传到各个滚动视图。
// 播放器常驻在导航栈上方，滚动内容在页面内为它留出空间。
private struct MiniPlayerInset: ViewModifier {
    @EnvironmentObject private var library: Library

    func body(content: Content) -> some View {
        content.safeAreaInset(edge: .bottom, spacing: 0) {
            if library.current != nil {
                Color.clear.frame(height: MiniPlayer.height + MiniPlayer.bottomSpacing)
                    .allowsHitTesting(false)
            }
        }
    }
}

extension View {
    @ViewBuilder func alignSeparatorToContent(bothEdges: Bool = false) -> some View {
        if #available(iOS 16, *) {
            alignmentGuide(.listRowSeparatorLeading) { _ in 0 }
                .alignmentGuide(.listRowSeparatorTrailing) { size in
                    bothEdges ? size.width : size[.listRowSeparatorTrailing]
                }
        } else {
            self
        }
    }

    func reservingMiniPlayer() -> some View { modifier(MiniPlayerInset()) }

    func firstListRow(_ first: Bool = true) -> some View {
        listRowSeparator(first ? .hidden : .automatic, edges: .top)
    }
}

extension Color {
    static let podcast = Color(uiColor: UIColor { trait in
        trait.userInterfaceStyle == .dark
            ? UIColor(red: 0x4F / 255, green: 0x8C / 255, blue: 1, alpha: 1)
            : UIColor(red: 0x2F / 255, green: 0x6F / 255, blue: 0xE4 / 255, alpha: 1)
    })
}

func length(_ duration: Double) -> String {
    let seconds = max(1, Int(duration))
    if seconds < 60 { return "\(seconds) 秒" }
    if seconds < 3600 { return "\(seconds / 60) 分钟" }
    let rest = seconds / 60 % 60
    return "\(seconds / 3600) 小时" + (rest > 0 ? " \(rest) 分" : "")
}

func fileSize(_ bytes: Int64) -> String {
    ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
}

private let imageCache = NSCache<NSURL, UIImage>()

struct Cover: View {
    let episode: Episode
    var radius: CGFloat = 8
    var fadeIn = false
    @State private var art: UIImage?
    @State private var loaded: URL?

    private var artwork: UIImage? {
        guard let url = episode.artwork else { return nil }
        // 展开时首帧就复用迷你播放器缓存的图片，避免背景先显示占位色。
        return loaded == url ? art : imageCache.object(forKey: url as NSURL)
    }

    private var tint: Color {
        let colors: [Color] = [.indigo, .teal, .blue, .orange, .purple, .mint, .pink]
        return colors[episode.feed.utf8.reduce(0) { ($0 * 31 + Int($1)) % colors.count }]
    }

    var body: some View {
        let image = artwork
        Color(uiColor: .secondarySystemBackground).overlay {
            if let art = image {
                Image(uiImage: art).resizable().scaledToFill()
            } else {
                GeometryReader { geo in
                    let size = min(geo.size.width, geo.size.height)
                    LinearGradient(colors: [tint, tint.opacity(0.65)], startPoint: .topLeading, endPoint: .bottomTrailing)
                        .overlay(Color.black.opacity(0.12))
                        .overlay {
                            Text(String(episode.artist.displayText.trimmingCharacters(in: .whitespaces).prefix(2)))
                                .font(.system(size: size * 0.34, weight: .bold, design: .rounded))
                                .foregroundStyle(.white).lineLimit(1)
                        }
                }
            }
        }
        .animation(fadeIn ? .easeOut(duration: 0.16) : nil, value: image != nil)
        .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: radius, style: .continuous).stroke(.primary.opacity(0.08)))
        .accessibilityHidden(true)
        .task(id: episode.artwork) {
            guard let url = episode.artwork else { return }
            if let cached = imageCache.object(forKey: url as NSURL) {
                art = cached
                loaded = url
                return
            }
            var request = URLRequest(url: url, cachePolicy: .returnCacheDataElseLoad)
            request.networkServiceType = .background
            guard let (data, _) = try? await URLSession.shared.data(for: request),
                  !Task.isCancelled, let image = UIImage(data: data) else { return }
            imageCache.countLimit = 96
            imageCache.setObject(image, forKey: url as NSURL)
            art = image
            loaded = url
        }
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
            .overlay {
                Color.black.opacity(presentation.showing ? 0.45 : 0)
                    .ignoresSafeArea()
                    .allowsHitTesting(false)
                    .animation(.easeInOut(duration: 0.28), value: presentation.showing)
            }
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

@ViewBuilder
private func tabNavigation<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
    if #available(iOS 16, *) { NavigationStack { content() } }
    else { NavigationView { content() }.navigationViewStyle(.stack) }
}

private struct LibraryTabs: View {
    @EnvironmentObject private var library: Library
    let presentation: PlayerPresentation
    @State private var settings = false
    @State private var barHeight: CGFloat?

    var body: some View {
        GeometryReader { bounds in
            let bottom = bounds.frame(in: .global).maxY
            TabView {
                navigation(bottom: bottom) {
                    EpisodesView(settings: $settings)
                }
                .background { TabPreparation() }
                .tabItem { Label("首页", systemImage: "house.fill") }
                navigation(bottom: bottom) {
                    CollectionView(settings: $settings)
                }.tabItem { Label("资料库", systemImage: "books.vertical.fill") }
                navigation(bottom: bottom) {
                    SMBFilesView()
                }.tabItem { Label("文件", systemImage: "folder.fill") }
            }
            .overlay(alignment: .bottom) {
                if let barHeight {
                    PlayerDock(presentation: presentation)
                        .padding(.bottom, barHeight)
                }
            }
        }
        .sheet(isPresented: $settings) { SettingsView() }
    }

    // 切换时，新导航栈第一帧可能还未给标签栏留空间，沿用上一次有效高度。
    private func updateBarHeight(_ height: CGFloat) {
        if height > 0 && height != barHeight { barHeight = height }
    }

    @ViewBuilder private func navigation<Content: View>(bottom: CGFloat, @ViewBuilder _ content: () -> Content) -> some View {
        tabNavigation(content)
            .overlay(alignment: .bottom) {
                // 同一层材质从播放栏渐变到标签栏下方，避免两块模糊在接缝处截断。
                Color.clear
                    .frame(height: library.current == nil ? 0 : MiniPlayer.height + MiniPlayer.bottomSpacing)
                    .background { BottomBarBackdrop(hasPlayer: library.current != nil) }
                    .background {
                        GeometryReader { proxy in
                            let height = bottom - proxy.frame(in: .global).maxY
                            Color.clear
                                .onAppear { updateBarHeight(height) }
                                .onChange(of: height, perform: updateBarHeight)
                        }
                    }
                    .allowsHitTesting(false)
            }
            .onDisappear { library.dismissUndo() }
    }
}

// 首次布局搜索栏和设置控件开销较大。在首页显示后分开准备，不加载封面或启动管理轮询。
private struct TabPreparation: View {
    private enum Step { case waiting, library, playback, settings, finished }
    @State private var step = Step.waiting
    @Environment(\.scenePhase) private var phase

    var body: some View {
        if step != .finished {
            ZStack {
                if step == .library {
                    tabNavigation { CollectionView(settings: .constant(false), preparing: true) }
                } else if step == .playback || step == .settings {
                    // 先测量顶部播放控件，再让 List 生成其余首屏行。
                    tabNavigation { List { SettingsView(inline: true) } }
                        .frame(maxHeight: step == .playback ? 220 : .infinity)
                }
                Color(uiColor: .systemBackground)
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            // 默认运行循环模式在跟踪滚动手势时暂停。离开首页立即释放预布局内容。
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
    @EnvironmentObject private var library: Library
    let presentation: PlayerPresentation

    var body: some View {
        VStack(spacing: 8) {
            if let message = library.queueNotice {
                Label(message, systemImage: "checkmark.circle.fill")
                    .font(.subheadline.weight(.medium)).padding(.vertical, 10).padding(.horizontal, 16)
                    .background(.regularMaterial, in: Capsule()).padding(.bottom, 4)
            }
            if let episode = library.current {
                MiniPlayer(episode: episode) { presentation.showing = true }
                    .padding(.horizontal, 12).padding(.bottom, MiniPlayer.bottomSpacing)
            }
        }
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
    @Binding var settings: Bool
    @Binding var management: Bool
    @ViewBuilder var options: () -> Options

    var body: some View {
        Menu {
            options()
            Divider()
            Button { management = true } label: { menuLabel("管理", systemImage: "server.rack") }
            Button { settings = true } label: { menuLabel("设置", systemImage: "gearshape") }
        } label: {
            Image(systemName: "ellipsis")
        }.accessibilityLabel(title)
    }
}

private struct CollectionView: View {
    @EnvironmentObject private var library: Library
    @State private var management = false
    @Binding var settings: Bool
    var preparing = false
    @EnvironmentObject private var downloads: Downloads
    @AppStorage("libraryOldest") private var oldest = false

    @State private var query = ""

    var body: some View {
        Group {
            if query.isEmpty { collection }
            else { SearchResults(settings: $settings, query: query) }
        }
        .reservingMiniPlayer()
        .background { ManagementLink(active: $management) }
        .navigationTitle("资料库").navigationBarTitleDisplayMode(.large)
        .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .automatic), prompt: "节目或单集")
        .toolbar {
            SettingsMenu(title: "资料库选项与设置", settings: $settings, management: $management) {
                showOrder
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
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                entry("节目", icon: "square.stack", count: library.feeds.count) { Subscriptions(settings: $settings) }
                entry("播放列表", icon: "music.note.list") { PlaylistsView() }
                entry("收藏", icon: "heart", count: library.favorites.count) { FavoritesView() }
                entry("置顶", icon: "pin", count: library.pinnedEpisodes.count) { PinnedView() }
                entry("已下载", icon: "arrow.down.circle", count: downloads.readyCount) { OfflineView(settings: $settings) }
                entry("最新单集", icon: "clock") { LatestView() }
                Button { oldest.toggle() } label: {
                    HStack(spacing: 6) {
                        Text(oldest ? "最早更新" : "最近更新").font(.title2.bold()).foregroundStyle(.primary)
                        Image(systemName: oldest ? "arrow.up" : "arrow.down").font(.subheadline.bold()).foregroundStyle(.secondary)
                            .accessibilityHidden(true)
                    }.frame(minHeight: 44)
                }.buttonStyle(.plain).accessibilityHint("更改节目排序")
                    .padding(.top, 30).padding(.bottom, 4)
                if !preparing {
                    ShowGrid(settings: $settings, oldest: oldest).padding(.trailing, 20)
                }
            }.padding(.leading, 20).padding(.bottom, 20)
        }
        .refreshable { await library.refresh() }
    }

    @ViewBuilder private func entry<Destination: View>(_ text: String, icon: String, count: Int? = nil,
                                           @ViewBuilder destination: () -> Destination) -> some View {
        NavigationLink(destination: destination()) {
            HStack(spacing: 16) {
                Image(systemName: icon).font(.system(size: 22)).foregroundStyle(Color.podcast).frame(width: 24)
                Text(text).font(.title3)
                Spacer()
                if let count { Text("\(count)").monospacedDigit().foregroundStyle(.secondary).accessibilityHidden(true) }
                Image(systemName: "chevron.right").font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Color(uiColor: .tertiaryLabel))
            }
            .frame(minHeight: 52).padding(.trailing, 22).contentShape(Rectangle())
        }.buttonStyle(.plain)
        Divider()
    }
}

private struct ShowGrid: View {
    @EnvironmentObject private var library: Library
    @Binding var settings: Bool
    let oldest: Bool
    private let columns = [GridItem(.adaptive(minimum: 138), spacing: 16)]

    var body: some View {
        if library.feeds.isEmpty && !library.refreshing {
            Button { Task { await library.refresh() } } label: {
                Label(library.notice ?? "刷新订阅", systemImage: "arrow.clockwise.icloud")
            }
        } else {
            LazyVGrid(columns: columns, alignment: .leading, spacing: 20) {
                if library.feeds.isEmpty {
                    ForEach(0..<4, id: \.self) { _ in
                        RoundedRectangle(cornerRadius: 4).fill(Color(uiColor: .secondarySystemBackground))
                            .aspectRatio(1, contentMode: .fit)
                    }
                }
                ForEach(library.shows(oldest: oldest)) { feed in
                    NavigationLink {
                        EpisodesView(settings: $settings, feed: feed)
                    } label: {
                        VStack(alignment: .leading, spacing: 5) {
                            if let latest = feed.latest { Cover(episode: latest, radius: 10).aspectRatio(1, contentMode: .fit) }
                            Text(feed.title.displayText).font(.subheadline.weight(.medium)).lineLimit(1)
                            let count = library.unfinishedCount(feed)
                            Text(count == 0 ? "全部听完" : "\(count) 集未完播")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }.buttonStyle(.plain)
                }
            }
        }
    }
}

// List 在推断每项的行数时可能遍历整个 ForEach，只交给它已经滚到的部分。
// 数据源仍是完整的有序列表，搜索、置顶和连播不受分页边界影响。
struct PagedRows<Item: Identifiable, Row: View>: View {
    let items: ArraySlice<Item>
    var insets: EdgeInsets? = nil
    @ViewBuilder let row: (Item) -> Row
    private static var pageSize: Int { 40 }
    @State private var limit = Self.pageSize

    var body: some View {
        let page = items.prefix(limit)
        let tail = page.suffix(8)
        ForEach(page) { item in
            // 固定为一行，List 无需先求出每个子视图的 body 来确定行数。
            VStack(spacing: 0) { row(item) }
                .listRowInsets(insets)
                .alignSeparatorToContent(bothEdges: insets != nil)
                .firstListRow(item.id == page.first?.id)
                .onAppear {
                    if page.count == limit && limit < items.count && tail.contains(where: { $0.id == item.id }) {
                        limit += Self.pageSize
                    }
                }
        }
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
            PagedRows(items: library.favorites[...], insets: EpisodeRow.insets()) { episode in
                EpisodeRow(episode: episode, favoritesOnly: true)
            }
        }.listStyle(.plain).reservingMiniPlayer().navigationTitle("收藏")
    }
}

private struct PinnedView: View {
    @EnvironmentObject private var library: Library
    var body: some View {
        List {
            if library.pinnedEpisodes.isEmpty {
                Placeholder(symbol: "pin", title: "还没有置顶单集", detail: "在单集上向右滑动，轻点「置顶」。")
                    .listRowSeparator(.hidden)
            }
            PagedRows(items: library.pinnedEpisodes[...], insets: EpisodeRow.insets()) { episode in
                EpisodeRow(episode: episode, pinsOnly: true)
            }
        }.listStyle(.plain).reservingMiniPlayer().navigationTitle("置顶")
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
            PagedRows(items: latest[...], insets: EpisodeRow.insets()) { episode in
                EpisodeRow(episode: episode, latest: true)
            }
        }
        .listStyle(.plain).reservingMiniPlayer().navigationTitle("最新单集")
        .refreshable { await library.refresh() }
    }
}

private struct SearchResults: View {
    @EnvironmentObject private var library: Library
    @Binding var settings: Bool
    let query: String
    var body: some View {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let shows = text.isEmpty ? [] : library.feeds.filter { $0.title.localizedCaseInsensitiveContains(text) }
        let matches = text.isEmpty ? [] : library.ordered.filter { $0.title.localizedCaseInsensitiveContains(text) }
        List {
            if text.isEmpty {
                Placeholder(symbol: "magnifyingglass", title: "搜索资料库", detail: "输入节目或单集名称")
                    .listRowSeparator(.hidden)
            } else if shows.isEmpty && matches.isEmpty {
                Placeholder(symbol: "magnifyingglass", title: "没有找到结果", detail: "试试其他关键词")
                    .listRowSeparator(.hidden)
            }
            if !shows.isEmpty {
                Section("节目") {
                    ForEach(shows) { feed in
                        NavigationLink { EpisodesView(settings: $settings, feed: feed) } label: {
                            ShowRow(feed: feed)
                        }.firstListRow(feed.id == shows.first?.id)
                    }
                }
            }
            if !matches.isEmpty {
                Section("单集 · \(matches.count)") {
                    PagedRows(items: matches[...], insets: EpisodeRow.insets()) { episode in
                        EpisodeRow(episode: episode, search: text)
                    }.id(text)
                }
            }
        }.listStyle(.plain)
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

private struct EpisodesView: View {
    @EnvironmentObject private var library: Library
    @State private var management = false
    @Binding var settings: Bool
    var feed: Feed?
    @Environment(\.dynamicTypeSize) private var typeSize
    @AppStorage("hideFinished") private var hideFinished = true
    @AppStorage("collapsePins") private var collapsed = false
    @State private var done = false
    @State private var confirm = false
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
                .safeAreaInset(edge: .bottom) {
                    if let undo = library.undo, undo.feedID == show.id {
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
                }
                .onDisappear { if library.undo?.feedID == show.id { library.dismissUndo() } }
        } else {
            episodeList.navigationTitle(hideFinished ? "待收听" : "全部单集")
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
            PagedRows(items: rows, insets: EpisodeRow.insets(dense: feed == nil && typeSize <= .xLarge)) { row($0) }
                .id(search)
            if episodes.isEmpty { emptyState.listRowSeparator(.hidden) }
        }
        .listStyle(.plain)
        .reservingMiniPlayer()
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await library.refresh() }
        .toolbar {
            ToolbarItemGroup(placement: .navigationBarLeading) {
                if feed == nil && !pins.isEmpty { pinToggle }
            }
            ToolbarItemGroup(placement: .navigationBarTrailing) {
                if feed != nil && !pins.isEmpty && search.isEmpty { pinToggle }
                if !done {
                    Button { hideFinished.toggle() } label: {
                        Image(systemName: feed == nil ? "line.3.horizontal.decrease" :
                                hideFinished ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle")
                            .foregroundStyle(hideFinished ? Color.podcast : Color.secondary)
                    }
                    .accessibilityLabel(hideFinished ? "显示已完播" : "隐藏已完播")
                }
                more
            }
        }
        .confirmationDialog("将「\(show?.title.displayText ?? "")」的所有单集标为已完播？", isPresented: $confirm, titleVisibility: .visible) {
            Button("全部标为已完播") { if let show { library.complete(show) } }
        }
    }

    private func row(_ episode: Episode) -> some View {
        EpisodeRow(episode: episode, feed: feed?.id, onHome: feed == nil, search: search)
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
                Button { confirm = true } label: { menuLabel("全部标为已完播", systemImage: "checkmark.circle") }
                    .disabled(library.unfinishedCount(show) == 0)
            } label: {
                Image(systemName: "ellipsis")
            }.accessibilityLabel("筛选和排序")
        } else {
            SettingsMenu(title: "筛选与设置", settings: $settings, management: $management) {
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

private struct EpisodeRow: View {
    @EnvironmentObject private var library: Library
    @EnvironmentObject private var now: NowPlaying
    @EnvironmentObject private var downloads: Downloads
    let episode: Episode
    var feed: String?
    var offline = false
    var pinsOnly = false
    var onHome = false
    var favoritesOnly = false
    var latest = false
    var search = ""
    @Environment(\.dynamicTypeSize) private var typeSize

    private var dense: Bool { onHome && typeSize <= .xLarge }

    static func insets(dense: Bool = false) -> EdgeInsets {
        EdgeInsets(top: dense ? 10 : 14, leading: 18, bottom: dense ? 10 : 14, trailing: 18)
    }

    private var date: String {
        let day = Date(timeIntervalSince1970: episode.published / 1000)
        let calendar = Calendar.current
        if calendar.isDateInToday(day) { return "今天" }
        if calendar.isDateInYesterday(day) { return "昨天" }
        let format = Date.FormatStyle.dateTime.month().day().locale(Locale(identifier: "zh_CN"))
        return day.formatted(calendar.isDate(day, equalTo: Date(), toGranularity: .year) ? format : format.year())
    }

    var body: some View {
        let selected = now.state.id == episode.id
        let finished = library.finished(episode)
        let elapsed = selected ? now.state.position : library.history.progress[episode.id]?.p ?? 0
        let duration = selected && now.state.duration > 0 ? now.state.duration : episode.duration
        let remaining = elapsed > 0 && elapsed < duration && (!finished || selected)
        let item = downloads.items[episode.id]
        let size: CGFloat = dense ? 68 : 80
        HStack(spacing: 8) {
            Button {
                if offline, let item, !item.ready {
                    if item.error != nil { library.download(episode) }
                } else {
                    library.play(episode, feed: feed, offline: offline, pinsOnly: pinsOnly, latest: latest, search: search,
                                 favoritesOnly: favoritesOnly)
                }
            } label: {
                HStack(spacing: 12) {
                    if !typeSize.isAccessibilitySize {
                        Cover(episode: episode, radius: 9).frame(width: size, height: size)
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 5) {
                            if library.pinned(episode) {
                                Image(systemName: "pin.fill").foregroundStyle(Color.podcast).accessibilityLabel("已置顶")
                            }
                            if library.favorite(episode) {
                                Image(systemName: "heart.fill").foregroundStyle(.pink).accessibilityLabel("已收藏")
                            }
                            Text(episode.artist.displayText).lineLimit(1)
                            Spacer(minLength: 0)
                            if episode.published > 0 && !offline { Text(date).fixedSize() }
                            if offline, let item, item.ready { Text(fileSize(item.bytes)).fixedSize() }
                        }.font(.caption).foregroundStyle(.secondary)
                        Text(episode.title.displayText)
                            .font(dense ? .subheadline.weight(.semibold) : .body.weight(.medium))
                            .foregroundStyle(selected ? Color.podcast : finished ? Color.secondary : Color.primary)
                            .lineLimit(typeSize.isAccessibilitySize ? nil : 2)
                        HStack(spacing: 6) {
                            if selected {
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
                            }
                            if !offline || item?.ready == true { DownloadStatus(episode: episode) }
                        }.font(.caption).foregroundStyle(.secondary)
                        if offline, let item, !item.ready {
                            TransferStatus(item: item, transfer: downloads.progress)
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }.multilineTextAlignment(.leading).contentShape(Rectangle())
            }.buttonStyle(.plain).accessibilityIdentifier("episode." + episode.id)
                .disabled(offline && item?.ready != true && item?.error == nil)
                .accessibilityHint(offline && item?.ready != true ? "重新下载" :
                                    selected && now.state.playing ? "暂停播放" : finished ? "重新播放" : "播放单集")
            if offline, let item, !item.ready {
                DownloadButton(episode: episode)
            }
        }
        .contextMenu { EpisodeActions(episode: episode) }
        .swipeActions(edge: .leading, allowsFullSwipe: false) {
            if let item {
                Button(role: .destructive) { library.remove(item) } label: {
                    Label(item.ready || item.error != nil ? "移除" : "取消下载", systemImage: item.ready || item.error != nil ? "trash" : "xmark.circle")
                }.tint(.red)
            }
            if item == nil || item?.error != nil {
                Button { library.download(episode) } label: {
                    Label(item == nil ? "下载" : "重试", systemImage: "arrow.down.circle")
                }.tint(.podcast)
            }
            Button { library.togglePin(episode) } label: {
                Label(library.pinned(episode) ? "取消置顶" : "置顶", systemImage: library.pinned(episode) ? "pin.slash.fill" : "pin.fill")
            }.tint(.orange)
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            Button { library.toggleDone(episode) } label: {
                Label(finished ? "撤销完播" : "已完播", systemImage: finished ? "arrow.uturn.backward" : "checkmark")
            }.tint(.green)
            if onHome {
                if library.canEnqueue(episode: episode) {
                    Button { library.enqueue(episode, next: true) } label: {
                        Label("下一个播放", systemImage: "text.insert")
                    }.tint(.podcast)
                }
            } else {
                Button { library.toggleFavorite(episode) } label: {
                    Label(library.favorite(episode) ? "取消收藏" : "收藏",
                          systemImage: library.favorite(episode) ? "heart.slash.fill" : "heart.fill")
                }.tint(.pink)
            }
        }
    }
}

private struct ShowRow: View {
    @EnvironmentObject private var library: Library
    let feed: Feed
    var body: some View {
        let count = library.unfinishedCount(feed)
        HStack(spacing: 14) {
            if let episode = feed.latest { Cover(episode: episode).frame(width: 54, height: 54) }
            VStack(alignment: .leading, spacing: 4) {
                Text(feed.title.displayText).font(.headline).lineLimit(2)
                if let error = feed.err, !error.isEmpty {
                    Label("更新失败", systemImage: "icloud.slash").font(.caption).foregroundStyle(.orange)
                } else {
                    Text(count == 0 && !feed.episodes.isEmpty ? "全部听完" : "共 \(feed.episodes.count) 集")
                        .font(.subheadline).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 0)
            if count > 0 {
                Text("\(count)").font(.subheadline.monospacedDigit().weight(.medium))
                    .foregroundStyle(Color.podcast).padding(.horizontal, 9).padding(.vertical, 3)
                    .background(Color.podcast.opacity(0.1), in: Capsule())
                    .accessibilityLabel("\(count) 集未完播")
            }
        }.padding(.vertical, 4)
    }
}

private struct Subscriptions: View {
    @EnvironmentObject private var library: Library
    @Binding var settings: Bool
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
                    EpisodesView(settings: $settings, feed: feed)
                } label: {
                    ShowRow(feed: feed)
                }.firstListRow(feed.id == shows.first?.id)
            }
        }.listStyle(.plain).reservingMiniPlayer().navigationTitle("节目")
            .searchable(text: $query, prompt: "搜索订阅")
            .refreshable { await library.refresh() }
    }
}

private struct OfflineView: View {
    @EnvironmentObject private var downloads: Downloads
    @EnvironmentObject private var library: Library
    @Binding var settings: Bool
    @State private var clear = false
    var body: some View {
        let (ready, other) = downloads.sections
        List {
            if downloads.items.isEmpty {
                Placeholder(symbol: "arrow.down.circle", title: "还没有下载",
                            detail: "在单集上向右滑动，轻点「下载」即可离线收听。").listRowSeparator(.hidden)
            }
            if !other.isEmpty {
                Section("下载任务 · \(other.count)") {
                    PagedRows(items: other[...], insets: EpisodeRow.insets()) { item in
                        EpisodeRow(episode: item.episode, offline: true)
                    }
                }
            }
            if !ready.isEmpty {
                Section("已下载 \(ready.count) 集，\(fileSize(downloads.total))") {
                    PagedRows(items: ready[...], insets: EpisodeRow.insets()) { item in
                        EpisodeRow(episode: item.episode, offline: true)
                    }
                }
            }
        }.listStyle(.plain).reservingMiniPlayer().navigationTitle("已下载")
            .refreshable { await library.refresh() }
            .toolbar {
                Menu {
                    let failed = other.filter { $0.error != nil }
                    if !failed.isEmpty {
                        Button { failed.forEach { library.download($0.episode) } } label: {
                            menuLabel("重试 \(failed.count) 个下载", systemImage: "arrow.clockwise")
                        }
                    }
                    Button { settings = true } label: { menuLabel("下载设置", systemImage: "gearshape") }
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
