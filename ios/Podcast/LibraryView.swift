import SwiftUI

extension Color {
    static let podcast = Color(uiColor: UIColor { trait in
        trait.userInterfaceStyle == .dark
            ? UIColor(red: 0x4F / 255, green: 0x8C / 255, blue: 1, alpha: 1)
            : UIColor(red: 0x2F / 255, green: 0x6F / 255, blue: 0xE4 / 255, alpha: 1)
    })
}

private func length(_ duration: Double) -> String {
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
    @State private var art: UIImage?
    @State private var loaded: URL?

    var body: some View {
        ZStack {
            Color(uiColor: .secondarySystemBackground)
            if episode.artwork == nil {
                Image(systemName: "antenna.radiowaves.left.and.right").font(.title2).foregroundStyle(.secondary)
            }
            if let art, loaded == episode.artwork {
                Color.clear.overlay(Image(uiImage: art).resizable().scaledToFill())
            }
        }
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

struct LibraryView: View {
    @EnvironmentObject private var library: Library
    @EnvironmentObject private var downloads: Downloads
    @State private var settings = false
    @State private var tab = 0

    var body: some View {
        TabView(selection: $tab) {
            navigation {
                EpisodesView(settings: $settings)
            }.tabItem { Label("首页", systemImage: "house.fill") }.tag(0)
            navigation {
                CollectionView(settings: $settings)
            }.tabItem { Label("资料库", systemImage: "books.vertical.fill") }.tag(1)
            navigation {
                SearchView(settings: $settings)
            }.tabItem { Label("搜索", systemImage: "magnifyingglass") }.tag(2)
        }
        .sheet(isPresented: $library.expanded) { PlayerView() }
        .sheet(isPresented: $settings) { SettingsView() }
        .alert("下载出错", isPresented: Binding(get: { downloads.message != nil }, set: { if !$0 { downloads.message = nil } })) {
            Button("好") { downloads.message = nil }
        } message: { Text(downloads.message ?? "") }
    }

    private func navigation<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        NavigationView { content() }
            .navigationViewStyle(.stack)
            .safeAreaInset(edge: .bottom, spacing: 0) {
                MiniPlayer(episode: library.current)
                    .padding(.horizontal, 12).padding(.bottom, 6)
                    .background {
                        LinearGradient(colors: [.clear, Color(uiColor: .systemBackground)],
                                       startPoint: .top, endPoint: .center)
                            .ignoresSafeArea(edges: .bottom)
                    }
            }
    }
}

private struct CollectionView: View {
    @EnvironmentObject private var library: Library
    @Binding var settings: Bool
    @AppStorage("libraryOldest") private var oldest = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 14) {
                    Text("资料库").font(.largeTitle.bold()).accessibilityAddTraits(.isHeader)
                    Spacer()
                    Button { settings = true } label: {
                        Image(systemName: "gearshape").font(.title2)
                            .frame(width: 44, height: 44).contentShape(Rectangle())
                    }.accessibilityLabel("设置")
                }
                .frame(minHeight: 54)
                .padding(.top, 8).padding(.trailing, 20)
                Divider()
                entry("节目", icon: "square.stack") { Subscriptions(settings: $settings) }
                entry("置顶", icon: "pin") { PinnedView() }
                entry("已下载", icon: "arrow.down.circle") { OfflineView(settings: $settings) }
                entry("最新单集", icon: "clock") { LatestView() }
                Menu {
                    Picker("节目排序", selection: $oldest) {
                        Text("最近更新").tag(false)
                        Text("最早更新").tag(true)
                    }
                } label: {
                    HStack(spacing: 6) {
                        Text(oldest ? "最早更新" : "最近更新").font(.title2.bold()).foregroundStyle(.primary)
                        Image(systemName: "chevron.down").font(.subheadline.bold()).foregroundStyle(.secondary)
                    }.frame(minHeight: 44)
                }.buttonStyle(.plain).accessibilityHint("更改节目排序")
                    .padding(.top, 30).padding(.bottom, 4)
                ShowGrid(settings: $settings, oldest: oldest).padding(.trailing, 20)
            }.padding(.leading, 20).padding(.bottom, 20)
        }
        .navigationTitle("资料库").navigationBarHidden(true)
        .refreshable { await library.refresh() }
    }

    @ViewBuilder private func entry<Destination: View>(_ text: String, icon: String,
                                           @ViewBuilder destination: () -> Destination) -> some View {
        NavigationLink(destination: destination().navigationBarHidden(false)) {
            HStack(spacing: 16) {
                Image(systemName: icon).font(.system(size: 22)).foregroundStyle(Color.podcast).frame(width: 24)
                Text(text).font(.title2)
                Spacer()
                Image(systemName: "chevron.right").font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Color(uiColor: .tertiaryLabel))
            }
            .frame(minHeight: 47.75).padding(.trailing, 22).contentShape(Rectangle())
        }.buttonStyle(.plain)
        Divider()
    }
}

