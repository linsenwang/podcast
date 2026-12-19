import SwiftUI
import AVKit

func clockText(_ value: Double) -> String {
    let n = Int(max(0, value))
    let prefix = n >= 3600 ? "\(n / 3600):" : ""
    return prefix + String(format: n >= 3600 ? "%02d:%02d" : "%d:%02d", n / 60 % 60, n % 60)
}

private func rateText(_ speed: Double) -> String {
    String(format: "%g×", speed)
}

private extension PlaybackSnapshot {
    var toggleLabel: String { playing ? "暂停" : error == nil ? "播放" : "重试播放" }
    var toggleIcon: String { playing ? "pause.fill" : error == nil ? "play.fill" : "arrow.clockwise" }
}

struct PlaybackIndicator: View {
    @EnvironmentObject private var now: NowPlaying

    var body: some View {
        Image(systemName: now.state.playing ? "play.fill" : "pause.fill")
            .foregroundStyle(Color.podcast)
            .accessibilityLabel(now.state.playing ? "正在播放" : "已暂停")
    }
}

struct MiniPlayer: View {
    static let height: CGFloat = 56
    static let bottomSpacing: CGFloat = 4

    @EnvironmentObject private var library: Library
    @EnvironmentObject private var now: NowPlaying
    let episode: Episode?
    let expand: (CGRect) -> Void
    @State private var artworkFrame = CGRect.zero

    var body: some View {
        if let episode {
            let state = now.state
            HStack(spacing: 0) {
                Button { expand(artworkFrame) } label: {
                    HStack(spacing: 10) {
                        PlayerArtwork(episode: episode, radius: 6)
                            .frame(width: 40, height: 40)
                            .overlay {
                                if state.buffering {
                                    ProgressView().tint(.white)
                                        .frame(width: 40, height: 40)
                                        .background(.black.opacity(0.35), in: RoundedRectangle(cornerRadius: 6))
                                }
                            }
                            .background {
                                GeometryReader { geo in
                                    let frame = geo.frame(in: .global)
                                    Color.clear.onAppear { artworkFrame = frame }
                                        .onChange(of: frame) { artworkFrame = $0 }
                                }
                            }
                        Text(episode.title.displayText)
                            .font(.system(size: 16, weight: .medium))
                            .lineLimit(1)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(height: 44)
                    .padding(.trailing, 6)
                    .contentShape(Rectangle())
                }
                .accessibilityLabel("展开播放器，\(episode.title.displayText)")
                .accessibilityValue(state.error ?? (state.buffering ? "正在缓冲" : clockText(state.position)))
                Button(action: library.toggle) {
                    Image(systemName: state.toggleIcon).frame(width: 44, height: 44)
                }.accessibilityLabel(state.toggleLabel)
                Button(action: library.skipToNext) {
                    Image(systemName: "forward.fill").frame(width: 52, height: 44)
                }
                .accessibilityLabel("下一集")
                .accessibilityValue(library.upcoming.first?.title.displayText ?? "队列已空")
                .disabled(library.upcoming.isEmpty)
            }
            .font(.system(size: 22))
            .buttonStyle(.plain)
            .padding(.horizontal, 8)
            .frame(height: Self.height)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .shadow(color: .black.opacity(0.14), radius: 12, y: 4)
        }
    }
}

private struct AirPlay: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        let view = AVRoutePickerView()
        view.tintColor = .white.withAlphaComponent(0.68)
        view.activeTintColor = .white
        return view
    }
    func updateUIView(_ uiView: AVRoutePickerView, context: Context) {}
}

private struct SpeedPicker: View {
    @EnvironmentObject private var library: Library

    var body: some View {
        let playback = library.history.playback
        let choices = playback.speeds ?? Speeds.standard.speeds ?? []
        Picker("播放倍速", selection: Binding(get: { playback.speed }, set: { library.speed($0) })) {
            if !choices.contains(playback.speed) {
                Text(rateText(playback.speed)).tag(playback.speed)
            }
            ForEach(choices, id: \.self) { speed in
                Text(rateText(speed)).tag(speed)
            }
        }
    }
}

private struct PlayerArtwork: View {
    let episode: Episode
    let radius: CGFloat
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let key = episode.artwork?.absoluteString ?? episode.feed
        ZStack {
            Cover(episode: episode, radius: radius, fadeIn: !reduceMotion).id(key).transition(.opacity)
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.16), value: key)
    }
}

private struct PlayerBackdrop: View {
    let episode: Episode

