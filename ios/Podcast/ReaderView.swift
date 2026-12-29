import SwiftUI
import ImageIO
import UniformTypeIdentifiers

// 首页只有当天文章。订阅管理和历史文章由资料库进入，共用同一个 ReaderStore。
struct ReaderHome: View {
    @EnvironmentObject private var store: ReaderStore
    @Environment(\.scenePhase) private var phase
    @State private var day = Date()
    @State private var onlyUnread = true

    var body: some View {
        let calendar = Calendar.current
        let today = store.articles.filter { calendar.isDate($0.sortDate, inSameDayAs: day) }
        let unread = today.filter { !$0.isRead }
        let filtering = onlyUnread && !unread.isEmpty
        ReaderResults(store: store, articles: filtering ? unread : today,
                      search: "", showMarkAll: true, today: true)
            .navigationTitle("阅读").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    TimelineFilter(active: filtering) { onlyUnread.toggle() }
                        .accessibilityLabel(filtering ? "显示今天全部文章" : "只显示今天未读文章")
                        .accessibilityIdentifier("reader.todayFilter")
                        .disabled(unread.isEmpty)
                }
            }
            .onChange(of: unread.isEmpty) { if $0 { onlyUnread = true } }
            .onChange(of: calendar.startOfDay(for: day)) { _ in onlyUnread = true }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.significantTimeChangeNotification)) { _ in
                day = Date()
            }
            .onChange(of: phase) { if $0 == .active { day = Date() } }
    }
}

struct ReaderLibraryPresentation {
    var adding = false
    var account = false
    var importing = false
}

// 弹窗由资料库页面承载，避免列表分组滚动或重建时丢失展示状态。
struct ReaderLibraryDialogs: ViewModifier {
    @EnvironmentObject private var store: ReaderStore
    @Binding var presentation: ReaderLibraryPresentation

    func body(content: Content) -> some View {
        content
            .sheet(isPresented: $presentation.adding) { AddReaderFeed(store: store) }
            .sheet(isPresented: $presentation.account) { ReaderAccount(store: store) }
            .fileImporter(isPresented: $presentation.importing, allowedContentTypes: [.xml, UTType(filenameExtension: "opml") ?? .data]) { result in
                switch result {
                case .success(let url): Task { await store.importOPML(url) }
                case .failure(let error): store.notice = error.localizedDescription
                }
            }
    }
}

struct ReaderLibrary: View {
    @EnvironmentObject private var store: ReaderStore
    @Binding var presentation: ReaderLibraryPresentation
    @AppStorage("reader.unreadCount") private var counts = UnreadCountDisplay.count

