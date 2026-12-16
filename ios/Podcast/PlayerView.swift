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

struct MiniPlayer: View {
    @EnvironmentObject private var library: Library
    @EnvironmentObject private var now: NowPlaying
    let episode: Episode?

    private let barRadius: CGFloat = 15
    private let inset: CGFloat = 8
    private let coverSize: CGFloat = 40
    private var coverRadius: CGFloat { barRadius - inset }

    var body: some View {
        let state = now.state
        HStack(spacing: 0) {
            if let episode {
                Button { library.expanded = true } label: {
                    HStack(spacing: 8) {
                        Cover(episode: episode, radius: coverRadius).frame(width: coverSize, height: coverSize)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(episode.title.displayText).font(.subheadline.weight(.medium)).lineLimit(1)
                            Text(state.error ?? (state.buffering ? "正在缓冲…" : episode.artist.displayText))
                                .font(.caption).foregroundStyle(state.error == nil ? Color.secondary : .orange).lineLimit(1)
                        }
                        Spacer(minLength: 0)
                    }.contentShape(Rectangle())
                }.accessibilityLabel("展开播放器，\(episode.title.displayText)")
            } else {
                Image(systemName: "waveform")
                    .font(.title2).foregroundStyle(.secondary)
                    .frame(width: coverSize, height: coverSize)
                    .background(Color(uiColor: .systemGray5),
                                in: RoundedRectangle(cornerRadius: coverRadius, style: .continuous))
                Text("未在播放").font(.subheadline.weight(.medium)).padding(.leading, 8)
                Spacer()
            }
            Button {
                if episode != nil {
                    library.toggle()
                } else if let next = library.downloads.ordered.first(where: { $0.ready }) {
                    library.play(next.episode, offline: true)
                } else if let next = library.ordered.first(where: { !library.finished($0) }) {
                    library.play(next)
                }
            } label: {
                Image(systemName: state.playing ? "pause.fill" : "play.fill").font(.title2)
                    .frame(width: 44, height: 44)
            }.accessibilityLabel(state.playing ? "暂停" : "播放")
            Button { library.player.seek(to: state.position + 30) } label: {
                Image(systemName: "goforward.30").font(.title2).frame(width: 44, height: 44)
            }.accessibilityLabel("前进 30 秒").disabled(episode == nil)
        }
        .padding(.horizontal, inset)
        .frame(minHeight: coverSize + 2 * inset)
        .buttonStyle(.plain)
        .background {
            RoundedRectangle(cornerRadius: barRadius, style: .continuous)
                .fill(Color(uiColor: .secondarySystemGroupedBackground))
                .shadow(color: .black.opacity(0.18), radius: 13, y: 5)
        }
    }
}

private struct AirPlay: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        let view = AVRoutePickerView()
        view.tintColor = .label
        view.activeTintColor = UIColor(Color.podcast)
        return view
    }
    func updateUIView(_ uiView: AVRoutePickerView, context: Context) {}
}

struct PlayerView: View {
    @EnvironmentObject private var library: Library
    @EnvironmentObject private var now: NowPlaying
    @EnvironmentObject private var downloads: Downloads
    @Environment(\.dismiss) private var dismiss
    @State private var scrubbing: Double?

    var body: some View {
        if let episode = now.state.episode {
            GeometryReader { geo in
                let compact = geo.size.height < 700
                let size = max(160, min(geo.size.width - 72, geo.size.height * (compact ? 0.30 : 0.41)))
                ScrollView(showsIndicators: false) {
                    VStack(spacing: compact ? 10 : 20) {
                        HStack {
                            Button { dismiss() } label: {
                                Image(systemName: "chevron.down").frame(width: 44, height: 44)
                            }.accessibilityLabel("收起播放器")
                            Spacer()
                            Label(downloads.items[episode.id]?.ready == true ? "本地播放" : "正在收听",
                                  systemImage: downloads.items[episode.id]?.ready == true ? "arrow.down.circle.fill" : "waveform")
                                .font(.subheadline.weight(.medium)).foregroundStyle(.secondary)
                            Spacer()
                            Menu {
                                EpisodeActions(episode: episode)
                                Divider()
                                Button(role: .destructive) {
                                    dismiss()
                                    library.player.clear()
                                } label: { destructiveLabel("关闭播放器", icon: "xmark.circle") }
                                .tint(.red)
                            } label: { Image(systemName: "ellipsis.circle").frame(width: 44, height: 44) }
                                .accessibilityLabel("更多操作")
                        }.font(.title3)
                        Cover(episode: episode, radius: 14).frame(width: size, height: size)
                            .shadow(color: .black.opacity(0.2), radius: 18, y: 10)
                            .padding(.bottom, 8)
                        HStack {
                            VStack(alignment: .leading, spacing: 5) {
                                Text(episode.title.displayText).font(.title3.bold()).fixedSize(horizontal: false, vertical: true)
                                Text(episode.artist.displayText).foregroundStyle(.secondary)
                            }
                            Spacer()
                            DownloadButton(episode: episode)
                        }
                        timeline
                        controls
                        VolumeControl()
                        HStack {
                            Menu {
                                ForEach(library.history.playback.speeds ?? [], id: \.self) { value in
                                    Button { library.speed(value) } label: {
                                        if library.history.playback.speed == value {
                                            menuLabel(rateText(value), systemImage: "checkmark")
                                        } else { Text(rateText(value)) }
                                    }
                                }
                            } label: {
                                Text(rateText(library.history.playback.speed)).font(.headline)
                                    .frame(minWidth: 52, minHeight: 38).background(.thinMaterial, in: Capsule())
                            }.accessibilityLabel("播放倍速")
                            Spacer()
                            AirPlay().frame(width: 44, height: 44)
                            Spacer()
                            Button { library.togglePin(episode) } label: {
                                Image(systemName: library.pinned(episode) ? "pin.fill" : "pin")
                                    .font(.title3).frame(width: 52, height: 44)
                            }.accessibilityLabel(library.pinned(episode) ? "取消置顶" : "置顶")
                        }
                    }.padding(.horizontal, 26).padding(.vertical, 12)
                }
                .buttonStyle(.plain)
                .background {
                    Cover(episode: episode, radius: 0)
                        .blur(radius: 48).opacity(0.18).ignoresSafeArea()
                }
            }
        }
    }