    var body: some View {
        ZStack {
            Color.black
            PlayerArtwork(episode: episode, radius: 0)
                .scaleEffect(1.4).blur(radius: 76).saturation(0.8)
            LinearGradient(colors: [.black.opacity(0.48), .black.opacity(0.74)],
                           startPoint: .top, endPoint: .bottom)
        }
        .clipped()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

struct PlayerView: View {
    static let transitionNanoseconds: UInt64 = 190_000_000
    let miniArtwork: CGRect
    @State private var presented = false
    @EnvironmentObject private var library: Library
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var pull: CGFloat = 0
    @GestureState private var dragging = false
    @State private var showingQueue = false
    @State private var showTitle = false
    private let thumbnail = QueueLayout.thumbnail
    private let queueInset: CGFloat = 10

    var body: some View {
        if let episode = library.current {
            GeometryReader { geo in
                let height = geo.size.height
                let width = min(460, geo.size.width - (geo.size.width < 360 ? 44 : height < 700 ? 88 : 68))
                let extra = max(0, height - width - 352)
                let handle: CGFloat = geo.safeAreaInsets.top < 34 ? 52 : 44
                let travel = max(1, miniArtwork.isEmpty ? height : miniArtwork.minY - geo.frame(in: .global).minY - handle)
                let offset = presented ? min(travel, pull) : travel
                VStack(spacing: 0) {
                    Capsule().fill(.white.opacity(0.35)).frame(width: 36, height: 5)
                        .frame(maxWidth: .infinity).frame(height: 44)
                        .contentShape(Rectangle())
                        .gesture(pullToDismiss.exclusively(before: TapGesture().onEnded(dismiss)))
                        .accessibilityElement()
                        .accessibilityAddTraits(.isButton)
                        .accessibilityLabel("收起播放器")
                        .accessibilityAction { dismiss() }
                        .padding(.top, geo.safeAreaInsets.top < 34 ? 8 : 0)
                    VStack(spacing: 0) {
                        header(episode, width: width, margin: (geo.size.width - width) / 2,
                               left: geo.frame(in: .global).midX - width / 2,
                               progress: offset / travel)
                        PlaybackTimeline().id(episode.id)
                        PlaybackControls().frame(height: 76 + extra * 0.35)
                        PlayerVolume().frame(height: 48 + extra * 0.15)
                        utilities.padding(.top, extra * 0.15)
                    }
                    .frame(width: width)
                    .padding(.bottom, 4)
                    .frame(maxWidth: .infinity)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                .buttonStyle(.plain)
                .foregroundStyle(.white)
                .background { PlayerBackdrop(episode: episode).ignoresSafeArea() }
                .groupPlayerTransition()
                .modifier(PlayerSlide(progress: offset / travel, travel: travel, reduceMotion: reduceMotion))
            }
            .onAppear { present(true) }
            .onChange(of: library.expanded) { present($0) }
            .allowsHitTesting(library.expanded)
            .accessibilityHidden(!library.expanded)
            .onChange(of: dragging) { active in
                if !active && library.expanded && pull > 0 {
                    withAnimation(.spring(response: 0.21, dampingFraction: 0.9)) { pull = 0 }
                }
            }
            .prioritizePlayerDrag()
            .environment(\.colorScheme, .dark)
            .preferredColorScheme(.dark)
            .accessibilityAction(.escape) { dismiss() }
            .onChange(of: episode.id) { _ in showTitle = false }
        }
    }

    private func dismiss() {
        library.expanded = false
    }

    private func present(_ expanded: Bool) {
        let duration = Double(Self.transitionNanoseconds) / 1_000_000_000
        withAnimation(.easeOut(duration: duration)) {
            presented = expanded
            if expanded { pull = 0 }
        }
    }

    private func header(_ episode: Episode, width: CGFloat, margin: CGFloat,
                        left: CGFloat, progress: CGFloat) -> some View {
        ZStack(alignment: .top) {
            if showingQueue {
                UpcomingEpisodes(inset: margin - queueInset) {
                    HStack(spacing: 12) {
                        Button(action: toggleQueue) {
                            PlayerArtwork(episode: episode, radius: 8).frame(width: thumbnail, height: thumbnail)
                        }.buttonStyle(.plain).accessibilityLabel("显示大封面")
                        metadata(episode, compact: true)
                    }
                    .frame(height: thumbnail)
                }
                .padding(.horizontal, -margin)
                .padding(.bottom, -13)
                .transition(.opacity)
            }
            VStack(spacing: 0) {
                // 标题按需占高，封面只用剩余空间，进度条和底部控件不参与滚动。
                GeometryReader { geo in
                    let side = max(1, min(width, geo.size.height))
                    let x = showingQueue ? -queueInset : (width - side) / 2
                    let y = showingQueue ? 0 : (geo.size.height - side) / 2
                    let target = showingQueue ? thumbnail : side
                    let t = reduceMotion || miniArtwork.isEmpty ? 0 : progress
                    let scale = (target + (miniArtwork.width - target) * t) / width
                    let radius = (showingQueue ? 8 : 10) * (1 - t) + 6 * t
                    PlayerArtwork(episode: episode, radius: radius / max(0.01, scale))
                        .frame(width: width, height: width)
                        .shadow(color: .black.opacity(0.26), radius: 20, y: 12)
                        .contentShape(Rectangle())
                        .gesture(pullToDismiss)
                        .opacity(showingQueue ? 0 : 1)
                        .animation(reduceMotion ? nil : .easeInOut(duration: 0.05).delay(showingQueue ? 0.13 : 0),
                                   value: showingQueue)
                        .scaleEffect(scale, anchor: .topLeading)
                        .offset(x: x + (miniArtwork.minX - left - x) * t, y: y * (1 - t))
                }
                .frame(minHeight: 64)
                .layoutPriority(-1)
                metadata(episode)
                    .padding(.top, 14)
                    .opacity(showingQueue ? 0 : 1)
            }
            .allowsHitTesting(!showingQueue)
            .accessibilityHidden(showingQueue)
        }
    }

    private var pullToDismiss: some Gesture {
        DragGesture(minimumDistance: 6, coordinateSpace: .global)
            .updating($dragging) { _, active, _ in active = true }
            .onChanged { gesture in
                pull = max(0, gesture.translation.height)
            }
            .onEnded { gesture in
                let distance = gesture.translation.height
                if distance > 100 || (distance > 24 && gesture.predictedEndTranslation.height > 170) {
                    // 保持松手时的位移，让移出动画从手指所在位置继续。
                    dismiss()
                }
            }
    }

    private func toggleQueue() {
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.18)) {
            showingQueue.toggle()
        }
    }

    private func metadata(_ episode: Episode, compact: Bool = false) -> some View {
        let expanded = !compact && (showTitle || typeSize.isAccessibilitySize)
        return HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 3) {
                Text(episode.title.displayText)
                    .font(.headline)
                    .lineLimit(expanded ? nil : 2)
                    .minimumScaleFactor(expanded ? 0.76 : 1)
                HStack(spacing: 5) {
                    Text(episode.artist.displayText)
                        .font(.body)
                        .foregroundStyle(.white.opacity(0.62))
                        .lineLimit(1)
                    DownloadStatus(episode: episode).font(.caption)
                }
            }
            .frame(maxWidth: .infinity, minHeight: 48, alignment: .leading)
            .contentShape(Rectangle())
            .onTapGesture {
                if compact { toggleQueue() } else { withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.18)) { showTitle.toggle() } }
            }
            Menu {
                EpisodeActions(episode: episode)
                Divider()
                Button(role: .destructive) {
                    dismiss()
                    library.player.clear()
                } label: { destructiveLabel("关闭播放器", icon: "xmark.circle") }
            } label: {
                Image(systemName: "ellipsis").font(.system(size: 15, weight: .semibold))
                    .frame(width: 28, height: 28).background(.white.opacity(0.11), in: Circle())
                    .frame(width: 44, height: 44).contentShape(Rectangle())
            }.accessibilityLabel("更多操作")
        }.padding(.trailing, -8)
    }

    private var utilities: some View {
        HStack(alignment: .top) {
            Menu {
                SpeedPicker()
            } label: {
                Text(rateText(library.history.playback.speed)).font(.headline)
                    .frame(minWidth: 52, minHeight: 44).contentShape(Rectangle())
            }
            .accessibilityLabel("播放倍速")
            .accessibilityValue(rateText(library.history.playback.speed))
            Spacer()
            Button(action: toggleQueue) {
                Image(systemName: "list.bullet")
                    .font(.title3.weight(.semibold)).frame(width: 34, height: 32)
                    .foregroundStyle(showingQueue ? .black.opacity(0.7) : .white.opacity(0.68))
                    .background(.white.opacity(showingQueue ? 0.72 : 0), in: RoundedRectangle(cornerRadius: 8))
                    .frame(width: 52, height: 44).contentShape(Rectangle())
            }
            .accessibilityAddTraits(showingQueue ? .isSelected : [])
            .accessibilityLabel("播放队列")
            .accessibilityValue(library.upcoming.first.map { "接下来播放，" + $0.title.displayText } ?? "本集播完后停止")
        }
        .foregroundStyle(.white.opacity(0.68))
        .frame(height: 44, alignment: .top)
        .overlay(alignment: .top) { AirPlay().frame(width: 44, height: 44) }
    }
}