    var body: some View {
        let unread = store.articles.lazy.filter { !$0.isRead }
        Section {
            ForEach([ReaderScope.all, .starred], id: \.self) { scope in
                let count = scope == .starred ? unread.filter(scope.includes).count : unread.count
                NavigationLink {
                    ReaderTimeline(store: store, title: scope.title, scope: scope)
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: scope.icon).font(.title3).frame(width: 24)
                            .foregroundColor(scope == .starred ? .yellow : .podcast)
                        Text(scope.title)
                        Spacer()
                        UnreadBadge(count: count)
                    }.frame(minHeight: 32)
                }
                .accessibilityIdentifier("reader." + scope.rawValue)
                .accessibilityLabel(scope.title).accessibilityValue(counts.accessibilityText(for: count) ?? "")
            }
            NavigationLink {
                ReaderSubscriptions(store: store)
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "dot.radiowaves.left.and.right").font(.title3).foregroundColor(.podcast).frame(width: 24)
                    Text("订阅源")
                    Spacer()
                    if !store.feeds.isEmpty {
                        Text("\(store.feeds.count)").monospacedDigit().foregroundStyle(.secondary).accessibilityHidden(true)
                    }
                }.frame(minHeight: 32)
            }
            .accessibilityIdentifier("reader.sources").accessibilityLabel("订阅源")
            .accessibilityValue(String(store.feeds.count))
            if let notice = store.notice {
                HStack {
                    Text(notice).font(.subheadline).foregroundStyle(.secondary)
                    Spacer()
                    Button { store.notice = nil } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.borderless).accessibilityLabel("关闭提示")
                }
            }
        } header: {
            HStack(spacing: 0) {
                Text("阅读").font(.headline).foregroundColor(.primary)
                Spacer()
                if store.busy { ProgressView().controlSize(.small) }
                Menu {
                    Button { presentation.account = true } label: {
                        menuLabel("FreshRSS 账号", systemImage: "person.crop.circle")
                    }.accessibilityIdentifier("reader.account")
                    Button { Task { await store.refresh() } } label: {
                        menuLabel("刷新全部订阅", systemImage: "arrow.clockwise")
                    }.disabled(store.busy || (!store.connected && store.feeds.isEmpty))
                    Picker("未读标记", selection: $counts) {
                        Text("数字").tag(UnreadCountDisplay.count)
                        Text("圆点").tag(UnreadCountDisplay.dot)
                        Text("隐藏").tag(UnreadCountDisplay.hidden)
                    }.pickerStyle(.menu)
                    Divider()
                    Toggle("显示本机订阅", isOn: $store.showLocal)
                        .accessibilityIdentifier("reader.showLocal")
                    importButton.disabled(store.busy)
                } label: { Image(systemName: "gear").frame(width: 40, height: 36) }
                .accessibilityLabel("阅读选项").accessibilityIdentifier("reader.settings")
                Button { presentation.adding = true } label: {
                    Image(systemName: "plus").frame(width: 40, height: 36).contentShape(Rectangle())
                }
                .accessibilityLabel("添加本机订阅").accessibilityIdentifier("reader.add")
                .disabled(store.busy)
            }
            .textCase(nil).font(.body).foregroundColor(.podcast).buttonStyle(.borderless)
        }
    }

    private var importButton: some View {
        Button { presentation.importing = true } label: { Label("导入 OPML 到本机", systemImage: "square.and.arrow.down") }
    }
}

private struct ReaderSubscriptions: View {
    @ObservedObject var store: ReaderStore
    @State private var query = ""
    @State private var hideRead = false
    @State private var adding = false
    @State private var account = false

