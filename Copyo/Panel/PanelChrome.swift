import AppKit
import SwiftUI

// 面板里反复出现的小件：玻璃外壳、键帽、提示、筛选胶囊、空态插画、弹出菜单、Pinboard 色点。
// 数值取自 art/macos-design/2026-09-27/gen_v2.py，令牌在 CopyoTheme.Dense。

// MARK: - 玻璃

/// 面板、预览窗、轻提示共用的玻璃外壳（第八节第 32(c) 条）：macOS 26 起用系统玻璃，
/// 14–25 用 NSVisualEffectView；设计稿那组 rgba 只是视觉目标。减弱透明度时一律降级成实色（第 24 条）。
struct GlassBackground: View {
    var cornerRadius: CGFloat
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        Group {
            if reduceTransparency {
                shape.fill(CopyoTheme.glassSolid)
            } else if #available(macOS 26.0, *) {
                Color.clear.glassEffect(.regular, in: shape)
            } else {
                VisualEffectView(material: .popover, blendingMode: .behindWindow)
                    .clipShape(shape)
            }
        }
        .overlay(shape.strokeBorder(CopyoTheme.glassRing, lineWidth: 0.5))
    }
}

// MARK: - 键帽与提示

struct KeyCap: View {
    let text: String
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        Text(verbatim: text.leftToRightIsolated)
            .font(CopyoTheme.Dense.Font.keycap)
            // 增强对比度时 meta 一档提到 label（第八节第 24 条）
            .foregroundStyle(contrast == .increased ? CopyoTheme.label : CopyoTheme.labelMeta)
            .padding(.horizontal, 5)
            .frame(minWidth: 20, minHeight: 20)
            .background(CopyoTheme.fill2, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
    }
}

extension String {
    /// 键位串（`⌘⌫`、`⇧↩`、`⌘1–9`）全是中性字符，阿拉伯语等 RTL 界面里会被双向算法倒排成
    /// `⌫⌘`、`9–1⌘`。包一层 LRI…PDI 让它按书写顺序显示，外面的 RTL 布局照常镜像
    var leftToRightIsolated: String { "\u{2066}\(self)\u{2069}" }
}

/// 底部提示条的一项：键帽 + 说明
struct KeyHint: View {
    let keys: String
    let label: String

    var body: some View {
        HStack(spacing: 5) {
            KeyCap(text: keys)
            Text(label)
                .font(CopyoTheme.Dense.Font.hint)
                .foregroundStyle(CopyoTheme.labelSecondary)
        }
    }
}

// MARK: - 胶囊

/// 筛选胶囊（26 高、圆角 8）。选中是实心 accent + 白字；未选中 fill 底，悬停换 fill2（第 7 条）。
struct FilterChip: View {
    let title: String
    var isOn = false
    var showsChevron = false
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Text(title)
                    .font(.system(size: 12, weight: isOn ? .semibold : .medium))
                    .lineLimit(1)
                if showsChevron {
                    // 画板 CHEV_I 11pt、线宽 1.8 → .semibold（5.2 表「Pinboard 胶囊的下拉箭头」行；gen_v2.py:212）
                    Image(systemName: "chevron.down")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(isOn ? Color.white.opacity(0.85) : CopyoTheme.labelSecondary)
                }
            }
            .foregroundStyle(isOn ? Color.white : CopyoTheme.label)
            .padding(.leading, 11)
            .padding(.trailing, showsChevron ? 9 : 11)
            .frame(height: CopyoTheme.Dense.chipHeight)
            .background(background, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .clipCardPointer()   // 4.3：胶囊是可点元素，手型光标
        .accessibilityAddTraits(isOn ? .isSelected : [])
    }

    private var background: Color {
        if isOn { return CopyoTheme.accent }
        return hovering ? CopyoTheme.fill2 : CopyoTheme.fill
    }
}

/// 顶栏右侧 32 × 32 的图标按钮（同步格、齿轮）
struct PanelIconButton<Icon: View>: View {
    let help: String
    let action: () -> Void
    @ViewBuilder let icon: () -> Icon
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            icon()
                .frame(width: 32, height: 32)
                .background(hovering ? CopyoTheme.fill : Color.clear,
                            in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .clipCardPointer()
        .help(help)
        .accessibilityLabel(help)
    }
}

// MARK: - 空态插画

/// 空态插画：骨白卡 + 红蓝错位套印 + 三条墨色内容条（gen_v2.py 的 PLATE）。
/// macOS 上品牌红蓝只出现在 App 图标与这里（第八节第 27 条）。
struct EmptyPlate: View {
    var body: some View {
        ZStack(alignment: .topLeading) {
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .fill(CopyoTheme.Brand.bone)
                .frame(width: 96, height: 96)
                .shadow(color: .black.opacity(0.12), radius: 12, y: 8)
            RoundedRectangle(cornerRadius: 2)
                .fill(CopyoTheme.Brand.red.opacity(0.9))
                .frame(width: 52, height: 8)
                .offset(x: 20, y: 24)
            RoundedRectangle(cornerRadius: 2)
                .fill(CopyoTheme.Brand.blue.opacity(0.85))
                .frame(width: 52, height: 8)
                .offset(x: 24, y: 28)
                .blendMode(.multiply)
            bar(width: 36, y: 52)
            bar(width: 52, y: 64)
            bar(width: 24, y: 76)
        }
        .frame(width: 96, height: 96, alignment: .topLeading)
        .compositingGroup()
        .accessibilityHidden(true)
    }