// 主体和封面共用同一个进度。只在接近迷你播放器时淡出，避免背景越过封面。
private struct PlayerSlide: AnimatableModifier {
    var progress: CGFloat
    let travel: CGFloat
    let reduceMotion: Bool

    var animatableData: CGFloat {
        get { progress }
        set { progress = newValue }
    }

    func body(content: Content) -> some View {
        content
            .offset(y: reduceMotion ? 0 : progress * travel)
            .opacity(min(1, Double(1 - progress) * (reduceMotion ? 1 : 4)))
    }
}

private extension View {
    @ViewBuilder func queueSpacing() -> some View {
        if #available(iOS 17, *) {
            listSectionSpacing(.custom(0))
        } else {
            self
        }
    }

    // 让背景和控件共用一次位移动画。
    @ViewBuilder func groupPlayerTransition() -> some View {
        if #available(iOS 17, *) {
            geometryGroup()
        } else {
            compositingGroup()
        }
    }

    @ViewBuilder func prioritizePlayerDrag() -> some View {
        if #available(iOS 16, *) {
            defersSystemGestures(on: .top)
        } else {
            self
        }
    }
}

private struct PlaybackControls: View {
    @EnvironmentObject private var library: Library
    @EnvironmentObject private var now: NowPlaying

    var body: some View {
        HStack(spacing: 0) {
            Button { library.player.seek(to: now.state.position - 10) } label: {
                Image(systemName: "gobackward.10").frame(width: 64, height: 58)
            }.accessibilityLabel("后退 10 秒")
            Spacer(minLength: 0)
            Button(action: library.toggle) {
                Image(systemName: now.state.toggleIcon)
                    .font(.system(size: 36, weight: .semibold)).frame(width: 64, height: 58)
            }.accessibilityLabel(now.state.toggleLabel).accessibilityIdentifier("fullPlaybackToggle")
            Spacer(minLength: 0)
            Button { library.player.seek(to: now.state.position + 30) } label: {
                Image(systemName: "goforward.30").frame(width: 64, height: 58)
            }.accessibilityLabel("前进 30 秒")
        }.font(.system(size: 26, weight: .medium)).padding(.horizontal, 12)
    }
}

