import SwiftUI

// MARK: - 本机播放列表

private struct Playlist: Identifiable, Codable {
    let id: UUID
    var name: String
    // 保留单集快照，订阅下架后仍能收听已下载的单集。
    var episodes: [Episode] = []
}

@MainActor
final class Playlists: ObservableObject {
    @Published var adding: Episode?
    private static let key = "podcast.native.playlists"
    @Published fileprivate var lists: [Playlist] = [] {
        didSet {
            if let data = try? JSONEncoder().encode(lists) {
                UserDefaults.standard.set(data, forKey: Self.key)
            }
        }
    }

    init() {
        if let data = UserDefaults.standard.data(forKey: Self.key),
           let saved = try? JSONDecoder().decode([Playlist].self, from: data) {
            lists = saved
        }
    }

    fileprivate func update(_ id: UUID, _ edit: (inout Playlist) -> Void) {
        guard let index = lists.firstIndex(where: { $0.id == id }) else { return }
        edit(&lists[index])
    }

    fileprivate func append(_ episodes: [Episode], to id: UUID) {
        update(id) { list in
            var ids = Set(list.episodes.map(\.id))
            list.episodes += episodes.filter { ids.insert($0.id).inserted }
        }
    }
}

struct PlaylistMenu: View {
    @EnvironmentObject private var playlists: Playlists
    let episode: Episode

    var body: some View {
        Button { playlists.adding = episode } label: {
            menuLabel("添加到播放列表", systemImage: "text.badge.plus")
        }
    }
}

struct AddToPlaylistView: View {
    var episode: Episode?
    var editingID: UUID?
    @EnvironmentObject private var playlists: Playlists
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @FocusState private var focused: Bool

    private var title: String {
        if episode != nil { return "添加到播放列表" }
        return editingID == nil ? "新建播放列表" : "重命名播放列表"
    }

    var body: some View {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let duplicate = playlists.lists.contains {
            $0.id != editingID && $0.name.localizedCaseInsensitiveCompare(trimmed) == .orderedSame
        }
        NavigationView {
            Form {
                if let episode {
                    PlaylistTrack(episode: episode)
                    if !playlists.lists.isEmpty {
                        Section("选择播放列表") {
                            ForEach(playlists.lists) { list in
                                let exists = list.episodes.contains { $0.id == episode.id }
                                Button {
                                    playlists.append([episode], to: list.id)
                                    dismiss()
                                } label: {
                                    HStack {
                                        Text(list.name)
                                        Spacer()
                                        if exists { Label("已添加", systemImage: "checkmark").font(.caption) }
                                        else { Image(systemName: "plus") }
                                    }
                                }.disabled(exists)
                            }
                        }
                    }
                }
                Section(episode == nil ? "播放列表名称" : "新建播放列表") {
                    TextField("名称", text: $name).focused($focused)
                        .submitLabel(.done)
                        .onSubmit { if !trimmed.isEmpty && !duplicate { save(trimmed) } }
                    if duplicate { Text("已有同名播放列表").font(.caption).foregroundStyle(.red) }
                    if episode != nil {
                        Button("新建并添加") { save(trimmed) }.disabled(trimmed.isEmpty || duplicate)
                    }
                }
            }
            .navigationTitle(title).navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    if episode == nil {
                        Button(editingID == nil ? "新建" : "完成") { save(trimmed) }
                            .disabled(trimmed.isEmpty || duplicate)
                    }
                }
            }
            .onAppear {
                name = playlists.lists.first { $0.id == editingID }?.name ?? ""
                focused = episode == nil || playlists.lists.isEmpty
            }
        }.navigationViewStyle(.stack)
    }

    private func save(_ value: String) {
        if let editingID {
            playlists.update(editingID) { $0.name = value }
        } else {
            playlists.lists.append(Playlist(id: UUID(), name: value, episodes: episode.map { [$0] } ?? []))
        }
        dismiss()
    }
}

struct PlaylistsView: View {
    @EnvironmentObject private var playlists: Playlists
    @State private var creating = false
    @State private var editing: Playlist?
    @State private var deleting: Playlist?

    var body: some View {
        List {
            Button { creating = true } label: { Label("新建播放列表", systemImage: "plus.circle") }
            Section {
                ForEach(playlists.lists) { list in
                    NavigationLink {
                        PlaylistDetail(id: list.id)
                    } label: {
                        HStack(spacing: 12) {
                            if let episode = list.episodes.first {
                                Cover(episode: episode).frame(width: 54, height: 54)
                            } else {
                                Image(systemName: "music.note.list").font(.title2).foregroundStyle(Color.podcast)
                                    .frame(width: 54, height: 54).background(Color.podcast.opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
                            }
                            VStack(alignment: .leading, spacing: 4) {
                                Text(list.name).font(.headline)
                                Text("\(list.episodes.count) 集").font(.subheadline).foregroundStyle(.secondary)
                            }
                        }.padding(.vertical, 3)
                    }
                    .contextMenu { actions(list) }
                    .swipeActions(allowsFullSwipe: false) { actions(list) }
                }
                .onMove { playlists.lists.move(fromOffsets: $0, toOffset: $1) }
            } footer: {
                Text("播放列表保存在这台设备上。长按单集可将它添加到列表。")
            }
        }
        .reservingMiniPlayer()
        .navigationTitle("播放列表")
        .toolbar { if playlists.lists.count > 1 { EditButton() } }
        .sheet(isPresented: $creating) { AddToPlaylistView() }
        .sheet(item: $editing) { AddToPlaylistView(editingID: $0.id) }
        .confirmationDialog("删除播放列表“\(deleting?.name ?? "")”？收听记录和下载将保留。",
                            isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
                            titleVisibility: .visible, presenting: deleting) { list in
            Button("删除播放列表", role: .destructive) { playlists.lists.removeAll { $0.id == list.id } }
        }
    }

    @ViewBuilder private func actions(_ list: Playlist) -> some View {
        Button(role: .destructive) { deleting = list } label: { Label("删除", systemImage: "trash") }
        Button { editing = list } label: { Label("重命名", systemImage: "pencil") }.tint(.podcast)
    }
}

private struct PlaylistTrack: View {
    let episode: Episode