    var body: some View {
        let search = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let matches = search.isEmpty ? store.feeds : store.feeds.filter { $0.title.localizedCaseInsensitiveContains(search) }
        List {
            if matches.isEmpty && !search.isEmpty {
                Placeholder(symbol: "magnifyingglass", title: "没有找到订阅源", detail: "试试其他关键词")
                    .listRowSeparator(.hidden)
            } else {
                let remote = matches.filter { $0.remoteID != nil }
                if store.connected && (search.isEmpty || !remote.isEmpty) {
                    ReaderSources(store: store, feeds: remote, title: "FreshRSS", groupFolders: true, hideRead: hideRead)
                } else if !store.connected && search.isEmpty {
                    Section("FreshRSS") {
                        Button { account = true } label: {
                            Label("登录 FreshRSS", systemImage: "person.crop.circle")
                        }.accessibilityIdentifier("reader.connect")
                    }.textCase(nil)
                }
                if store.showLocal {
                    let local = matches.filter { $0.remoteID == nil }
                    if !local.isEmpty || search.isEmpty {
                        ReaderSources(store: store, feeds: local, title: "本机订阅", hideRead: hideRead)
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("订阅源").navigationBarTitleDisplayMode(.inline)
        .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .automatic), prompt: "搜索订阅源")
        .refreshable { await store.refresh() }
        .toolbar {
            ToolbarItemGroup(placement: .navigationBarTrailing) {
                if store.busy { ProgressView().controlSize(.small) }
                if !store.feeds.isEmpty { ReaderFilter(hideRead: $hideRead, item: "订阅源") }
                Button { adding = true } label: { Image(systemName: "plus") }
                    .accessibilityLabel("添加本机订阅").accessibilityIdentifier("reader.add")
                    .disabled(store.busy)
            }
        }
        .sheet(isPresented: $adding) { AddReaderFeed(store: store) }
        .sheet(isPresented: $account) { ReaderAccount(store: store) }
    }
}

private struct ReaderAccount: View {
    @ObservedObject var store: ReaderStore
    @Environment(\.dismiss) private var dismiss
    @State private var password = ""
    @State private var failure: String?
    @State private var submitting = false
    @State private var confirming = false

    var body: some View {
        NavigationView {
            Form {
                Section {
                    HStack {
                        Text("服务器")
                        Spacer()
                        Text(store.endpoint.host ?? store.endpoint.absoluteString).foregroundStyle(.secondary)
                    }
                    HStack {
                        Text("用户名")
                        Spacer()
                        Text(store.username).foregroundStyle(.secondary)
                    }
                }
                if store.connected {
                    Button("在本机退出登录", role: .destructive) { confirming = true }
                        .disabled(store.busy).accessibilityIdentifier("reader.logout")
                } else {
                    Section {
                        SecureField("API 密码", text: $password)
                            .textContentType(.password).submitLabel(.go).onSubmit(login)
                            .disabled(submitting).accessibilityIdentifier("reader.password")
                    } footer: {
                        Text("请在 FreshRSS 网页的个人资料中设置 API 密码。")
                    }
                    if let failure { Text(failure).font(.subheadline).foregroundStyle(.red) }
                    if submitting {
                        ProgressView("正在登录…").frame(maxWidth: .infinity)
                    } else {
                        Button("登录", action: login).disabled(store.busy || password.isEmpty)
                            .accessibilityIdentifier("reader.login")
                    }
                }
            }
            .navigationTitle("FreshRSS 账号").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(store.connected ? "完成" : "取消") { dismiss() }.disabled(submitting)
                }
            }
            .alert("在本机退出 FreshRSS？", isPresented: $confirming) {
                Button("取消", role: .cancel) {}
                Button("退出登录", role: .destructive) {
                    store.logout()
                    dismiss()
                }
            } message: {
                Text("本机上的 FreshRSS 缓存和未同步更改将被移除。服务器上的订阅会保留。")
            }
        }
        .navigationViewStyle(.stack)
        .interactiveDismissDisabled(submitting)
    }

    private func login() {
        guard !submitting, !store.busy, !password.isEmpty else { return }
        submitting = true
        failure = nil
        Task {
            defer { submitting = false }
            do {
                try await store.login(password: password)
                password = ""
                dismiss()
            } catch { failure = error.localizedDescription }
        }
    }
}

private struct AddReaderFeed: View {
    @ObservedObject var store: ReaderStore
    @Environment(\.dismiss) private var dismiss
    @FocusState private var focused: Bool
    @State private var input = ""
    @State private var failure: String?
    @State private var submitting = false

    private var address: String { input.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        NavigationView {
            Form {
                Section {
                    TextField("https://example.com/feed", text: $input)
                        .keyboardType(.URL).textInputAutocapitalization(.never).disableAutocorrection(true)
                        .focused($focused).submitLabel(.go).onSubmit(subscribe)
                        .disabled(submitting).accessibilityIdentifier("reader.url")
                } header: {
                    Text("网站或订阅地址")
                } footer: {
                    Text("支持 RSS、Atom 和 JSON Feed。")
                }
                if let failure { Text(failure).foregroundStyle(.red).font(.subheadline) }
            }
            .navigationTitle("添加本机订阅").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() }.disabled(submitting) }
                ToolbarItem(placement: .confirmationAction) {
                    if submitting {
                        ProgressView()
                    } else {
                        Button("订阅", action: subscribe).disabled(address.isEmpty)
                            .accessibilityIdentifier("reader.subscribe")
                    }
                }
            }
            .onAppear { focused = true }
        }
        .navigationViewStyle(.stack)
        .interactiveDismissDisabled(submitting)
    }

    private func subscribe() {
        guard !submitting, !address.isEmpty else { return }
        failure = nil
        submitting = true
        Task {
            defer { submitting = false }
            do {
                try await store.add(address)
                dismiss()
            } catch { failure = error.localizedDescription }
        }
    }
}

