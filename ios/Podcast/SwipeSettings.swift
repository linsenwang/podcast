import SwiftUI

enum SwipeTint: String, CaseIterable {
    case automatic, red, orange, yellow, green, mint, teal, cyan, blue, indigo, purple, pink, brown, gray

    var title: String {
        switch self {
        case .automatic: return "默认颜色"
        case .red: return "红色"
        case .orange: return "橙色"
        case .yellow: return "黄色"
        case .green: return "绿色"
        case .mint: return "薄荷绿"
        case .teal: return "蓝绿色"
        case .cyan: return "青色"
        case .blue: return "蓝色"
        case .indigo: return "靛蓝色"
        case .purple: return "紫色"
        case .pink: return "粉色"
        case .brown: return "棕色"
        case .gray: return "灰色"
        }
    }

    func color(default fallback: Color) -> Color {
        switch self {
        case .automatic: return fallback
        case .red: return .red
        case .orange: return .orange
        case .yellow: return .yellow
        case .green: return .green
        case .mint: return .mint
        case .teal: return .teal
        case .cyan: return .cyan
        case .blue: return .blue
        case .indigo: return .indigo
        case .purple: return .purple
        case .pink: return .pink
        case .brown: return .brown
        case .gray: return .gray
        }
    }
}

protocol SwipeChoice: RawRepresentable, CaseIterable, Hashable where RawValue == String {
    static var none: Self { get }
    static var key: String { get }
    static var defaults: SwipeLayout<Self> { get }
    func label(active: Bool) -> Label<Text, Image>
    var defaultColor: Color { get }
}

extension SwipeChoice {
    var label: Label<Text, Image> { label(active: false) }
}

// 侧滑按钮和设置菜单共用同一组文字与图标。
enum SwipeLabels {
    static func single(_ verb: String, active: Bool) -> Label<Text, Image> {
        Label((active ? "未" : "已") + verb, systemImage: active ? "arrow.uturn.backward" : "checkmark.circle.fill")
    }

    static func all(_ verb: String) -> Label<Text, Image> {
        Label { Text("全部已" + verb) } icon: { Image(uiImage: stackedChecks) }
    }

    static func toggle(_ title: String, symbol: String, active: Bool) -> Label<Text, Image> {
        Label(active ? "取消" + title : title, systemImage: symbol + (active ? ".slash.fill" : ".fill"))
    }

    // 两个勾沿同一条竖轴堆叠，模板图跟随按钮的前景色。
    private static let stackedChecks: UIImage = {
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 22, height: 22))
        return renderer.image { _ in
            let path = UIBezierPath()
            path.lineWidth = 2.5
            path.lineCapStyle = .round
            path.lineJoinStyle = .round
            for offset: CGFloat in [0, 8.5] {
                path.move(to: CGPoint(x: 3, y: 6 + offset))
                path.addLine(to: CGPoint(x: 8.5, y: 11.5 + offset))
                path.addLine(to: CGPoint(x: 19, y: 2 + offset))
            }
            path.stroke()
        }.withRenderingMode(.alwaysTemplate)
    }()
}

struct SwipeSlot<Action: SwipeChoice>: Equatable {
    let action: Action
    var tint = SwipeTint.automatic
    var color: Color { tint.color(default: action.defaultColor) }
}

struct SwipeLayout<Action: SwipeChoice>: RawRepresentable, Equatable {
    var left: [SwipeSlot<Action>]
    var right: [SwipeSlot<Action>]

    init(left: [Action], right: [Action]) {
        func slots(_ actions: [Action]) -> [SwipeSlot<Action>] {
            (0..<3).map { SwipeSlot(action: actions.indices.contains($0) ? actions[$0] : .none) }
        }
        self.left = slots(left)
        self.right = slots(right)
    }

    // 沿用原有六个操作的存储格式，只有自选颜色才追加色名。
    var rawValue: String {
        (left + right).map {
            $0.action.rawValue + ($0.tint == .automatic ? "" : ":" + $0.tint.rawValue)
        }.joined(separator: ",")
    }