    private func bar(width: CGFloat, y: CGFloat) -> some View {
        RoundedRectangle(cornerRadius: 4)
            .fill(CopyoTheme.Brand.ink)
            .frame(width: width, height: 8)
            .offset(x: 22, y: y)
    }
}

// MARK: - 弹出菜单

/// 用闭包驱动的 NSMenu。⌘P、悬停动作簇的图钉、Pinboard 胶囊都要在某个点弹一张菜单，
/// SwiftUI 的 `Menu` 没法由键盘触发，也没法指定弹出位置。
/// 菜单在本进程里跟踪鼠标，不会让面板失去 key，所以不需要任何「抑制自动收起」的补丁。
@MainActor
final class PopupMenu: NSObject {
    enum Entry {
        /// `image` 优先于 `symbol`：Pinboard 行前的色点是预先画好的 NSImage（PinboardSwatch）
        case item(title: String, symbol: String? = nil, image: NSImage? = nil, checked: Bool = false,
                  destructive: Bool = false, action: () -> Void)
        case separator
    }

    private var actions: [() -> Void] = []

    /// - Parameter screenPoint: 菜单左上角的屏幕坐标
    static func show(_ entries: [Entry], at screenPoint: NSPoint) {
        let owner = PopupMenu()
        let menu = NSMenu()
        menu.autoenablesItems = false
        for entry in entries {
            switch entry {
            case .separator:
                menu.addItem(.separator())
            case let .item(title, symbol, image, checked, destructive, action):
                let item = NSMenuItem(title: title, action: #selector(run(_:)), keyEquivalent: "")
                item.target = owner
                item.tag = owner.actions.count
                owner.actions.append(action)
                item.state = checked ? .on : .off
                if let image {
                    item.image = image
                } else if let symbol {
                    item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
                }
                // 链接 macOS 27 SDK 后 NSMenu 默认把菜单项图片全部藏起来（AppKit 头文件 preferredImageVisibility 一节），
                // Pinboard 色点和「新建 Pinboard…」的加号都不见了。第 22 条要菜单项带图标，右键菜单也一直带着，这里显式要回来。
                // Xcode 26 的 SDK 里没有这个属性，但用它编出来的 App 在 macOS 27 上照样会藏 SF Symbol 图标，只能按名字去设
                #if compiler(>=6.4)
                if #available(macOS 27, *), item.image != nil {
                    item.preferredImageVisibility = .visible
                }
                #else
                if item.image != nil, item.responds(to: NSSelectorFromString("setPreferredImageVisibility:")) {
                    // 1 = NSMenuItemImageVisibilityVisible（macOS 27 SDK 的 NSMenuItem.h）
                    item.setValue(1, forKey: "preferredImageVisibility")
                }
                #endif
                if destructive {
                    item.attributedTitle = NSAttributedString(string: title,
                                                              attributes: [.foregroundColor: NSColor.systemRed])
                }
                menu.addItem(item)
            }
        }
        // popUp 是同步跟踪的，返回时 owner 仍被这个栈帧持有
        menu.popUp(positioning: nil, at: screenPoint, in: nil)
        withExtendedLifetime(owner) {}
    }

    @objc private func run(_ sender: NSMenuItem) {
        actions[sender.tag]()
    }
}

// MARK: - Pinboard 色点

/// 卡片右键子菜单里每个 Pinboard 行前的色点：15 × 15 的图标位里居中一块 10 × 10、圆角 3 的色块
/// （第八节第 22 条；4.4.1 序 3；5.2.2「子菜单 · 各 Pinboard 行」；gen_v2.py:356-361）。
/// NSMenu 没法给 SF Symbol 任意着色，只能预先画成 NSImage，且不能是 template，否则会被菜单染成文字色。
///
/// 色取 `Pinboard.colorHex`；为空或解析不了时回退 accent `#0A84FF`，与 iOS `PinboardAppearance.defaultColorHex`
/// 同一个值，两端给同一个板画同一种色。**待设计**：回退色取什么、新建时默认分配什么色（03c 没有选色步骤），
/// design-spec 5.2.2 / 2.1 仍是设计未定，定了之后改这里（Mac 端新建时目前不写 colorHex）。
/// ⌘P / 动作簇图钉弹出的列表、Pinboard 胶囊下拉也用这一枚（维护者 2026-10-23 定：三处 Pinboard 列表长得一样，4.1.6）。
@MainActor
enum PinboardSwatch {
    /// 按 colorHex 缓存：菜单每次弹出都会重建，板数很少，画一次就够
    private static var cache: [String: NSImage] = [:]

    static func image(colorHex: String?) -> NSImage {
        let key = colorHex ?? ""
        if let cached = cache[key] { return cached }
        let color = CopyoTheme.uiColor(hexString: colorHex) ?? CopyoTheme.accentUI
        let image = NSImage(size: NSSize(width: 15, height: 15), flipped: false) { bounds in
            let swatch = NSRect(x: bounds.midX - 5, y: bounds.midY - 5, width: 10, height: 10)
            color.setFill()
            NSBezierPath(roundedRect: swatch, xRadius: 3, yRadius: 3).fill()
            return true
        }
        image.isTemplate = false
        cache[key] = image
        return image
    }
}
