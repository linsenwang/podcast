import SwiftUI
import LocalAuthentication
import UniformTypeIdentifiers

@MainActor
final class SMBAccess: ObservableObject {
    enum State: Equatable { case locked, checking, unlocked, denied(String) }
    @Published private(set) var state = State.locked
    private var context: LAContext?

    func update(selected: Bool, phase: ScenePhase) {
        // 系统验证弹窗本身也会让场景暂时 inactive。
        if !selected || phase == .background {
            context?.invalidate()
            context = nil
            state = .locked
        } else if phase == .active, state == .locked {
            unlock()
        }
    }

    func unlock() {
        guard state != .checking, state != .unlocked else { return }
        let attempt = LAContext()
        attempt.localizedFallbackTitle = ""
        context = attempt
        state = .checking
        #if DEBUG && targetEnvironment(simulator)
        // 界面测试只模拟首次验证成功，重新进入时走系统验证。
        if simulateFirstSuccess {
            simulateFirstSuccess = false
            finish(attempt, success: true, error: nil)
            return
        }
        #endif
        let policy = LAPolicy.deviceOwnerAuthenticationWithBiometrics
        var error: NSError?
        guard attempt.canEvaluatePolicy(policy, error: &error) else {
            finish(attempt, success: false, error: error)
            return
        }
        Task { [weak self] in
            do {
                let success = try await attempt.evaluatePolicy(policy, localizedReason: "解锁「文件」以访问共享文件和已保存的连接")
                self?.finish(attempt, success: success, error: nil)
            } catch {
                self?.finish(attempt, success: false, error: error)
            }
        }
    }

    #if DEBUG && targetEnvironment(simulator)
    private var simulateFirstSuccess = ProcessInfo.processInfo.environment["PODCAST_TEST_SMB_AUTH"] == "once"
    #endif

    private func finish(_ attempt: LAContext, success: Bool, error: Error?) {
        // 离开标签后，旧请求即使返回成功也不能解锁新的浏览会话。
        guard context === attempt else { return }
        context = nil
        if success { state = .unlocked; return }
        switch (error as? LAError)?.code {
        case .biometryNotEnrolled, .passcodeNotSet:
            state = .denied("请先在系统设置中录入指纹或面容。")
        case .biometryNotAvailable:
            state = .denied("生物识别不可用，请检查系统设置和应用权限。")
        case .biometryLockout:
            state = .denied("生物识别已锁定，请用密码解锁设备后重试。")
        case .userCancel, .systemCancel, .appCancel:
            state = .denied("需要验证身份才能查看文件。")
        default:
            state = .denied("验证未通过，请重试。")
        }
    }
}

struct SMBLockView: View {
    @ObservedObject var access: SMBAccess

    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: "lock.fill").font(.largeTitle).foregroundColor(.podcast)
                .accessibilityHidden(true)
            Text("文件已锁定").font(.title2.bold())
            if case .denied(let message) = access.state {
                Text(message).foregroundColor(.secondary).multilineTextAlignment(.center)
                Button("重新验证") { access.unlock() }
                    .buttonStyle(.borderedProminent).accessibilityIdentifier("smb.unlock")
            } else {
                ProgressView("正在验证…")
            }
        }
        .padding(32)
    }
}

// 在窗口上覆盖模糊快照，连同弹窗和全屏预览一起遮挡。后台销毁导航栈时保留这层快照。
struct SMBPrivacyCover: ViewModifier {
    let enabled: Bool
    @State private var cover: UIView?

