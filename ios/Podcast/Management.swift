import SwiftUI

private struct Dashboard: Decodable {
    struct Channel: Decodable {
        let ID, Title, Provider: String
        let Ready, Total, Pending, Failed: Int
        let Errors: [String]?
    }
    struct Status: Decodable { let Enabled, Busy: Bool }
    struct Job: Decodable {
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
}

struct Management: View {
    @EnvironmentObject private var library: Library
    @State private var model: Dashboard?
    @State private var problem: String?
    @State private var result: String?
    @State private var sending = false
    @State private var query = ""
    @State private var confirm: String?
    @State private var filter = ""
    @State private var changed = false
    private let path = "feeds/api/dashboard"

    var body: some View {
        List {
            if let problem {
                Label(problem, systemImage: "wifi.exclamationmark").foregroundStyle(.orange)
            }
            if let result { Text(result).font(.subheadline).foregroundStyle(.secondary) }
            if let model {
                Section("服务器") {
                    if model.Capacity > 0 {
                        Text("可用空间 \(fileSize(model.Free)) / \(fileSize(model.Capacity))")
                        ProgressView(value: Double(model.Capacity - model.Free), total: Double(model.Capacity))
                    }
                    Button("抓取全部订阅") { confirm = "refresh" }
                    Button(model.Paused ? "恢复历史补下载" : "暂停历史补下载") {
                        if model.Paused { send("resume") } else { confirm = "pause" }
                    }
                }.disabled(sending || problem != nil)
                Section {
                    jobs("任务队列", model.Tasks ?? [])
                    jobs("最近任务", model.Recent ?? [])
                }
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
                    ForEach(model.Channels.filter { matches($0, model.State[$0.ID]) }, id: \.ID) { channel in
                        row(channel, model.State[channel.ID])
                    }
                } header: { Text("订阅源（\(model.Channels.count)）") }
            } else if problem == nil { ProgressView("正在读取订阅源…") }
        }
        .navigationTitle("订阅管理").navigationBarTitleDisplayMode(.inline)
        .searchable(text: $query, prompt: "搜索名称或 ID")
        .confirmationDialog(confirm == "pause" ? "暂停服务器的历史补下载？" : "请求抓取所有已启用的订阅源？",
                            isPresented: Binding(get: { confirm != nil }, set: { if !$0 { confirm = nil } }),
                            titleVisibility: .visible) {
            if let action = confirm { Button("确认") { send(action, action == "refresh" ? "*" : nil) } }
        }
        .task {
            while !Task.isCancelled {
                if !sending { await load() }
                try? await Task.sleep(nanoseconds: 5_000_000_000)
            }
        }
        .onDisappear { if changed { Task { await library.refresh(force: false) } } }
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
        do {
            model = try JSONDecoder().decode(Dashboard.self, from: await Server.data(path))
            problem = nil
        } catch { if !Task.isCancelled { problem = "无法获取管理数据，正在重试" } }
    }

    private func send(_ action: String, _ feed: String? = nil) {
        guard !sending else { return }
        sending = true
        Task {
            do {
                var command = ["Action": action]
                command["Feed"] = feed
                _ = try await Server.data(path, body: JSONEncoder().encode(command), method: "POST")
                changed = true
                result = "请求已提交，请查看任务状态"
            } catch { result = "请求未确认，请检查服务器状态" }
            await load()
            sending = false
        }
    }
}