private struct PlayerTrack: View {
    let fraction: Double
    var active = false

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Color.white.opacity(0.22)
                Color.white.opacity(active ? 0.95 : 0.48)
                    .frame(width: geo.size.width * min(1, max(0, fraction)))
            }
            .clipShape(Capsule())
        }
        .frame(height: active ? 11 : 7)
        .animation(.easeOut(duration: 0.14), value: active)
    }
}

private struct PlaybackTimeline: View {
    @EnvironmentObject private var now: NowPlaying

    var body: some View {
        let state = now.state
        let fraction = state.duration > 0 ? state.position / state.duration : 0
        VStack(spacing: 0) {
            PlayerTrack(fraction: fraction)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("播放进度")
                .accessibilityValue(clockText(state.position))
                .padding(.top, 14)
            HStack {
                Text(clockText(state.position))
                Spacer()
                Text(state.duration > 0 ? "−" + clockText(state.duration - state.position) : "–:––")
            }
            .overlay {
                if state.buffering { Text("正在缓冲…") }
            }
            .font(.caption.weight(.medium).monospacedDigit())
            .foregroundStyle(.white.opacity(0.52))
            .padding(.top, 8).padding(.bottom, 6)
            if let error = state.error {
                Label(error, systemImage: "exclamationmark.circle")
                    .font(.subheadline).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

private struct PlayerVolume: View {
    @EnvironmentObject private var library: Library
    @EnvironmentObject private var now: NowPlaying
    @GestureState private var adjusting = false

    var body: some View {
        let value = Double(now.state.volume)
        let limit = now.state.volumeLimit
        let percent = "\(Int((value * 100).rounded()))%"
        HStack(spacing: 8) {
            Image(systemName: value == 0 ? "speaker.slash.fill" : "speaker.fill")
                .frame(width: 20).accessibilityHidden(true)
            GeometryReader { geo in
                PlayerTrack(fraction: value / limit, active: adjusting)
                    .frame(height: 44).contentShape(Rectangle())
                    .gesture(DragGesture(minimumDistance: 0)
                        .updating($adjusting) { _, active, _ in active = true }
                        .onChanged { drag in
                            library.player.setVolume(limit * drag.location.x / max(1, geo.size.width))
                        })
            }
            .frame(height: 44)
            .accessibilityRepresentation {
                Slider(value: Binding(get: { value }, set: library.player.setVolume), in: 0...limit, step: 0.01)
                    .accessibilityLabel("播客音量")
                    .accessibilityValue(percent)
            }
            .overlay(alignment: .top) {
                if adjusting {
                    Text(percent).font(.caption.monospacedDigit()).offset(y: -9)
                }
            }
            VolumeAccessory(resetColor: .white.opacity(0.95))
        }
        .font(.system(size: 13))
        .foregroundStyle(.white.opacity(0.55))
    }
}

private enum QueueLayout {
    static let thumbnail: CGFloat = 68
    static let gap: CGFloat = 8
    static let headingHeight: CGFloat = 44
    static let headingTop = thumbnail + gap
}

private struct QueueHeadingBounds: PreferenceKey {
    static var defaultValue: Anchor<CGRect>? { nil }
    static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) {
        value = nextValue() ?? value
    }
}

private struct QueueHeading<Heading: View>: ViewModifier {
    let heading: Heading
    @State private var headingY = QueueLayout.headingTop

    private var cutout: some View {
        Rectangle()
            .frame(height: QueueLayout.headingHeight)
            .blendMode(.destinationOut)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }

    func body(content: Content) -> some View {
        if #available(iOS 18, *) {
            // 标题和背景缺口只跟随队列自身的滚动，整页下拉时无需跨视图换算位置。
            content
                .onScrollGeometryChange(for: CGFloat.self) { geometry in
                    max(0, QueueLayout.headingTop - geometry.contentOffset.y - geometry.contentInsets.top)
                } action: { _, y in
                    headingY = y
                }
                .overlay(alignment: .top) { cutout.offset(y: headingY) }
                .compositingGroup()
                .overlay(alignment: .top) { heading.offset(y: headingY) }
        } else {
            // 旧系统沿用列表原生分区标题的吸顶位置。
            content
                .overlayPreferenceValue(QueueHeadingBounds.self) { anchor in
                    if let anchor {
                        GeometryReader { proxy in cutout.offset(y: proxy[anchor].minY) }
                            .allowsHitTesting(false)
                    }
                }
                .compositingGroup()
                .overlayPreferenceValue(QueueHeadingBounds.self) { anchor in
                    if let anchor {
                        GeometryReader { proxy in heading.offset(y: proxy[anchor].minY) }
                    }
                }
        }
    }
}

private struct UpcomingEpisodes<Current: View>: View {
    let inset: CGFloat
    @ViewBuilder var current: () -> Current
    @EnvironmentObject private var library: Library
    @State private var editMode = EditMode.inactive
    @State private var confirmClear = false
    @State private var adding = false
    private let fadeHeight: CGFloat = 42

    private var heading: some View {
        HStack {
            Text("接下来播放").font(.headline)
            Spacer()
            if editMode.isEditing {
                Button("完成") { withAnimation(.easeInOut(duration: 0.18)) { editMode = .inactive } }
                    .frame(minWidth: 44, minHeight: 44)
            } else {
                Menu {
                    Button { adding = true } label: { Label("添加单集", systemImage: "plus") }
                    if library.upcoming.count > 1 {
                        Button { withAnimation(.easeInOut(duration: 0.18)) { editMode = .active } } label: {
                            Label("排序", systemImage: "arrow.up.arrow.down")
                        }
                    }
                    Toggle(isOn: $library.continuesAfterQueue) { Label("自动连播", systemImage: "infinity") }
                    if !library.upcoming.isEmpty {
                        Divider()
                        Button(role: .destructive) { confirmClear = true } label: {
                            Label("清空", systemImage: "trash")
                        }
                    }
                } label: {
                    Image(systemName: "ellipsis").font(.headline)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                        .padding(.trailing, -8)
                }.accessibilityLabel("队列选项")
            }
        }
        .frame(minHeight: 44)
    }

    var body: some View {
        Group {
            if library.upcoming.isEmpty {
                VStack(spacing: 0) {
                    current().padding(.bottom, QueueLayout.gap)
                    heading
                    VStack(spacing: 5) {
                        Text("队列已空").font(.headline)
                        Text("本集播完后停止").font(.subheadline).foregroundStyle(.white.opacity(0.65))
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                .padding(.horizontal, inset)
            } else {
                queue
            }
        }
        .sheet(isPresented: $adding) {
            NavigationView { QueuePicker() }.navigationViewStyle(.stack)
        }
        .confirmationDialog("清空接下来的 \(library.upcoming.count) 集？",
                            isPresented: $confirmClear, titleVisibility: .visible) {
            Button("清空队列", role: .destructive) { library.clearUpcoming() }
            Button("取消", role: .cancel) {}
        } message: { Text("当前单集会继续保留，收听记录和下载不受影响。") }
        .onChange(of: library.upcoming.count) { count in
            if count < 2 { editMode = .inactive }
        }
    }

    private var queue: some View {
        List {
            current()
                .listRowInsets(EdgeInsets(top: 0, leading: inset, bottom: QueueLayout.gap, trailing: inset))
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
            if #available(iOS 18, *) {
                Color.clear
                    .frame(height: QueueLayout.headingHeight)
                    .listRowInsets(EdgeInsets())
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                    .accessibilityHidden(true)
                upcomingRows
            } else {
                Section {
                    upcomingRows
                } header: {
                    Color.clear
                        .frame(height: QueueLayout.headingHeight)
                        .anchorPreference(key: QueueHeadingBounds.self, value: .bounds) { $0 }
                        .accessibilityHidden(true)
                        .listRowInsets(EdgeInsets())
                }
                .listSectionSeparator(.hidden)
            }
        }
        .listStyle(.plain)
        .queueSpacing()
        .buttonStyle(.automatic)
        .tint(.white)
        .environment(\.editMode, $editMode)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            Color.clear.frame(height: fadeHeight).allowsHitTesting(false)
        }
        .modifier(QueueHeading(heading: heading.padding(.horizontal, inset)))
        .mask {
            VStack(spacing: 0) {
                Color.black
                LinearGradient(colors: [.black, .black.opacity(0.72), .black.opacity(0.22), .clear],
                               startPoint: .top, endPoint: .bottom)
                    .frame(height: fadeHeight)
            }
        }
    }

    private var upcomingRows: some View {
        ForEach(library.upcoming) { episode in
            row(episode)
                .listRowInsets(EdgeInsets(top: 4, leading: inset, bottom: 4, trailing: inset))
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
        }
        .onMove(perform: library.moveUpcoming)
    }

    private func row(_ episode: Episode) -> some View {
        Button {
            guard !editMode.isEditing else { return }
            library.playUpcoming(episode)
        } label: {
            HStack(spacing: 12) {
                Cover(episode: episode, radius: 6).frame(width: 48, height: 48)
                VStack(alignment: .leading, spacing: 3) {
                    Text(episode.title.displayText).font(.body).lineLimit(1)
                    Text(episode.artist.displayText).font(.subheadline).lineLimit(1)
                        .foregroundStyle(.white.opacity(0.66))
                }
                Spacer(minLength: 0)
                if !editMode.isEditing {
                    Image(systemName: "line.3.horizontal").foregroundStyle(.white.opacity(0.4))
                        .accessibilityHidden(true)
                }
            }
            .contentShape(Rectangle())
        }
        .accessibilityIdentifier("upcoming." + episode.id)
        .accessibilityHint(editMode.isEditing ? "使用右侧手柄调整顺序" : "轻点播放，长按拖动排序")
        .swipeActions {
            Button(role: .destructive) {
                if let index = library.upcoming.firstIndex(where: { $0.id == episode.id }) {
                    library.removeUpcoming(at: IndexSet(integer: index))
                }
            } label: { Label("移除", systemImage: "minus.circle") }
        }
    }
}

private struct QueuePicker: View {
    @EnvironmentObject private var library: Library
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""

    var body: some View {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let added = Set(library.upcoming.prefix(library.manualCount).map(\.id))
        let episodes = library.ordered.filter {
            library.canEnqueue(episode: $0) && (text.isEmpty || $0.title.localizedCaseInsensitiveContains(text)
                || $0.artist.localizedCaseInsensitiveContains(text))
        }
        List {
            if episodes.isEmpty {
                Placeholder(symbol: "magnifyingglass", title: text.isEmpty ? "没有其他单集" : "没有找到结果",
                            detail: text.isEmpty ? "只能添加未完播的单集，离线队列仅显示已下载的单集。" : "试试其他节目或单集名称")
                    .listRowSeparator(.hidden)
            }
            ForEach(episodes) { episode in
                pickerRow(episode, canAdd: !added.contains(episode.id))
                    .firstListRow(episode.id == episodes.first?.id)
            }
        }
        .listStyle(.plain)
        .navigationTitle("添加单集")
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "节目或单集")
        .toolbar { Button("完成") { dismiss() } }
    }

    private func pickerRow(_ episode: Episode, canAdd: Bool) -> some View {
        Button { library.enqueue(episode, next: false) } label: {
            HStack(spacing: 12) {
                Cover(episode: episode).frame(width: 48, height: 48)
                VStack(alignment: .leading, spacing: 4) {
                    Text(episode.artist.displayText).font(.caption).lineLimit(1).foregroundStyle(.secondary)
                    Text(episode.title.displayText).font(.body.weight(.medium)).lineLimit(2)
                }
                Spacer(minLength: 0)
                Image(systemName: canAdd ? "plus.circle" : "checkmark.circle.fill")
                    .font(.title3).foregroundStyle(canAdd ? Color.podcast : .secondary)
                    .accessibilityLabel(canAdd ? "添加到队列末尾" : "已在队列中")
            }
            .multilineTextAlignment(.leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!canAdd)
        .accessibilityIdentifier("enqueue." + episode.id)
        .contextMenu {
            if canAdd {
                Button { library.enqueue(episode, next: true) } label: { Label("插播", systemImage: "text.insert") }
                Button { library.enqueue(episode, next: false) } label: { Label("添加到队列末尾", systemImage: "text.append") }
            }
        }
        .swipeActions {
            if canAdd {
                Button { library.enqueue(episode, next: true) } label: { Label("插播", systemImage: "text.insert") }
                    .tint(.podcast)
            }
        }
    }
}

private struct VolumeAccessory: View {
    @EnvironmentObject private var library: Library
    @EnvironmentObject private var now: NowPlaying
    let resetColor: Color

    var body: some View {
        let boostedRange = now.state.volumeLimit > 1
        let showReset = boostedRange && (now.state.volume * 100).rounded() != 100
        ZStack {
            if showReset {
                Button { library.player.setVolume(1) } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "arrow.counterclockwise")
                        Text("100%")
                    }
                    .font(.caption.weight(.semibold))
                    .frame(minWidth: 52, minHeight: 44).contentShape(Rectangle())
                }
                .buttonStyle(.plain).foregroundStyle(resetColor)
                .accessibilityLabel("重设播客音量为 100%")
            } else {
                Image(systemName: "speaker.wave.3.fill").accessibilityHidden(true)
            }
        }
        .frame(width: boostedRange ? 52 : 20, height: 44)
        .animation(.easeInOut(duration: 0.14), value: showReset)
    }
}