    func body(content: Content) -> some View {
        content
            .onReceive(NotificationCenter.default.publisher(for: UIScene.willDeactivateNotification)) { note in
                guard enabled, cover == nil, let scene = note.object as? UIWindowScene,
                      let window = scene.keyWindow else { return }
                let shield = UIView(frame: window.bounds)
                shield.autoresizingMask = [.flexibleWidth, .flexibleHeight]
                shield.backgroundColor = .systemBackground
                shield.accessibilityElementsHidden = true
                if let snapshot = window.snapshotView(afterScreenUpdates: false) {
                    snapshot.frame = shield.bounds
                    snapshot.autoresizingMask = shield.autoresizingMask
                    shield.addSubview(snapshot)
                }
                let blur = UIVisualEffectView(effect: UIBlurEffect(style: .systemThickMaterial))
                blur.frame = shield.bounds
                blur.autoresizingMask = shield.autoresizingMask
                shield.addSubview(blur)
                window.addSubview(shield)
                cover = shield
            }
            .onReceive(NotificationCenter.default.publisher(for: UIScene.didActivateNotification)) { _ in
                cover?.removeFromSuperview()
                cover = nil
            }
    }
}

private struct SMBEditor: Identifiable {
    let id = UUID()
    var original: SMBLogin?
}

struct SMBFilesView: View {
    @State private var saved: [SMBLogin] = []
    @State private var editor: SMBEditor?
    @State private var removing: SMBLogin?
    @State private var connecting: String?
    @State private var picking = false
    @State private var opened = false
    @State private var folder: SMBFolder?
    @State private var items: [SMBEntry]?
    @State private var failure: String?

    var body: some View {
        List {
            if !saved.isEmpty {
                Section("已保存的连接") {
                    ForEach(saved) { login in
                        Button { reconnect(login) } label: {
                            HStack(spacing: 14) {
                                Image(systemName: "desktopcomputer").font(.title2).foregroundColor(.podcast)
                                    .frame(width: 44, height: 44)
                                    .background(Color.podcast.opacity(0.1), in: RoundedRectangle(cornerRadius: 11))
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(login.title).font(.headline).lineLimit(1)
                                    Text((login.guest ? "访客" : login.user) + " · " + login.host)
                                        .font(.subheadline).foregroundColor(.secondary).lineLimit(1)
                                }
                                Spacer()
                                if connecting == login.id { ProgressView() }
                                else { Image(systemName: "chevron.right").font(.footnote).foregroundColor(.secondary) }
                            }.contentShape(Rectangle()).padding(.vertical, 4)
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("smb.saved." + login.title)
                        .contextMenu {
                            Button { editor = SMBEditor(original: login) } label: {
                                Label("编辑连接", systemImage: "pencil")
                            }
                            Button(role: .destructive) { removing = login } label: {
                                Label("忘记连接", systemImage: "trash")
                            }
                        }
                    }
                }
            }
            Section {
                if saved.isEmpty {
                    Button { editor = SMBEditor() } label: {
                        Label("添加连接", systemImage: "plus.circle")
                    }
                }
                Button { picking = true } label: {
                    Label("选取文件夹", systemImage: "folder.badge.plus")
                }
            } footer: {
                Text(saved.isEmpty ? "添加 Mac 的 SMB 共享，或从系统「文件」选取一个文件夹。" : "轻点连接即可浏览，长按可管理连接。")
            }
        }
        .disabled(connecting != nil)
        .navigationTitle("文件")
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                Button { editor = SMBEditor() } label: { Image(systemName: "plus") }
                    .accessibilityLabel("添加连接").accessibilityIdentifier("smb.add")
                    .disabled(connecting != nil)
            }
        }
        .onAppear {
            #if DEBUG && targetEnvironment(simulator)
            if ProcessInfo.processInfo.environment["PODCAST_TEST_SMB_DIRECTORY"] == "1" {
                // 以普通文本文件测试长目录滚动，无需加载远程缩略图。
                folder = try? SMBLogin(host: "127.0.0.1", share: "测试目录", guest: true).connect(cache: false)
                items = (1...180).map { SMBEntry(name: "记录\($0).txt", path: "/\($0).txt", directory: false) }
                opened = true
                return
            }
            #endif
            do { saved = try SMBLogin.saved() }
            catch { failure = error.localizedDescription }
        }
        .sheet(item: $editor, onDismiss: { if folder != nil { opened = true } }) { request in
            SMBLoginForm(original: request.original, saved: saved) { root, contents, logins in
                folder = root
                items = contents
                saved = logins
                editor = nil
            }
        }
        .alert("忘记连接？", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
               presenting: removing) { login in
            Button("取消", role: .cancel) {}
            Button("忘记连接", role: .destructive) {
                do {
                    let remaining = saved.filter { $0.id != login.id }
                    try SMBLogin.save(remaining)
                    saved = remaining
                    Task { await SMBThumbnails.shared.clear(login.id) }
                } catch { failure = error.localizedDescription }
            }
        } message: { login in
            Text("将移除「\(login.title)」的登录信息和缩略图缓存。Mac 上的文件会保留。")
        }
        .alert("无法打开", isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })) {
            Button("好", role: .cancel) {}
        } message: { Text(failure ?? "") }
        .fileImporter(isPresented: $picking, allowedContentTypes: [.folder]) { result in
            do {
                let url = try result.get()
                let source = try PickedFolder(url)
                folder = SMBFolder(source: .picked(source), identity: url.absoluteString,
                                   cache: false, share: url.lastPathComponent, path: "/")
                items = nil
                opened = true
            } catch { failure = error.localizedDescription }
        }
        .background {
            NavigationLink(isActive: $opened) {
                if let folder { SMBDirectory(folder: folder, initial: items) }
            } label: { EmptyView() }
        }
        .onChange(of: opened) { active in
            if !active { folder = nil; items = nil }
        }
    }

    private func reconnect(_ login: SMBLogin) {
        guard connecting == nil else { return }
        connecting = login.id
        Task {
            defer { connecting = nil }
            do {
                let root = try login.connect(cache: true)
                items = try await root.list()
                folder = root
                opened = true
            } catch { failure = SMBLogin.message(error) }
        }
    }
}