private struct ShowGrid: View {
    @EnvironmentObject private var library: Library
    @Binding var settings: Bool
    let oldest: Bool
    private let columns = Array(repeating: GridItem(.flexible(), spacing: 12), count: 2)

    private var shows: [(feed: Feed, episode: Episode)] {
        library.feeds.compactMap { feed -> (feed: Feed, episode: Episode)? in
            guard let latest = feed.latest else { return nil }
            return (feed, latest)
        }.sorted { a, b in
            if a.episode.published == b.episode.published {
                return a.feed.title.localizedStandardCompare(b.feed.title) == .orderedAscending
            }
            return oldest ? a.episode.published < b.episode.published : a.episode.published > b.episode.published
        }
    }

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
                ForEach(shows, id: \.feed.id) { show in
                    NavigationLink {
                        EpisodesView(settings: $settings, feed: show.feed).navigationBarHidden(false)
                    } label: {
                        VStack(alignment: .leading, spacing: 5) {
                            Cover(episode: show.episode, radius: 4).aspectRatio(1, contentMode: .fit)
                            Text(show.feed.title.displayText).font(.subheadline).lineLimit(1)
                        }
                    }.buttonStyle(.plain)
                }
            }
        }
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
            ForEach(library.pinnedEpisodes) { EpisodeRow(episode: $0, pinsOnly: true) }
        }.listStyle(.plain).navigationTitle("置顶")
        .toolbar {
            if !library.finishedPins.isEmpty {
                Button("取消已完播置顶") { library.unpinFinished() }
            }
        }
    }
}

private struct LatestView: View {
    @EnvironmentObject private var library: Library
    var body: some View {
        List(library.ordered.sorted { $0.published > $1.published }) { episode in
            EpisodeRow(episode: episode)
        }
        .listStyle(.plain).navigationTitle("最新单集")
        .refreshable { await library.refresh() }
    }
}