// 对照 NetNewsWire iOS MainFeedCollectionHeaderReusableView 和 MainFeedCollectionViewCell，
// 将可折叠的订阅分组和未读数布局移植到 SwiftUI。
private struct ReaderHeader: View {
    let title: String
    @Binding var expanded: Bool
    var count = 0

    var body: some View {
        Button { withAnimation { expanded.toggle() } } label: {
            HStack {
                Text(title).textCase(nil).font(.headline).foregroundColor(.primary)
                Spacer()
                if !expanded { UnreadBadge(count: count) }
                Image(systemName: "chevron.down").font(.subheadline.bold()).foregroundColor(.podcast)
                    .rotationEffect(.degrees(expanded ? 0 : -90))
            }.frame(minHeight: 32).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityValue(expanded ? "已展开" : "已折叠")
    }
}

private struct ReaderFilter: View {
    @Binding var hideRead: Bool
    let item: String

    var body: some View {
        TimelineFilter(active: hideRead) { hideRead.toggle() }
            .accessibilityLabel((hideRead ? "显示全部" : "隐藏已读") + item)
    }
}

private struct MarkFeedReadButtons: View {
    let store: ReaderStore
    let feed: ReaderFeed
    var author: String?

    var body: some View {
        Button { store.markRead(feed.articles(by: author)) } label: {
            Label("已读「\((author ?? feed.title).displayText)」", systemImage: "checkmark.circle")
        }
        .accessibilityIdentifier("reader.markFeedRead")

        if author != nil {
            Button { store.markRead(feed.articles) } label: {
                Label("已读「\(feed.title.displayText)」", systemImage: "tray.full")
            }
            .accessibilityIdentifier("reader.markParentRead")
        } else if let folder = feed.folder, !folder.isEmpty {
            Button {
                store.markRead(store.feeds.filter { $0.folder == folder }.flatMap(\.articles))
            } label: {
                Label("已读「\(folder.displayText)」", systemImage: "folder")
            }
            .accessibilityIdentifier("reader.markParentRead")
        }
    }
}

private struct ReaderSources: View {
    @ObservedObject var store: ReaderStore
    let feeds: [ReaderFeed]
    var title = "订阅源"
    var groupFolders = false
    var hideRead = false
    @State private var removing: ReaderFeed?
    @State private var current: URL?
    @State private var expanded = true
    @State private var folders = Set<String>()

    var body: some View {
        // 隐藏已读时仍保留当前订阅源的导航链接，直至用户返回。
        let visible = hideRead ? feeds.filter { $0.url == current || $0.unreadCount > 0 } : feeds
        Section {
            if expanded {
                if feeds.isEmpty {
                    Text(store.busy ? "正在同步订阅源…" : "暂无订阅源").foregroundStyle(.secondary)
                } else if visible.isEmpty {
                    Text("所有订阅源已读").foregroundStyle(.secondary)
                }
                if groupFolders {
                    let groups = Dictionary(grouping: visible) { $0.folder ?? "" }
                    let names = groups.keys.filter { !$0.isEmpty }.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
                    ForEach(names, id: \.self) { name in
                        let children = groups[name] ?? []
                        folderRow(name, children: children)
                        if folders.contains(name) {
                            ForEach(children) { feed in feedRow(feed, indented: true) }
                        }
                    }
                    ForEach(groups[""] ?? []) { feed in feedRow(feed) }
                } else {
                    ForEach(visible) { feed in feedRow(feed) }
                }
            }
        } header: {
            ReaderHeader(title: title, expanded: $expanded, count: feeds.reduce(0) { $0 + $1.unreadCount })
        }
        .alert("取消订阅？", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
               presenting: removing) { feed in
            Button("取消", role: .cancel) {}
            Button("取消订阅", role: .destructive) { store.remove(feed) }
        } message: { feed in
            Text("将从本机移除「\(feed.title)」的所有文章和星标。")
        }
    }