private struct SMBLoginForm: View {
    let original: SMBLogin?
    let saved: [SMBLogin]
    let onSuccess: (SMBFolder, [SMBEntry], [SMBLogin]) -> Void
    @State private var login: SMBLogin
    @State private var remember = true
    @State private var connecting = false
    @State private var failure: String?
    @Environment(\.dismiss) private var dismiss

    init(original: SMBLogin?, saved: [SMBLogin], onSuccess: @escaping (SMBFolder, [SMBEntry], [SMBLogin]) -> Void) {
        self.original = original
        self.saved = saved
        self.onSuccess = onSuccess
        _login = State(initialValue: original ?? SMBLogin())
    }

    private var shares: [String] {
        var names = Set(saved.filter { $0.host.caseInsensitiveCompare(login.host) == .orderedSame }.map(\.share))
        if login.host == SMBLogin.mac { names.formUnion(SMBLogin.shares) }
        names.remove("")
        return names.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    var body: some View {
        NavigationView {
            fields.navigationTitle(original == nil ? "添加连接" : "编辑连接")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() }.disabled(connecting) }
                }
        }
        .navigationViewStyle(.stack)
        .interactiveDismissDisabled(connecting)
        .alert("连接失败", isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })) {
            Button("好", role: .cancel) {}
        } message: { Text(failure ?? "") }
    }

    private var fields: some View {
        Form {
            Section {
                HStack(spacing: 14) {
                    Image(systemName: "desktopcomputer").font(.title).foregroundColor(.podcast)
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Mac 文件共享").font(.headline)
                        Text("SMB · 只读浏览").font(.subheadline).foregroundColor(.secondary)
                    }
                }.padding(.vertical, 5)
                TextField("主机名或 IP 地址", text: resetPassword(\.host))
                    .keyboardType(.URL).accessibilityIdentifier("smb.host")
                HStack {
                    TextField("共享名（可留空）", text: $login.share)
                        .accessibilityIdentifier("smb.share")
                    Menu {
                        ForEach(shares, id: \.self) { name in
                            Button(name) { login.share = name }
                        }
                        Button("列出所有共享") { login.share = "" }
                    } label: {
                        Image(systemName: "chevron.down.circle").font(.title3)
                    }.accessibilityLabel("选择共享")
                }
            } footer: {
                Text("和 Mac 连接同一局域网。找不到主机时，可改填 Mac 的局域网 IP。")
            }
            Section {
                Toggle("以访客身份连接", isOn: $login.guest)
                if !login.guest {
                    TextField("Mac 用户名", text: resetPassword(\.user)).textContentType(.username)
                    SecureField("Mac 登录密码", text: $login.password).textContentType(.password)
                        .submitLabel(.go).onSubmit { connect() }
                }
                if original == nil { Toggle("记住连接", isOn: $remember) }
            } footer: {
                Text(remember ? "连接成功后，凭证会存入本机钥匙串，缩略图会缓存在本机。" : "仅连接一次，不保存这次的凭证和缩略图。")
            }
            Section {
                Button(action: connect) {
                    HStack {
                        Spacer()
                        if connecting { ProgressView().padding(.trailing, 4) }
                        Text(connecting ? "正在连接…" : "连接").font(.headline)
                        Spacer()
                    }
                }
                .disabled(login.host.isEmpty || (!login.guest && login.user.isEmpty))
                .accessibilityIdentifier("smb.connect")
            }
        }
        .textInputAutocapitalization(.never).disableAutocorrection(true)
        .disabled(connecting)
    }

    private func resetPassword(_ field: WritableKeyPath<SMBLogin, String>) -> Binding<String> {
        Binding(get: { login[keyPath: field] }, set: {
            if login[keyPath: field] != $0 { login.password = "" }
            login[keyPath: field] = $0
        })
    }

    private func connect() {
        guard !connecting, !login.host.isEmpty, login.guest || !login.user.isEmpty else { return }
        guard login.guest || !login.password.isEmpty else {
            failure = "请输入 Mac 登录密码，或选择访客身份。"
            return
        }
        connecting = true
        if login.guest { login.password = "" }
        let current = login
        Task {
            defer { connecting = false }
            do {
                let root = try current.connect(cache: remember)
                let contents = try await root.list()
                var list = try SMBLogin.saved()
                if remember {
                    list.removeAll { $0.id == original?.id || $0.id == current.id }
                    list.insert(current, at: 0)
                    try SMBLogin.save(list)
                    if let original, original.id != current.id { await SMBThumbnails.shared.clear(original.id) }
                }
                onSuccess(root, contents, list)
            } catch { failure = SMBLogin.message(error) }
        }
    }
}