private struct SearchView: View {
    @EnvironmentObject private var library: Library
    @Binding var settings: Bool
    @State private var query = ""
    var body: some View {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let shows = library.feeds.filter { !text.isEmpty && $0.title.localizedCaseInsensitiveContains(text) }
        let matches = library.ordered.filter { !text.isEmpty && $0.title.localizedCaseInsensitiveContains(text) }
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
                        NavigationLink(feed.title.displayText) { EpisodesView(settings: $settings, feed: feed) }
                    }
                }
            }
            if !matches.isEmpty {
                Section("单集") { ForEach(matches) { EpisodeRow(episode: $0) } }
            }
        }.listStyle(.plain).navigationBarTitleDisplayMode(.inline)
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "节目或单集")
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
    @Binding var settings: Bool
    var feed: Feed?
    @AppStorage("hideFinished") private var hideFinished = true
    @AppStorage("collapsePins") private var collapsed = false
    @State private var done = false
    @State private var confirm = false
    @State private var query = ""

    private var visible: [Episode] {
        let results = library.ordered.filter {
            (feed == nil || feed?.id == $0.feed) &&
            (done ? library.finished($0) : (!hideFinished || !library.finished($0))) &&
            (query.isEmpty || $0.title.localizedCaseInsensitiveContains(query) || $0.artist.localizedCaseInsensitiveContains(query))
        }
        if !done { return results }
        let records = library.history.progress
        return results.sorted { (records[$0.id]?.c ?? 0) > (records[$1.id]?.c ?? 0) }
    }

    @ViewBuilder
    var body: some View {
        if let feed {
            episodeList
                .navigationTitle(feed.title.displayText)
                .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .automatic), prompt: "搜索单集")
        } else {
            episodeList
        }
    }

    private var pinToggle: some View {
        Button { withAnimation { collapsed.toggle() } } label: {
            Image(systemName: collapsed ? "pin" : "pin.fill")
        }
        .accessibilityLabel(collapsed ? "展开置顶" : "收起置顶")
        .accessibilityIdentifier("togglePins")
    }

    private var episodeList: some View {
        let episodes = visible
        let pins = episodes.prefix { !done && library.pinned($0) }
        let regular = episodes.dropFirst(pins.count)
        let firstID = collapsed ? regular.first?.id : episodes.first?.id
        return List {
            if let notice = library.notice {
                Button { Task { await library.refresh() } } label: {
                    Label(notice, systemImage: "arrow.clockwise.icloud")
                        .font(.subheadline).foregroundStyle(.secondary)
                }
            }
            if !library.undo.isEmpty {
                HStack {
                    Text("已标记 \(library.undo.count) 集完播").font(.subheadline)
                    Spacer()
                    Button("撤销") { library.undoComplete() }
                    Button { library.undo = [:] } label: { Image(systemName: "xmark.circle.fill") }
                        .accessibilityLabel("关闭")
                }.buttonStyle(.borderless)
            }
            if !collapsed {
                ForEach(pins) { episode in
                    EpisodeRow(episode: episode, feed: feed?.id, compact: feed == nil)
                        .listRowSeparator(feed == nil && episode.id == firstID ? .hidden : .automatic, edges: .top)
                }
            }
            if !regular.isEmpty {
                if feed != nil {
                    Text(done ? "最近完播" : (!query.isEmpty ? "搜索结果" : library.newestFirst ? "最新单集" : "最早单集"))
                        .font(.title2.bold()).listRowSeparator(.hidden)
                }
                ForEach(regular) { episode in
                    EpisodeRow(episode: episode, feed: feed?.id, compact: feed == nil)
                        .listRowSeparator(feed == nil && episode.id == firstID ? .hidden : .automatic, edges: .top)
                }
            } else if pins.isEmpty {
                if library.refreshing && library.feeds.isEmpty {
                    ProgressView("正在读取订阅…").frame(maxWidth: .infinity).padding(.top, 100).listRowSeparator(.hidden)
                } else {
                    Placeholder(symbol: query.isEmpty ? "headphones" : "magnifyingglass",
                                title: query.isEmpty ? "暂无单集" : "没有找到相关单集",
                                detail: query.isEmpty ? "下拉刷新或调整筛选条件" : "试试其他关键词")
                        .listRowSeparator(.hidden)
                }
            }
        }
        .listStyle(.plain)
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await library.refresh() }
        .toolbar {
            ToolbarItemGroup(placement: .navigationBarLeading) {
                if feed == nil {
                    if done { Text("最近完播").font(.subheadline.bold()) }
                    else if !pins.isEmpty { pinToggle }
                }
            }
            ToolbarItemGroup(placement: .navigationBarTrailing) {
                if feed != nil && !pins.isEmpty { pinToggle }
                if !done {
                    Button { hideFinished.toggle() } label: {
                        Image(systemName: "line.3.horizontal.decrease")
                            .foregroundStyle(hideFinished ? Color.podcast : Color.secondary)
                    }
                    .accessibilityLabel(hideFinished ? "显示已完播" : "隐藏已完播")
                }
                Menu {
                    Picker("单集", selection: $done) {
                        Text("节目列表").tag(false)
                        Text("最近完播").tag(true)
                    }
                    if !done {
                        Picker("排序", selection: $library.newestFirst) {
                            Text("最新在前").tag(true)
                            Text("最早在前").tag(false)
                        }
                    }
                    if feed != nil {
                        Button { confirm = true } label: { menuLabel("全部标为已完播", systemImage: "checkmark.circle") }
                    } else if !library.finishedPins.isEmpty {
                        Button { library.unpinFinished() } label: {
                            menuLabel("取消已完播置顶", systemImage: "pin.slash")
                        }
                    }
                    if feed == nil {
                        Divider()
                        Button { settings = true } label: { menuLabel("设置", systemImage: "gearshape") }
                    }
                } label: {
                    Image(systemName: done || !library.newestFirst
                          ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle")
                }.accessibilityLabel(feed == nil ? "筛选与设置" : "筛选和排序")
            }
        }
        .confirmationDialog("将这个节目的所有单集标为已完播？", isPresented: $confirm, titleVisibility: .visible) {
            Button("全部标为已完播") { if let feed { library.complete(feed) } }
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
    let progress: Double?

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

private struct DownloadStatus: View {
    @EnvironmentObject private var downloads: Downloads
    let episode: Episode
    var body: some View {
        if let item = downloads.items[episode.id] {
            if item.ready {
                Image(systemName: "arrow.down.circle.fill").foregroundStyle(.secondary)
                    .accessibilityLabel("已下载")
            } else if item.error != nil {
                Image(systemName: "exclamationmark.circle").foregroundStyle(.orange)
                    .accessibilityLabel("下载失败")
            } else {
                DownloadRing(progress: downloads.progress[item.id])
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
                    DownloadRing(progress: downloads.progress[item.id])
                        .frame(width: 22, height: 22)
                        .overlay(Image(systemName: "stop.fill").font(.system(size: 9)))
                }.accessibilityLabel("取消下载")
            } else {
                Button { library.download(episode) } label: {
                    Image(systemName: item == nil ? "arrow.down.circle" : "exclamationmark.arrow.circlepath")
                        .foregroundStyle(item == nil ? Color.secondary : .orange)
                }.accessibilityLabel(item == nil ? "下载单集" : "重新下载")
            }
        }.font(.title3).frame(width: 40, height: 44).contentShape(Rectangle()).buttonStyle(.borderless)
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
    var compact = false
    @Environment(\.dynamicTypeSize) private var typeSize

    private var dense: Bool { compact && typeSize <= .xLarge }

    private var date: String {
        let day = Date(timeIntervalSince1970: episode.published / 1000)
        if Calendar.current.isDateInToday(day) { return "今天" }
        if Calendar.current.isDateInYesterday(day) { return "昨天" }
        return day.formatted(.dateTime.month().day().locale(Locale(identifier: "zh_CN")))
    }

    var body: some View {
        let selected = now.state.id == episode.id
        let finished = library.finished(episode)
        let elapsed = selected ? now.state.position : library.history.progress[episode.id]?.p ?? 0
        let duration = selected && now.state.duration > 0 ? now.state.duration : episode.duration
        let remaining = elapsed > 0 && elapsed < duration && !finished
        let time = remaining ? duration - elapsed : duration
        let item = downloads.items[episode.id]
        Button {
            library.play(episode, feed: feed, offline: offline, pinsOnly: pinsOnly)
        } label: {
            HStack(alignment: .center, spacing: dense ? 10 : 13) {
                Cover(episode: episode, radius: dense ? 6 : 8)
                    .frame(width: dense ? 80 : 86, height: dense ? 66 : 86)
                VStack(alignment: .leading, spacing: dense ? 5 : 6) {
                    HStack(spacing: 7) {
                        if compact && library.pinned(episode) {
                            Image(systemName: "pin.fill").foregroundStyle(Color.podcast)
                        }
                        Text(episode.artist.displayText).lineLimit(1)
                        if dense {
                            durationLabel(time, remaining: remaining).fixedSize()
                            Spacer(minLength: 0)
                        }
                        if episode.published > 0 && !offline { Text(date).fixedSize() }
                        if offline, let item, item.ready { Text(fileSize(item.bytes)).fixedSize() }
                    }.font(.caption).foregroundStyle(.secondary)
                    Text(episode.title.displayText).font(.subheadline.weight(.semibold))
                        .foregroundStyle(selected ? Color.podcast : Color.primary)
                        .multilineTextAlignment(.leading).lineLimit(2)
                    if !dense {
                        durationLabel(time, remaining: remaining)
                    }
                    if offline, let item, !item.ready {
                        Text(item.error ?? downloads.progress[item.id].map { "正在下载 \(Int($0 * 100))%" } ?? "等待下载")
                            .font(.caption).foregroundStyle(item.error == nil ? Color.secondary : .orange).lineLimit(2)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }.contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityIdentifier("episode." + episode.id)
        .padding(.vertical, dense ? 0 : 5)
        .listRowInsets(dense ? EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16) : nil)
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
        }
    }

    private func durationLabel(_ time: Double, remaining: Bool) -> some View {
        HStack(spacing: dense ? 5 : 8) {
            if time > 0 {
                let value = dense && time >= 3600 ? clockText(time) : length(time)
                Text((remaining ? "剩余 " : "") + value)
                    .font(.caption).foregroundStyle(.secondary)
            }
            DownloadStatus(episode: episode)
        }
    }
}

private struct Subscriptions: View {
    @EnvironmentObject private var library: Library
    @Binding var settings: Bool
    @State private var query = ""
    var body: some View {
        List {
            ForEach(library.feeds.filter { query.isEmpty || $0.title.localizedCaseInsensitiveContains(query) }) { feed in
                NavigationLink {
                    EpisodesView(settings: $settings, feed: feed)
                } label: {
                    HStack(spacing: 14) {
                        if let episode = feed.episodes.first { Cover(episode: episode, radius: 5).frame(width: 58, height: 58) }
                        VStack(alignment: .leading, spacing: 5) {
                            Text(feed.title.displayText).font(.headline)
                            Text("\(feed.episodes.filter { !library.finished($0) }.count) 集未完播，共 \(feed.episodes.count) 集")
                                .font(.subheadline).foregroundStyle(.secondary)
                        }
                    }.padding(.vertical, 4)
                }
            }
        }.listStyle(.plain).navigationTitle("节目")
            .searchable(text: $query, prompt: "搜索订阅")
            .refreshable { await library.refresh() }
            .toolbar {
                NavigationLink { Management() } label: { Image(systemName: "server.rack") }
                    .accessibilityLabel("订阅管理")
            }
    }
}

private struct OfflineView: View {
    @EnvironmentObject private var downloads: Downloads
    @EnvironmentObject private var library: Library
    @Binding var settings: Bool
    @State private var clear = false
    var body: some View {
        let ready = downloads.ordered.filter(\.ready)
        let other = downloads.ordered.filter { !$0.ready }
        List {
            if downloads.items.isEmpty {
                Placeholder(symbol: "arrow.down.circle", title: "还没有下载",
                            detail: "在单集上向左滑动，轻点「下载」即可离线收听。").listRowSeparator(.hidden)
            }
            if !other.isEmpty {
                Section("下载任务") {
                    ForEach(other) { EpisodeRow(episode: $0.episode, offline: true) }
                }
            }
            if !ready.isEmpty {
                Section("已下载 \(ready.count) 集，\(fileSize(downloads.total))") {
                    ForEach(ready) { EpisodeRow(episode: $0.episode, offline: true) }
                }
            }
        }.listStyle(.plain).navigationTitle("已下载")
            .toolbar {
                Menu {
                    Button { settings = true } label: { menuLabel("下载设置", systemImage: "gearshape") }
                    Button(role: .destructive) { clear = true } label: {
                        destructiveLabel("移除所有下载")
                    }.tint(.red).disabled(ready.isEmpty)
                } label: { Image(systemName: "ellipsis.circle") }.accessibilityLabel("下载管理")
            }
            .confirmationDialog("移除 \(ready.count) 集下载，释放 \(fileSize(downloads.total))？收听记录将保留。",
                                isPresented: $clear, titleVisibility: .visible) {
                Button("移除所有下载", role: .destructive) { ready.forEach(library.remove) }
            }
    }
}