    private func folderRow(_ name: String, children: [ReaderFeed]) -> some View {
        let open = folders.contains(name)
        return Button {
            withAnimation {
                if open { folders.remove(name) }
                else { folders.insert(name) }
            }
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "folder").foregroundColor(.podcast).frame(width: 24)
                Text(name.displayText).lineLimit(1)
                Spacer()
                UnreadBadge(count: children.reduce(0) { $0 + $1.unreadCount })
                Image(systemName: "chevron.right").font(.footnote.bold()).foregroundStyle(.secondary)
                    .rotationEffect(.degrees(open ? 90 : 0))
            }.frame(minHeight: 32).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityValue(open ? "已展开" : "已折叠")
    }

    private func feedRow(_ feed: ReaderFeed, indented: Bool = false) -> some View {
        NavigationLink(tag: feed.url, selection: $current) {
            ReaderTimeline(store: store, title: feed.title.displayText, feedURL: feed.url)
        } label: {
            HStack(spacing: 8) {
                Text(feed.title.displayText).lineLimit(2)
                Spacer()
                UnreadBadge(count: feed.unreadCount)
            }.frame(minHeight: 32).padding(.leading, indented ? 16 : 0)
        }
        .contextMenu {
            MarkFeedReadButtons(store: store, feed: feed)
            if let address = feed.sourceURL ?? (feed.remoteID == nil ? feed.url : nil) {
                Button { UIPasteboard.general.url = address } label: {
                    Label("复制订阅地址", systemImage: "doc.on.doc")
                }
            }
            if feed.remoteID == nil { unsubscribe(feed) }
        }
        .swipeActions(allowsFullSwipe: false) {
            if feed.remoteID == nil { unsubscribe(feed) }
        }
    }

    private func unsubscribe(_ feed: ReaderFeed) -> some View {
        Button(role: .destructive) { removing = feed } label: { Label("取消订阅", systemImage: "trash") }
            .disabled(store.busy)
    }
}

private enum ReaderScope: String, CaseIterable {
    case starred, all

    var title: String {
        switch self {
        case .starred: return "星标"
        case .all: return "全部文章"
        }
    }

    var icon: String {
        switch self {
        case .starred: return "star.fill"
        case .all: return "tray.full"
        }
    }

    var includes: (ReaderArticle) -> Bool {
        switch self {
        case .starred: return { $0.isStarred }
        case .all: return { _ in true }
        }
    }
}

extension Array where Element == ReaderArticle {
    func matching(_ text: String) -> [ReaderArticle] {
        guard !text.isEmpty else { return self }
        return filter { $0.title.localizedCaseInsensitiveContains(text) || $0.text.localizedCaseInsensitiveContains(text) }
    }
}

private struct ReaderTimeline: View {
    @ObservedObject var store: ReaderStore
    let title: String
    var scope: ReaderScope = .all
    var feedURL: URL?
    var author: String?
    @State private var query = ""
    @State private var hideRead = false

    var body: some View {
        let search = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let source = feedURL.map { url in store.feeds.first { $0.url == url }?.articles(by: author) ?? [] } ?? store.articles
        let matches = scope == .all ? source : source.filter(scope.includes)
        let articles = (hideRead ? matches.filter { !$0.isRead } : matches).matching(search)
        ReaderResults(store: store, articles: articles, search: search, showMarkAll: true)
            .navigationTitle(title).navigationBarTitleDisplayMode(.inline)
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .automatic), prompt: "搜索文章")
            .toolbar { ReaderFilter(hideRead: $hideRead, item: "文章") }
    }
}