// 排序和筛选只在目录或查询条件变化时执行。预览、旋转和切换布局直接复用结果。
private struct SMBListing {
    struct Query: Equatable {
        let revision: Int
        let newest: Bool
        let showAll: Bool
        let search: String
    }

    let query: Query
    let ordered: [SMBEntry]
    let visible: [SMBEntry]

    static func prepare(_ entries: [SMBEntry], for query: Query, previous: Self?) async -> Self? {
        guard !Task.isCancelled else { return nil }
        let ordered: [SMBEntry]
        if let previous, previous.query.revision == query.revision, previous.query.newest == query.newest {
            ordered = previous.ordered
        } else {
            ordered = entries.sorted {
                if $0.directory != $1.directory { return $0.directory }
                if query.newest { return SMBEntry.newestFirst($0, $1) }
                return $0.name.localizedStandardCompare($1.name) == .orderedAscending
            }
        }
        guard !Task.isCancelled else { return nil }
        let visible = ordered.filter {
            (query.showAll || $0.visibleByDefault) &&
                (query.search.isEmpty || $0.name.localizedCaseInsensitiveContains(query.search))
        }
        return Self(query: query, ordered: ordered, visible: visible)
    }
}

// 以固定步长读取原数组，避免重绘时为每一列再分配一份数组。
private struct SMBColumn: RandomAccessCollection {
    struct Cell: Identifiable {
        let index: Int
        let item: SMBEntry
        var id: String { item.id }
    }

    let items: [SMBEntry]
    let column: Int
    let columns: Int
    var startIndex: Int { 0 }
    var endIndex: Int { (items.count + columns - 1 - column) / columns }
    subscript(row: Int) -> Cell {
        let index = column + row * columns
        return Cell(index: index, item: items[index])
    }
}