    var body: some View {
        HStack(spacing: 12) {
            Cover(episode: episode).frame(width: 48, height: 48)
            VStack(alignment: .leading, spacing: 4) {
                Text(episode.title.displayText).font(.subheadline.weight(.semibold)).lineLimit(2)
                Text(episode.artist.displayText).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }.frame(maxWidth: .infinity, alignment: .leading)
        }.padding(.vertical, 3).contentShape(Rectangle())
    }
}

private struct PlaylistDetail: View {
    let id: UUID
    @EnvironmentObject private var playlists: Playlists
    @EnvironmentObject private var library: Library
    @State private var selecting = false
    @State private var editMode: EditMode = .inactive

    var body: some View {
        if let list = playlists.lists.first(where: { $0.id == id }) {
            List {
                if !editMode.isEditing {
                    HStack {
                        if let first = list.episodes.first(where: { !library.finished($0) }) ?? list.episodes.first {
                            Button { play(list, from: first) } label: {
                                Label("顺序播放", systemImage: "play.fill")
                            }
                            Spacer()
                        }
                        Button { selecting = true } label: { Label("添加单集", systemImage: "plus.circle") }
                    }.buttonStyle(.borderless).firstListRow()
                }
                if list.episodes.isEmpty {
                    Placeholder(symbol: "music.note.list", title: "还没有单集", detail: "轻点「添加单集」选择想听的内容。")
                        .listRowSeparator(.hidden)
                } else {
                    Section("\(list.episodes.count) 集") {
                        ForEach(list.episodes) { episode in
                            Button {
                                play(list, from: episode)
                            } label: {
                                HStack {
                                    PlaylistTrack(episode: episode)
                                    if library.current?.id == episode.id {
                                        PlaybackIndicator()
                                    } else if library.finished(episode) {
                                        Image(systemName: "checkmark.circle").foregroundStyle(.secondary).accessibilityLabel("已完播")
                                    }
                                }
                            }.buttonStyle(.plain)
                            .firstListRow(episode.id == list.episodes.first?.id)
                            .contextMenu { EpisodeActions(episode: episode) }
                        }
                        .onDelete { indices in playlists.update(id) { $0.episodes.remove(atOffsets: indices) } }
                        .onMove { indices, target in
                            playlists.update(id) { $0.episodes.move(fromOffsets: indices, toOffset: target) }
                        }
                    }
                }
            }
            .listStyle(.plain)
            .reservingMiniPlayer()
            .navigationTitle(list.name)
            .toolbar {
                if !list.episodes.isEmpty || editMode.isEditing {
                    Button(editMode.isEditing ? "完成" : "编辑") {
                        withAnimation(.easeInOut(duration: 0.18)) { editMode = editMode.isEditing ? .inactive : .active }
                    }
                }
            }
            .environment(\.editMode, $editMode)
            .sheet(isPresented: $selecting) { PlaylistPicker(list: list) }
        }
    }

    private func play(_ list: Playlist, from episode: Episode) {
        let latest = Dictionary(uniqueKeysWithValues: library.ordered.map { ($0.id, $0) })
        let episodes = list.episodes.map { latest[$0.id] ?? $0 }
        library.playPlaylist(episodes, startingAt: latest[episode.id] ?? episode)
    }
}

private struct PlaylistPicker: View {
    let list: Playlist
    @EnvironmentObject private var playlists: Playlists
    @EnvironmentObject private var library: Library
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var selected: [Episode] = []

    var body: some View {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let existing = Set(list.episodes.map(\.id))
        let chosen = Set(selected.map(\.id))
        let matches = library.ordered.filter {
            !existing.contains($0.id) && (text.isEmpty || $0.title.localizedCaseInsensitiveContains(text)
                                           || $0.artist.localizedCaseInsensitiveContains(text))
        }
        NavigationView {
            List {
                if matches.isEmpty {
                    Text(text.isEmpty ? "暂无可添加的单集" : "没有符合条件的单集").foregroundStyle(.secondary)
                }
                ForEach(matches) { episode in
                    let active = chosen.contains(episode.id)
                    Button {
                        if active { selected.removeAll { $0.id == episode.id } }
                        else { selected.append(episode) }
                    } label: {
                        HStack {
                            PlaylistTrack(episode: episode)
                            Image(systemName: active ? "checkmark.circle.fill" : "circle")
                                .font(.title2).foregroundStyle(active ? Color.podcast : .secondary)
                        }
                    }.buttonStyle(.plain).firstListRow(episode.id == matches.first?.id)
                    .accessibilityAddTraits(active ? .isSelected : [])
                }
            }
            .listStyle(.plain)
            .searchable(text: $query, prompt: "搜索节目或单集")
            .navigationTitle("添加单集").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(selected.isEmpty ? "添加" : "添加 (\(selected.count))") {
                        playlists.append(selected, to: list.id)
                        dismiss()
                    }.disabled(selected.isEmpty)
                }
            }
        }.navigationViewStyle(.stack)
    }
}
