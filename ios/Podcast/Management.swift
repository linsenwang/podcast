import SwiftUI

private struct Dashboard: Decodable, Equatable {
    struct Receipt: Decodable { let accepted: Int }
    struct Channel: Decodable, Equatable {
        let ID, Title, Provider: String
        let Ready, Total, Pending, Failed: Int
        let Errors: [String]?
    }
    struct Status: Decodable, Equatable { let Enabled, Busy: Bool }
    struct Job: Decodable, Equatable {
        let Title, Feed, Stage: String
        let Bytes, Total: Int64
        var stage: String {
            ["checked": "已检查", "unavailable": "抓取失败", "download": "下载中", "normalize": "均匀化中",
             "waiting": "等待处理", "queued": "等待下载", "failed": "失败", "done": "已完成"][Stage] ?? Stage
        }
    }
    let Channels: [Channel]
    let State: [String: Status]
    let Paused: Bool
    let Tasks, Recent: [Job]?
    let Capacity, Free: Int64

    static func fetch(_ path: String) async throws -> Dashboard {
        try JSONDecoder().decode(Self.self, from: await Server.data(path))
    }
}

struct Management: View {
    static let title = "设置与管理"

    @EnvironmentObject private var library: Library
    @Environment(\.scenePhase) private var phase
    @State private var model: Dashboard?
    @State private var problem: String?
    @State private var result: String?
    @State private var sending = false
    @State private var query = ""
    @State private var confirm: String?
    @State private var filter = ""
    @State private var changed = false
    @State private var visible = false
    @State private var requestID = 0
    @State private var lastLoaded = Date.distantPast
    private let path = "feeds/api/dashboard"

    var body: some View {
        List {
            if query.isEmpty {
                SettingsSections()
            }
            if let problem {
                Button { Task { await load() } } label: {
                    HStack {
                        Label(problem, systemImage: "wifi.exclamationmark").foregroundStyle(.orange)
                        Spacer()
                        Text("重试")
                    }
                }.disabled(sending)
            }
            if sending { ProgressView("正在提交…") }
            else if let result { Text(result).font(.subheadline).foregroundStyle(.secondary) }
            if let model {
                if query.isEmpty { serverSections(model) }
                Section {
                    Picker("筛选", selection: $filter) {
                        Text("全部").tag("")
                        Text("抓取中").tag("busy")
                        Text("有失败").tag("failed")
                        Text("已停用").tag("off")
                        Text("RSS").tag("rss")
                        Text("哔哩哔哩").tag("bilibili")
                        Text("YouTube").tag("youtube")
                    }
                    let channels = query.isEmpty && filter.isEmpty ? model.Channels :
                        model.Channels.filter { matches($0, model.State[$0.ID]) }
                    if channels.isEmpty { Text("没有符合条件的订阅源").foregroundStyle(.secondary) }
                    ForEach(channels, id: \.ID) { channel in
                        row(channel, model.State[channel.ID])
                    }
                } header: { Text("订阅源（\(model.Channels.count)）") }
            } else if problem == nil { ProgressView("正在读取订阅源…") }
        }
        .reservingMiniPlayer()
        .navigationTitle(Self.title).navigationBarTitleDisplayMode(.large)
        .searchable(text: $query, prompt: "搜索订阅源名称或 ID")
        .confirmationDialog(confirm == "pause" ? "暂停服务器的历史补下载？" : "请求抓取所有已启用的订阅源？",
                            isPresented: Binding(get: { confirm != nil }, set: { if !$0 { confirm = nil } }),
                            titleVisibility: .visible) {
            if let action = confirm { Button("确认") { send(action, action == "refresh" ? "*" : nil) } }
        }
        .refreshable { if !sending { await load() } }
        .task(id: result) {
            guard result != nil else { return }
            do { try await Task.sleep(nanoseconds: 5_000_000_000) } catch { return }
            result = nil
        }
        .task(id: phase) {
            guard phase == .active else { return }
            while !Task.isCancelled {
                // 快速切回管理页时继续上一次轮询的周期。
                let remaining = min(5, 5 - Date().timeIntervalSince(lastLoaded))
                if remaining > 0 {
                    do { try await Task.sleep(nanoseconds: UInt64(remaining * 1_000_000_000)) }
                    catch { return }
                }
                if !sending { await load() }
                try? await Task.sleep(nanoseconds: 5_000_000_000)
            }
        }
        .onAppear { visible = true }
        .onDisappear {
            visible = false
            requestID += 1
            if !sending { refreshIfChanged() }
        }
    }