// 在滚动内容中取得目录自己的 UIScrollView，拖动条则固定在可视区域右侧，
// 避免与目录的下拉刷新、文件点击以及底部计数争抢手势。
private struct DirectoryScrollTarget: UIViewRepresentable {
    final class Probe: UIView {
        var scroll: UIScrollView? {
            var ancestor = superview
            while let view = ancestor {
                if let scroll = view as? UIScrollView { return scroll }
                ancestor = view.superview
            }
            return nil
        }
    }

    let probe: Probe
    func makeUIView(context: Context) -> Probe { probe }
    func updateUIView(_ view: Probe, context: Context) {}
}

private struct DirectoryScrollHandle: View {
    let probe: DirectoryScrollTarget.Probe
    @GestureState private var grip: CGFloat?

    var body: some View {
        GeometryReader { geometry in
            Color.clear.contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 0)
                    .updating($grip) { value, grip, _ in
                        guard let scroll = probe.scroll else { return }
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
                        // 原比例网格的高度会随缩略图加载改变，用当前内容高度换算。
                        let fraction = min(1, max(0, (value.location.y - (grip ?? 0)) / travel))
                        scroll.contentOffset.y = fraction * range - insets.top
                        scroll.flashScrollIndicators()
                    })
        }
        .frame(width: 14)
        .accessibilityHidden(true)
    }
}

private struct SMBDirectory: View {
    let folder: SMBFolder
    @State private var entries: [SMBEntry]?
    @State private var listing: SMBListing?
    @State private var scrollProbe = DirectoryScrollTarget.Probe()
    @State private var errorText: String?
    @State private var search = ""
    @State private var selected: SMBEntry?
    @State private var refresh = 0
    @AppStorage("smb.grid") private var grid = true
    @AppStorage("smb.columns") private var columns = 3
    @AppStorage("smb.square") private var square = false
    @AppStorage("smb.showAll") private var showAll = false
    @AppStorage("smb.newestFirst") private var newest = true

    init(folder: SMBFolder, initial: [SMBEntry]? = nil) {
        self.folder = folder
        _entries = State(initialValue: initial)
    }