struct ReaderResults: View {
    @ObservedObject var store: ReaderStore
    let articles: [ReaderArticle]
    let search: String
    var sources: [ReaderFeed] = []
    var podcasts: PodcastSearchSections?
    var showMarkAll = false
    var today = false
    @State private var selected: ReaderArticle?
    @State private var selectedSource: (url: URL, author: String?)?

    var body: some View {
        let feeds = Dictionary(uniqueKeysWithValues: store.feeds.map { ($0.url, $0) })
        List {
            if !sources.isEmpty { ReaderSources(store: store, feeds: sources) }
            if let podcasts { podcasts }
            if articles.isEmpty && sources.isEmpty && podcasts?.isEmpty != false {
                if store.busy && search.isEmpty {
                    ProgressView("正在刷新…").frame(maxWidth: .infinity).padding(.vertical, 60)
                        .listRowSeparator(.hidden)
                } else if search.isEmpty {
                    Placeholder(symbol: today ? "sun.max" : "newspaper", title: today ? "今天暂无文章" : "暂无文章",
                                detail: store.notice ?? (store.connected || !store.feeds.isEmpty ? "下拉刷新订阅" : "在「资料库」的「阅读」中登录 FreshRSS 或添加订阅"))
                        .listRowSeparator(.hidden)
                } else {
                    Placeholder(symbol: "magnifyingglass", title: "没有找到结果", detail: "试试其他关键词")
                        .listRowSeparator(.hidden)
                }
            }
            if podcasts != nil && !articles.isEmpty {
                Section("文章 \(articles.count)") { rows(feeds) }
            } else {
                rows(feeds)
            }
        }
        .listStyle(.plain)
        .refreshable { await store.refresh() }
        .toolbar {
            ToolbarItem(placement: .navigationBarLeading) {
                if showMarkAll { markAllButton }
            }
        }
        // 打开未读文章时该行会从列表移除，详情的导航状态需独立于行。
        .background {
            NavigationLink(isActive: Binding(get: { selected != nil }, set: { if !$0 { selected = nil } })) {
                if let selected { ReaderDetail(snapshot: selected, store: store) }
            } label: { EmptyView() }
        }
        .background {
            NavigationLink(isActive: Binding(get: { selectedSource != nil }, set: { if !$0 { selectedSource = nil } })) {
                if let target = selectedSource, let feed = feeds[target.url] {
                    ReaderTimeline(store: store, title: (target.author ?? feed.title).displayText,
                                   feedURL: feed.url, author: target.author)
                }
            } label: { EmptyView() }
        }
    }

    private func rows(_ feeds: [URL: ReaderFeed]) -> some View {
        PagedRows(items: articles[...], insets: TimelineLayout.insets, hideLastSeparator: true) { article in
            articleRow(article, feed: feeds[article.feedURL])
        }.id(search)
    }

    private var markAllButton: some View {
        let hasUnread = articles.contains { !$0.isRead }
        return Button { store.markRead(articles) } label: {
            Image(systemName: "checkmark.circle")
                .foregroundStyle(Color.control(active: hasUnread))
        }
        .accessibilityLabel("全部标为已读").accessibilityIdentifier("reader.markAll")
        .disabled(!hasUnread)
    }