private struct VolumeControl: View {
    @EnvironmentObject private var library: Library
    @EnvironmentObject private var now: NowPlaying

    var body: some View {
        let volume = "\(Int((now.state.volume * 100).rounded()))%"
        HStack {
            Text("100%").font(.caption.monospacedDigit()).hidden()
                .overlay {
                    if volume == "100%" {
                        Image(systemName: "speaker.wave.1.fill")
                    } else {
                        Text(volume).font(.caption.monospacedDigit()).fixedSize()
                            .foregroundStyle(now.state.volume > 1 ? Color.podcast : .secondary)
                    }
                }
                .accessibilityHidden(true)
            Slider(value: Binding(get: { Double(now.state.volume) }, set: library.player.setVolume),
                   in: 0...now.state.volumeLimit, step: 0.01)
                .accessibilityLabel("播客音量")
                .accessibilityValue(volume)
            VolumeAccessory(resetColor: .podcast)
        }
        .foregroundStyle(.secondary).tint(.secondary)
        .listRowInsets(EdgeInsets(top: 0, leading: 16, bottom: 0, trailing: 16))
        .alignedSettingsSeparator()
    }
}

private extension View {
    @ViewBuilder func alignedSettingsSeparator() -> some View {
        if #available(iOS 16, *) {
            alignmentGuide(.listRowSeparatorLeading) { _ in 0 }
        } else {
            self
        }
    }
}