    var body: some View {
        let query = SMBListing.Query(revision: refresh, newest: newest, showAll: showAll, search: search)
        let visible = listing?.visible ?? []
        let count = grid ? min(6, max(1, columns)) : 1
        let gap: CGFloat = count >= 5 ? 5 : 10
        let column = GridItem(.flexible(minimum: 1), spacing: gap, alignment: .top)
        ScrollView {
            if let errorText {
                VStack(spacing: 12) {
                    Text(errorText).foregroundColor(.secondary)
                    Button("重试") { Task { await reload() } }
                }.padding()
            } else if listing == nil {
                ProgressView("正在读取…").padding(.top, 90)
            } else if visible.isEmpty {
                VStack(spacing: 12) {
                    Image(systemName: search.isEmpty ? "folder" : "magnifyingglass").font(.largeTitle)
                    if !showAll && entries?.isEmpty == false && search.isEmpty {
                        Text("没有图片、视频或 PDF")
                        Button("显示所有文件") { showAll = true }.foregroundColor(.podcast)
                    } else {
                        Text(search.isEmpty ? "文件夹为空" : "没有匹配的文件")
                    }
                }.foregroundColor(.secondary).padding(.top, 90)
            } else {
                Group {
                    if grid && !square && count > 1 {
                        // 每列单独排版。固定分列，避免异步取图使已显示的项目来回换列。
                        HStack(alignment: .top, spacing: gap) {
                            ForEach(0..<count, id: \.self) { index in
                                LazyVStack(spacing: gap + 6) {
                                    ForEach(SMBColumn(items: visible, column: index, columns: count)) { position in
                                        cell(position, columns: count)
                                    }
                                }.frame(maxWidth: .infinity)
                            }
                        }
                    } else {
                        LazyVGrid(columns: Array(repeating: column, count: count), spacing: grid ? gap + 6 : 10) {
                            ForEach(SMBColumn(items: visible, column: 0, columns: 1)) { position in
                                cell(position, columns: count)
                            }
                        }
                    }
                }.buttonStyle(.plain).padding(.horizontal, 14).padding(.vertical, 10)
                    .background { DirectoryScrollTarget(probe: scrollProbe).allowsHitTesting(false) }
                Text("\(visible.count) 项").font(.footnote).foregroundColor(.secondary).padding(.vertical)
            }
        }
        .frame(maxWidth: .infinity)
        .overlay(alignment: .trailing) {
            if !visible.isEmpty, errorText == nil { DirectoryScrollHandle(probe: scrollProbe) }
        }
        .navigationTitle(folder.title).navigationBarTitleDisplayMode(.inline)
        .searchable(text: $search, prompt: "搜索当前文件夹")
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                Menu {
                    Picker("显示", selection: $grid) {
                        Label("网格", systemImage: "square.grid.2x2").tag(true)
                        Label("列表", systemImage: "list.bullet").tag(false)
                    }
                    Picker("缩略图", selection: $square) {
                        Label("原比例", systemImage: "rectangle").tag(false)
                        Label("方形", systemImage: "square").tag(true)
                    }
                    if grid {
                        Menu {
                            Picker("列数", selection: $columns) {
                                ForEach(1...6, id: \.self) { n in Text("\(n) 列").tag(n) }
                            }
                        } label: { Label("列数 · \(count) 列", systemImage: "rectangle.split.3x1") }
                    }
                    Toggle("显示所有文件", isOn: $showAll)
                    Picker("排序", selection: $newest) {
                        Text("最新修改优先").tag(true)
                        Text("按名称").tag(false)
                    }
                    Button { Task { await reload(refreshCovers: true) } } label: { Label("刷新", systemImage: "arrow.clockwise") }
                } label: { Image(systemName: "ellipsis.circle") }
                .accessibilityLabel("显示与排序")
            }
        }
        .task { if entries == nil { await reload() } }
        .task(id: query) {
            guard let entries, listing?.query != query else { return }
            if let next = await SMBListing.prepare(entries, for: query, previous: listing), !Task.isCancelled {
                listing = next
            }
        }
        .refreshable { await reload() }
        .fullScreenCover(item: $selected) { item in
            SMBPreview(folder: folder, item: item, visible: visible)
        }
    }

    private struct PrefetchID: Equatable {
        let query: SMBListing.Query?
        let index: Int
        let columns: Int
        let rows: Int
    }

    private func cell(_ position: SMBColumn.Cell, columns: Int) -> some View {
        let item = position.item
        let id = PrefetchID(query: listing?.query, index: position.index, columns: columns, rows: grid ? 4 : 10)
        return Group {
            if item.directory {
                NavigationLink {
                    SMBDirectory(folder: folder.child(item))
                } label: { tile(item) }
            } else {
                Button { selected = item } label: { tile(item) }
            }
        }
        .task(id: id, priority: .utility) { [listing] in
            // 快速滑过的格子不触发预取。按各列自己的进度向下读，兼容原比例瀑布流。
            try? await Task.sleep(nanoseconds: 80_000_000)
            guard !Task.isCancelled, let listing else { return }
            await SMBThumbnails.shared.prefetch(folder, in: listing.visible, after: id.index,
                                                columns: id.columns, rows: id.rows)
        }
    }

    private func tile(_ item: SMBEntry) -> some View {
        SMBTile(folder: folder, item: item, key: folder.thumbnailKey(item), grid: grid, square: square,
                columns: columns, refresh: listing?.query.revision ?? refresh)
    }

    private func reload(refreshCovers: Bool = false) async {
        errorText = nil
        do {
            let contents = try await folder.list()
            if refreshCovers { await SMBThumbnails.shared.refreshCovers(folder, contents) }
            if !Task.isCancelled { entries = contents; refresh += 1 }
        } catch {
            if !Task.isCancelled { errorText = error.localizedDescription }
        }
    }
}