    private var timeline: some View {
        let state = now.state
        let end = max(1, state.duration)
        let at = min(end, scrubbing ?? state.position)
        return VStack(spacing: 3) {
            Slider(value: Binding(get: { at }, set: { scrubbing = $0 }), in: 0...end) { editing in
                if !editing, let value = scrubbing {
                    library.player.seek(to: value)
                    scrubbing = nil
                }
            }.disabled(state.duration <= 0).accessibilityLabel("播放进度")
                .accessibilityValue(clockText(at))
            HStack {
                Text(clockText(at))
                Spacer()
                if let error = state.error { Text(error).foregroundStyle(.orange) }
                else if state.buffering { Text("正在缓冲…") }
                Spacer()
                Text("−" + clockText(state.duration - at))
            }.font(.caption.monospacedDigit()).foregroundStyle(.secondary)
        }
    }

    private var controls: some View {
        HStack(spacing: 32) {
            Button { library.player.seek(to: now.state.position - 10) } label: {
                Image(systemName: "gobackward.10").frame(width: 52, height: 58)
            }.accessibilityLabel("后退 10 秒")
            Button(action: library.toggle) {
                Image(systemName: now.state.playing ? "pause.fill" : "play.fill")
                    .font(.system(size: 46)).frame(width: 64, height: 58)
            }.accessibilityLabel(now.state.playing ? "暂停" : "播放").accessibilityIdentifier("fullPlaybackToggle")
            Button { library.player.seek(to: now.state.position + 30) } label: {
                Image(systemName: "goforward.30").frame(width: 52, height: 58)
            }.accessibilityLabel("前进 30 秒")
        }.font(.system(size: 30, weight: .medium))
    }
}

private struct VolumeControl: View {
    @EnvironmentObject private var library: Library
    @EnvironmentObject private var now: NowPlaying
    var body: some View {
        HStack {
            Image(systemName: "speaker.fill")
            Slider(value: Binding(get: { Double(now.state.volume) }, set: library.player.setVolume), in: 0...3, step: 0.01)
                .accessibilityLabel("播客音量")
            Button { library.player.setVolume(1) } label: {
                Text("\(Int((now.state.volume * 100).rounded()))%")
                    .font(.caption.monospacedDigit()).frame(width: 42)
            }.accessibilityLabel("重设播客音量")
        }.foregroundStyle(.secondary).tint(.secondary)
    }
}

struct SettingsView: View {
    @EnvironmentObject private var library: Library
    @EnvironmentObject private var now: NowPlaying
    @EnvironmentObject private var downloads: Downloads
    @Environment(\.dismiss) private var dismiss
    @AppStorage("appearance") private var appearance = "auto"
    @AppStorage("automaticDownload") private var automatic = false
    @State private var presets = ""

    private var rates: [Double]? {
        let parts = presets.components(separatedBy: CharacterSet(charactersIn: "，, "))
            .filter { !$0.isEmpty }
        let list = parts.compactMap(Double.init)
        guard !list.isEmpty, list.count <= 12, list.count == parts.count, Set(list).count == list.count,
              list.allSatisfy({ (0.5...4).contains($0) }) else { return nil }
        return list
    }

    var body: some View {
        NavigationView {
            Form {
                Section("播放") {
                    Picker("播放倍速", selection: Binding(get: { library.history.playback.speed },
                                                     set: { library.speed($0) })) {
                        ForEach(library.history.playback.speeds ?? [], id: \.self) { value in
                            Text(rateText(value)).tag(value)
                        }
                    }
                    Toggle("与其他音频同时播放", isOn: Binding(get: { now.state.mixesWithMusic },
                                                              set: library.player.setMixesWithMusic))
                    VolumeControl()
                }
                Section {
                    TextField("1, 1.5, 2", text: $presets)
                    Button("保存倍速预设") {
                        if let rates {
                            let current = library.history.playback.speed
                            library.speed(rates.contains(current) ? current : rates[0], presets: rates)
                        }
                    }.disabled(rates == nil || rates == library.history.playback.speeds)
                } header: { Text("倍速预设") } footer: { Text("用逗号分隔 0.5 到 4 之间的倍速，最多 12 个。") }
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
                    Text("刷新订阅时跳过已完播和手动移除的单集。自动下载不使用蜂窝数据、计费网络或低数据模式。移除下载会保留收听记录。")
                }
                Section {
                    Picker("外观", selection: $appearance) {
                        Text("跟随系统").tag("auto")
                        Text("浅色").tag("light")
                        Text("深色").tag("dark")
                    }
                    NavigationLink("订阅管理") { Management() }
                    if library.syncError {
                        Button("同步未完成，轻点重试") { Task { await library.refresh(force: false) } }
                    }
                }
            }
            .navigationTitle("设置").navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("完成") { dismiss() } }
            .onAppear {
                presets = (library.history.playback.speeds ?? []).map { String(format: "%g", $0) }.joined(separator: ", ")
            }
        }.navigationViewStyle(.stack)
    }
}