struct AudioMixingToggle: View {
    @EnvironmentObject private var library: Library
    @EnvironmentObject private var now: NowPlaying
    var inMenu = false

    var body: some View {
        let title = "同时播放"
        Toggle(isOn: Binding(
            get: { now.state.mixesWithMusic }, set: library.player.setMixesWithMusic
        )) {
            if inMenu { menuLabel(title, systemImage: "speaker.wave.2") }
            else { Text(title) }
        }
        .accessibilityHint("允许与其他应用的音频同时播放")
    }
}

struct SettingsView: View {
    var inline = false
    @EnvironmentObject private var library: Library
    @EnvironmentObject private var downloads: Downloads
    @Environment(\.dismiss) private var dismiss
    @AppStorage("appearance") private var appearance = "auto"
    @AppStorage("automaticDownload") private var automatic = false
    @State private var presets = ""
    @State private var savedPresets = ""
    @FocusState private var editingRates: Bool

    private var rates: [Double]? {
        let parts = presets.components(separatedBy: CharacterSet(charactersIn: "，, "))
            .filter { !$0.isEmpty }
        let list = parts.compactMap(Double.init)
        guard !list.isEmpty, list.count <= 12, list.count == parts.count, Set(list).count == list.count,
              list.allSatisfy({ (0.5...4).contains($0) }) else { return nil }
        return list
    }