private struct SMBTile: View {
    let folder: SMBFolder
    let item: SMBEntry
    let key: String
    let grid: Bool
    let square: Bool
    let columns: Int
    let refresh: Int
    @State private var loaded: SMBThumbnail?
    @State private var lastRatio: CGFloat = 1

    private func ratio(_ thumbnail: UIImage?) -> CGFloat {
        guard !square else { return 1 }
        let natural = thumbnail.map { $0.size.width / max($0.size.height, 1) } ?? lastRatio
        // 超长图居中裁切，网格高度最多为列宽的 1.5 倍。大图预览仍保留完整内容。
        return grid ? max(2.0 / 3.0, natural) : natural
    }

    var body: some View {
        let thumbnail = loaded?.key == key ? loaded?.image : folder.thumbnails.get(key)?.image
        let aspect = ratio(thumbnail)
        Group {
            if grid {
                VStack(spacing: 6) {
                    artwork(thumbnail).aspectRatio(aspect, contentMode: .fit)
                    Text(item.name).font(.caption).lineLimit(1).truncationMode(.middle)
                }
            } else {
                HStack(spacing: 12) {
                    artwork(thumbnail).aspectRatio(aspect, contentMode: .fit).frame(width: 54, height: 54)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(item.name).lineLimit(1).truncationMode(.middle)
                        HStack {
                            if !item.directory { Text(fileSize(item.size)) }
                            if let date = item.modified { Text(date, style: .date) }
                        }.font(.caption).foregroundColor(.secondary)
                    }
                    Spacer()
                    if item.directory { Image(systemName: "chevron.right").foregroundColor(.secondary) }
                }
            }
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(item.name)
        .accessibilityValue(thumbnail == nil ? "" : "已加载缩略图")
        .task(id: key + "/\(refresh)") {
            guard item.visibleByDefault else { return }
            if let hit = folder.thumbnails.get(key) {
                loaded = hit
            } else {
                let value = await SMBThumbnails.shared.image(folder, item, key: key)
                if !Task.isCancelled { loaded = value }
            }
        }
        .onDisappear {
            // 保留布局比例即可，不让离屏的 SwiftUI 状态长期持有位图。
            if let image = loaded?.image, image.size.height > 0 {
                lastRatio = image.size.width / image.size.height
            }
            loaded = nil
        }
    }

    private func artwork(_ thumbnail: UIImage?) -> some View {
        let shape = RoundedRectangle(cornerRadius: grid && columns < 5 ? 10 : 6, style: .continuous)
        return Color(uiColor: .secondarySystemBackground)
            .overlay {
                if let thumbnail {
                    Image(uiImage: thumbnail).resizable().scaledToFill()
                } else {
                    Image(systemName: item.symbol).font(.system(size: grid && columns < 5 ? 40 : 25))
                        .foregroundColor(item.directory ? .podcast : .secondary)
                }
            }
            .clipShape(shape)
            .overlay {
                if item.ext == "pdf", thumbnail != nil {
                    shape.strokeBorder(.primary.opacity(0.14), lineWidth: 0.5)
                }
            }
            .overlay(alignment: .bottomTrailing) {
                if item.directory && thumbnail != nil {
                    Image(systemName: "folder.fill").font(.caption.bold()).foregroundColor(.white)
                        .padding(4).background(.black.opacity(0.58), in: RoundedRectangle(cornerRadius: 5))
                        .padding(4).accessibilityLabel("文件夹封面")
                } else if item.movie {
                    Image(systemName: "play.circle.fill").foregroundColor(.white)
                        .background(Circle().fill(.black.opacity(0.4))).padding(5)
                } else if item.ext == "pdf", thumbnail != nil {
                    Text("PDF").font(.system(size: grid ? 10 : 8, weight: .bold))
                        .foregroundColor(.white).padding(.horizontal, 4).padding(.vertical, 2)
                        .background(.black.opacity(0.64), in: RoundedRectangle(cornerRadius: 4))
                        .padding(4).accessibilityHidden(true)
                }
            }
    }
}