    // 固定缩略图列宽，让无图文章和图片加载前后的标题保持对齐。
    private func articleRow(_ article: ReaderArticle, feed: ReaderFeed?) -> some View {
        let source = feed?.title ?? article.feedURL.host ?? ""
        return Button { selected = article } label: {
            HStack(alignment: .top, spacing: 8) {
                TimelineCover(dot: article.isRead ? nil : "未读", starred: article.isStarred) {
                    ReaderThumbnail(article: article, source: source, iconURL: feed?.iconURL)
                }
                TimelineText(title: article.title) {
                    HStack {
                        Text(source.displayText).lineLimit(1)
                        Spacer()
                        if let date = article.date {
                            if Calendar.current.isDateInToday(date) { Text(date, style: .time) }
                            else { Text(date, style: .date) }
                        }
                    }.font(.footnote).foregroundStyle(.secondary).lineLimit(1)
                }
            }.multilineTextAlignment(.leading).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(article.title)，\(source)")
        .accessibilityValue((article.isRead ? "已读" : "未读") + (article.isStarred ? "，已加星标" : ""))
        .contextMenu {
            readButton(article)
            starButton(article)
            if let feed {
                Divider()
                let author = feed.timelineAuthor(for: article)
                Button { selectedSource = (feed.url, author) } label: {
                    Label("查看全部", systemImage: "list.bullet")
                }.accessibilityIdentifier("reader.viewAll")
                MarkFeedReadButtons(store: store, feed: feed, author: author)
            }
        }
        .swipeActions(edge: .leading) { starButton(article).tint(.yellow) }
        .swipeActions(edge: .trailing) { readButton(article).tint(.podcast) }
    }

    private func readButton(_ article: ReaderArticle) -> some View {
        Button { store.toggleRead(article) } label: {
            Label(article.isRead ? "标为未读" : "标为已读", systemImage: article.isRead ? "circle.fill" : "checkmark.circle")
        }
    }

    private func starButton(_ article: ReaderArticle) -> some View {
        Button { store.toggleStar(article) } label: {
            Label(article.isStarred ? "取消星标" : "加星标", systemImage: article.isStarred ? "star.slash" : "star")
        }
    }
}

// Adapted from NetNewsWire Shared/UnreadCountDisplay.swift (08d32edc), Brent Simmons.
// See NetNewsWire-LICENSE.txt. The dot uses a SwiftUI shape, as in the iOS sidebar.
private enum UnreadCountDisplay: Int {
    case count = 0
    case dot = 1
    case hidden = 2

    func text(for unreadCount: Int) -> String? {
        guard unreadCount > 0, self == .count else { return nil }
        return unreadCount.formatted()
    }

    func showsDot(for unreadCount: Int) -> Bool {
        self == .dot && unreadCount > 0
    }

    func accessibilityText(for unreadCount: Int) -> String? {
        guard unreadCount > 0 else { return nil }
        switch self {
        case .count: return "\(unreadCount) 篇未读"
        case .dot: return "未读"
        case .hidden: return nil
        }
    }
}

private struct UnreadBadge: View {
    let count: Int
    @AppStorage("reader.unreadCount") private var display = UnreadCountDisplay.count

    var body: some View {
        Group {
            if display.showsDot(for: count) {
                Circle().frame(width: 10, height: 10)
            } else if let text = display.text(for: count) {
                Text(text).monospacedDigit()
            }
        }.foregroundStyle(.secondary)
            .accessibilityLabel(display.accessibilityText(for: count) ?? "")
    }
}

private struct ReaderThumbnail: View {
    let article: ReaderArticle
    let source: String
    let iconURL: URL?
    @State private var loaded: (key: String, image: UIImage)?

    var body: some View {
        let cover = article.thumbnail.map { ReaderImage(url: $0, articleID: article.id) }
        let site = iconURL ?? ReaderSource.siteIcon(nil, homepage: article.link?.absoluteString)
        let icon = site.map { ReaderImage(url: $0) }
        ZStack {
            if let cover, let image = current(cover) {
                Image(uiImage: image).resizable().scaledToFill()
            } else if let icon, let image = current(icon) {
                Color(uiColor: .secondarySystemBackground)
                Image(uiImage: image).resizable().scaledToFit().padding(10)
            } else {
                SourceArtwork(title: source.displayText, seed: source)
            }
            if article.hasVideo == true {
                Image(systemName: "play.circle.fill").font(.title)
                    .foregroundColor(.white).shadow(radius: 3)
            }
        }
        .frame(width: TimelineLayout.thumbnailSize, height: TimelineLayout.thumbnailSize)
        .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
        .accessibilityHidden(true)
        .task(id: [cover, icon]) {
            if let cover, let image = await cover.load(html: article.html), !Task.isCancelled {
                loaded = (cover.key, image)
            } else if !Task.isCancelled, let icon, let image = await icon.load(), !Task.isCancelled {
                loaded = (icon.key, image)
            }
        }
    }