    init?(rawValue: String) {
        let slots = rawValue.components(separatedBy: ",")
        guard slots.count == 6 else { return nil }
        var buttons: [SwipeSlot<Action>] = []
        for slot in slots {
            let parts = slot.components(separatedBy: ":")
            guard let action = Action(rawValue: parts[0]) else { return nil }
            let tint = parts.count == 2 ? SwipeTint(rawValue: parts[1]) : nil
            buttons.append(SwipeSlot(action: action, tint: tint ?? .automatic))
        }
        left = Array(buttons.prefix(3))
        right = Array(buttons.suffix(3))
    }
}

struct SwipeSettings<Action: SwipeChoice>: View {
    let title: String
    @AppStorage private var layout: SwipeLayout<Action>

    init(_ title: String, for action: Action.Type) {
        self.title = title
        _layout = AppStorage(wrappedValue: action.defaults, action.key)
    }

    var body: some View {
        Form {
            buttons("左侧按钮（向右滑）", actions: $layout.left, id: "left")
            buttons("右侧按钮（向左滑）", actions: $layout.right, id: "right")
            Section {
                Button("恢复默认") { layout = Action.defaults }.disabled(layout == Action.defaults)
            } footer: {
                Text("每侧最多 3 个按钮，从屏幕边缘向内排列。短滑展开按钮，滑到底执行最外侧的操作。\n\n两侧可以选择相同的操作。选「无」可隐藏按钮，轻点色块可更换颜色。")
            }
        }
        .navigationTitle(title).navigationBarTitleDisplayMode(.inline)
        .reservingMiniPlayer()
    }

    private func buttons(_ title: String, actions: Binding<[SwipeSlot<Action>]>, id: String) -> some View {
        Section(title) {
            ForEach(0..<3) { index in
                let slot = actions[index]
                let identifier = "swipe.\(id).\(index)"
                let selection = Binding(get: { slot.wrappedValue.action }, set: { action in
                    var values = actions.wrappedValue
                    // 同侧交换操作时颜色跟着移动，另一侧的同名操作可以单独设色。
                    if action != .none, let other = values.firstIndex(where: { $0.action == action }) {
                        values.swapAt(index, other)
                    } else {
                        values[index] = SwipeSlot(action: action)
                    }
                    actions.wrappedValue = values
                })
                HStack(spacing: 12) {
                    Picker("按钮 \(index + 1)", selection: selection) {
                        ForEach(Array(Action.allCases), id: \.self) { action in
                            action.label.tag(action)
                        }
                    }
                    .pickerStyle(.menu)
                    .accessibilityIdentifier(identifier)
                    Divider().frame(height: 22)
                    colorMenu(slot, index: index)
                        .accessibilityIdentifier(identifier + ".color")
                }
                .buttonStyle(.borderless)
            }
        }
    }

    private func colorMenu(_ slot: Binding<SwipeSlot<Action>>, index: Int) -> some View {
        let button = slot.wrappedValue
        return Menu {
            Picker("按钮颜色", selection: slot.tint) {
                ForEach(SwipeTint.allCases, id: \.self) { tint in
                    menuLabel(tint.title, systemImage: "circle.fill",
                              color: UIColor(tint.color(default: button.action.defaultColor))).tag(tint)
                }
            }.pickerStyle(.inline)
        } label: {
            HStack(spacing: 5) {
                Circle().fill(button.color).frame(width: 23, height: 23)
                Image(systemName: "chevron.up.chevron.down").font(.caption).foregroundStyle(.secondary)
            }.frame(minWidth: 44, minHeight: 32).contentShape(Rectangle())
        }
        .accessibilityLabel("按钮 \(index + 1) 颜色")
        .accessibilityValue(button.tint.title)
        .disabled(button.action == .none)
        .opacity(button.action == .none ? 0.3 : 1)
    }
}