    @ViewBuilder private func serverSections(_ model: Dashboard) -> some View {
        Section {
            HStack {
                Label("抓取中", systemImage: "arrow.triangle.2.circlepath")
                Spacer()
                Text("\(model.State.values.lazy.filter(\.Busy).count)").monospacedDigit()
                Divider().padding(.horizontal, 10)
                Label("失败", systemImage: "exclamationmark.circle")
                Spacer()
                let failed = model.Channels.reduce(0) { $0 + $1.Failed }
                Text("\(failed) 集").monospacedDigit()
                    .foregroundStyle(failed == 0 ? Color.secondary : .orange)
            }.font(.subheadline)
            if model.Capacity > 0 {
                Text("可用空间 \(fileSize(model.Free)) / \(fileSize(model.Capacity))")
                ProgressView(value: Double(max(0, model.Capacity - model.Free)), total: Double(model.Capacity))
                    .accessibilityLabel("已用空间")
            }
        } header: { Text("爬取管理").font(.headline).foregroundStyle(.primary) }
        Section {
            Button { confirm = "refresh" } label: { Label("抓取全部订阅", systemImage: "arrow.clockwise") }
            Button {
                if model.Paused { send("resume") } else { confirm = "pause" }
            } label: {
                Label(model.Paused ? "恢复历史补下载" : "暂停历史补下载",
                      systemImage: model.Paused ? "play.circle" : "pause.circle")
            }
        }.disabled(sending || problem != nil)
        Section {
            jobs("任务队列", model.Tasks ?? [])
            jobs("最近任务", model.Recent ?? [])
        }
    }

    private func matches(_ channel: Dashboard.Channel, _ state: Dashboard.Status?) -> Bool {
        guard query.isEmpty || (channel.Title + channel.ID).localizedCaseInsensitiveContains(query) else { return false }
        switch filter {
        case "": return true
        case "busy": return state?.Busy == true
        case "failed": return channel.Failed > 0
        case "off": return state?.Enabled == false
        default: return channel.Provider == filter
        }
    }

    private func jobs(_ title: String, _ jobs: [Dashboard.Job]) -> some View {
        DisclosureGroup("\(title)（\(jobs.count)）") {
            ForEach(jobs.indices, id: \.self) { idx in
                let job = jobs[idx]
                VStack(alignment: .leading, spacing: 5) {
                    Text(job.Title.displayText).lineLimit(2)
                    Text("\(job.Feed.displayText)  \(job.stage)").font(.caption).foregroundStyle(.secondary)
                    if job.Total > 0 { ProgressView(value: Double(job.Bytes), total: Double(job.Total)) }
                }
            }
        }
    }

    private func row(_ channel: Dashboard.Channel, _ state: Dashboard.Status?) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(channel.Title.displayText).font(.headline)
                Spacer()
                Button(state?.Enabled != true ? "已停用" : state?.Busy == true ? "抓取中" : "抓取") {
                    send("refresh", channel.ID)
                }
            }
            Text("\(channel.Provider)  \(channel.Ready)/\(channel.Total) 集，待处理 \(channel.Pending)")
                .font(.caption).foregroundStyle(.secondary)
            if channel.Failed > 0 {
                Button("重试失败的 \(channel.Failed) 集") { send("retry", channel.ID) }
                Text((channel.Errors?.joined(separator: "\n") ?? "").displayText).font(.caption).foregroundStyle(.orange)
            }
        }.buttonStyle(.borderless)
            .disabled(sending || problem != nil || state?.Enabled != true || state?.Busy == true)
    }

    private func load() async {
        requestID += 1
        let id = requestID
        do {
            let dashboard = try await Dashboard.fetch(path)
            guard id == requestID, !Task.isCancelled else { return }
            if model != dashboard { model = dashboard }
            lastLoaded = Date()
            if problem != nil { problem = nil }
        } catch {
            if id == requestID && !Task.isCancelled && problem == nil {
                problem = "无法获取管理数据，将自动重试"
            }
        }
    }

    private func send(_ action: String, _ feed: String? = nil) {
        guard !sending else { return }
        sending = true
        requestID += 1
        result = nil
        Task {
            do {
                var command = ["Action": action]
                command["Feed"] = feed
                let data = try await Server.data(path, body: JSONEncoder().encode(command), method: "POST")
                if action == "refresh" || action == "retry" {
                    let receipt = try JSONDecoder().decode(Dashboard.Receipt.self, from: data)
                    if receipt.accepted > 0 { changed = true }
                    result = receipt.accepted > 0 ? "请求已提交，请查看任务状态" : "订阅源正在处理或已停用"
                } else {
                    result = "请求已提交，请查看任务状态"
                }
                if visible { await load() }
            } catch {
                result = "请求未确认，请检查服务器状态"
            }
            sending = false
            // 提交后直接返回列表时，等服务器确认再刷新，不重发管理指令。
            if !visible { refreshIfChanged() }
        }
    }

    private func refreshIfChanged() {
        guard changed else { return }
        changed = false
        Task { await library.refreshManagedFeeds() }
    }
}