    private func current(_ item: ReaderImage) -> UIImage? {
        loaded?.key == item.key ? loaded?.image : item.cached
    }
}

// 选图结果按文章保存，避免不同文章用同一张装饰图开头时串图。站点图标按 URL 共享。
private struct ReaderImage: Hashable {
    let url: URL
    var articleID: String?
    var key: String { "reader:" + (articleID ?? "icon") + "\n" + url.absoluteString }
    var cached: UIImage? { Self.images.object(forKey: key as NSString) }

    private static let images: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.totalCostLimit = 24 * 1024 * 1024
        cache.countLimit = 240
        return cache
    }()
    private static let misses: NSCache<NSString, NSDate> = {
        let cache = NSCache<NSString, NSDate>()
        cache.countLimit = 256
        return cache
    }()
    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        return URLSession(configuration: config)
    }()
    @MainActor private static var loading: [String: Task<UIImage?, Never>] = [:]

    @MainActor func load(html: String? = nil) async -> UIImage? {
        if let cached { return cached }
        let id = key
        if let retry = Self.misses.object(forKey: id as NSString), retry.timeIntervalSinceNow > 0 { return nil }
        if let task = Self.loading[id] { return await task.value }
        let task = Task.detached(priority: .utility) { await fetch(html: html) }
        Self.loading[id] = task
        defer { Self.loading[id] = nil }
        return await task.value
    }

    private func fetch(html: String?) async -> UIImage? {
        let id = key
        if let data = await CoverDiskCache.shared.data(for: id),
           let image = UIImage(data: data)?.preparingForDisplay() {
            remember(image)
            return image
        }
        let candidates = ReaderBody.coverCandidates(preferred: url, html: html)
        for candidate in candidates {
            guard !Task.isCancelled else { return nil }
            guard let (image, cacheable) = await download(candidate) else { continue }
            if cacheable {
                remember(image)
                // 只存缩略图，不在沙盒里重复保存原始大图。
                if let data = image.pngData() { await CoverDiskCache.shared.store(data, for: id) }
            }
            return image
        }
        Self.misses.setObject(NSDate(timeIntervalSinceNow: 60), forKey: id as NSString)
        return nil
    }

    private func remember(_ image: UIImage) {
        guard let pixels = image.cgImage else { return }
        Self.images.setObject(image, forKey: key as NSString, cost: pixels.bytesPerRow * pixels.height)
    }

    private func download(_ url: URL) async -> (UIImage, Bool)? {
        guard ReaderSource.webURL(url.absoluteString) != nil else { return nil }
        let request = URLRequest(url: url, timeoutInterval: 15)
        guard let (file, response) = try? await Self.session.download(for: request) else { return nil }
        defer { try? FileManager.default.removeItem(at: file) }
        guard !Task.isCancelled, let http = response as? HTTPURLResponse, http.statusCode == 200,
              let src = CGImageSourceCreateWithURL(file as CFURL, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Double,
              let height = properties[kCGImagePropertyPixelHeight] as? Double else { return nil }
        if articleID != nil {
            guard ReaderBody.isCoverSize(width: width, height: height) else { return nil }
        } else if min(width, height) < 16 || max(width, height) > 3 * min(width, height) { return nil }
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                       kCGImageSourceCreateThumbnailWithTransform: true,
                                       kCGImageSourceShouldCacheImmediately: true,
                                       kCGImageSourceThumbnailMaxPixelSize: 240]
        guard let pixels = CGImageSourceCreateThumbnailAtIndex(src, 0, options as CFDictionary) else { return nil }
        let cacheable = http.value(forHTTPHeaderField: "Cache-Control")?.lowercased().contains("no-store") != true
        return (UIImage(cgImage: pixels), cacheable)
    }
}