    private func saveRates() {
        guard presets != savedPresets, let rates, rates != library.history.playback.speeds else { return }
        let current = library.history.playback.speed
        library.speed(rates.contains(current) ? current : rates[0], presets: rates)
        editingRates = false
    }

    private func updateRates() {
        let rates = library.history.playback.speeds ?? Speeds.standard.speeds ?? []
        let text = rates.map { String(format: "%g", $0) }.joined(separator: ", ")
        if presets == savedPresets || self.rates == rates { presets = text }
        savedPresets = text
    }

    var body: some View {
        if inline {
            sections
        } else {
            NavigationView {
                Form { sections }
                    .navigationTitle("设置").navigationBarTitleDisplayMode(.inline)
                    .toolbar { Button("完成") { saveRates(); dismiss() } }
            }.navigationViewStyle(.stack)
        }
    }

    @ViewBuilder private var sections: some View {
        Section("播放") {
            SpeedPicker().pickerStyle(.menu)
            AudioMixingToggle()
            VolumeControl()
            DisclosureGroup("倍速预设") {
                TextField("1, 1.5, 2", text: $presets)
                    .keyboardType(.numbersAndPunctuation).disableAutocorrection(true)
                    .focused($editingRates).submitLabel(.done).onSubmit(saveRates)
                    .accessibilityLabel("自定义播放倍速")
                Text("用逗号分隔，填写 1 到 12 个不重复的倍速，范围为 0.5 到 4。")
                    .font(.footnote).foregroundColor(rates == nil ? .red : .secondary)
                Button("保存倍速预设", action: saveRates)
                    .disabled(rates == nil || rates == library.history.playback.speeds)
            }
            .alignedSettingsSeparator()
        }
        .onAppear(perform: updateRates)
        .onChange(of: library.history.playback.speeds) { _ in updateRates() }
        Section {
            Toggle("自动下载最新单集", isOn: $library.downloadLatest)
            if library.downloadLatest {
                Picker("每个节目下载", selection: $library.latestCount) {
                    ForEach([1, 2, 3, 5, 10], id: \.self) { count in
                        Text("最新 \(count) 集").tag(count)
                    }
                }.pickerStyle(.menu).accessibilityIdentifier("latestCount")
            }
            Toggle("播放时自动下载", isOn: $automatic)
            Picker("完播后移除下载", selection: $library.keepFinishedHours) {
                Text("1 小时后").tag(1)
                Text("24 小时后").tag(24)
                Text("3 天后").tag(72)
                Text("7 天后").tag(168)
                Text("永不").tag(0)
            }.pickerStyle(.menu).accessibilityIdentifier("keepFinishedHours")
            HStack {
                Text("下载占用")
                Spacer()
                Text(fileSize(downloads.total)).foregroundStyle(.secondary)
            }
        } header: { Text("离线收听") } footer: {
            Text("自动下载会避开蜂窝网络、计费网络和低数据模式，跳过已完播或手动移除的单集。移除下载会保留收听记录。")
        }
        Section {
            Picker("外观", selection: $appearance) {
                Text("跟随系统").tag("auto")
                Text("浅色").tag("light")
                Text("深色").tag("dark")
            }.pickerStyle(.menu)
            Picker("完播后取消置顶", selection: $library.unpinDays) {
                Text("1 天后").tag(1)
                Text("3 天后").tag(3)
                Text("7 天后").tag(7)
                Text("永不").tag(0)
            }.pickerStyle(.menu).accessibilityIdentifier("unpinDays")
        } header: { Text("资料库") } footer: {
            Text("取消置顶会同步到其他设备，不影响本机收藏、播放列表或下载。")
        }
        if library.syncError {
            Section {
                Button { Task { await library.refresh(force: false) } } label: {
                    if library.refreshing { ProgressView("正在同步…") }
                    else { Label("同步未完成，轻点重试", systemImage: "arrow.clockwise.icloud") }
                }.disabled(library.refreshing)
            }
        }
    }
}
