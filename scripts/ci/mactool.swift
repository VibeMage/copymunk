// 旧系统检查用的小工具：发按键、读界面上的字、按按钮。只在 GitHub 的一次性机器上用，
// 那里运行作业的程序已经有「辅助功能」和「录屏」的授权。
//   trusted                       有没有辅助功能授权
//   key <键码> [cmd] [shift] …     发到最前面的程序
//   text <文字>
//   texts <pid>                   界面上所有的字，一行一个：角色<TAB>内容
//   press <pid> <名字>             按下名字一样的按钮或菜单项，没有就退出码 1，按不下去是 3
//   click <pid> <名字> [right]     用鼠标点它的正中间
//   quit <pid>                    请它正常退出，和 ⌘Q 走同一条路
//   windows <pid>                 屏幕上的窗口：编号 层级 x y 宽 高
import Cocoa

let args = CommandLine.arguments
guard args.count > 1 else { exit(2) }

func attribute(_ element: AXUIElement, _ name: String) -> Any? {
    var value: CFTypeRef?
    return AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success ? value : nil
}

func words(_ element: AXUIElement) -> [String] {
    ["AXTitle", "AXDescription", "AXValue", "AXHelp", "AXPlaceholderValue"].compactMap { attribute(element, $0) as? String }.filter { !$0.isEmpty }
}

func walk(_ element: AXUIElement, depth: Int = 0, _ visit: (AXUIElement, String) -> Bool) -> Bool {
    let role = attribute(element, "AXRole") as? String ?? ""
    if visit(element, role) { return true }
    guard depth < 40 else { return false }
    for child in attribute(element, "AXChildren") as? [AXUIElement] ?? [] where walk(child, depth: depth + 1, visit) {
        return true
    }
    return false
}

func roots(_ pid: String) -> [AXUIElement] {
    let app = AXUIElementCreateApplication(pid_t(pid) ?? 0)
    AXUIElementSetMessagingTimeout(app, 5)
    // 面板这类不进窗口列表的也要看到，所以两边都走
    let windows = attribute(app, "AXWindows") as? [AXUIElement] ?? []
    let children = (attribute(app, "AXChildren") as? [AXUIElement] ?? []).filter { child in
        !windows.contains { CFEqual($0, child) } && attribute(child, "AXRole") as? String != "AXMenuBar"
    }
    return windows + children
}

func find(_ pid: String, _ name: String) -> AXUIElement? {
    let pressable: Set = ["AXButton", "AXMenuItem", "AXRadioButton", "AXCheckBox", "AXPopUpButton", "AXMenuButton"]
    var exact: AXUIElement?, loose: AXUIElement?
    for root in roots(pid) {
        _ = walk(root) { element, role in
            guard pressable.contains(role) else { return false }
            let own = words(element)
            if own.contains(name) { exact = element; return true }
            if loose == nil, own.contains(where: { $0.hasPrefix(name) }) { loose = element }
            return false
        }
        if exact != nil { break }
    }
    if exact == nil, loose == nil {
        // SwiftUI 的按钮有时把字放在里面的文本上
        for root in roots(pid) {
            _ = walk(root) { element, role in
                guard pressable.contains(role) else { return false }
                var hit = false
                _ = walk(element) { inner, _ in hit = words(inner).contains { $0.hasPrefix(name) }; return hit }
                if hit { loose = element }
                return hit
            }
            if loose != nil { break }
        }
    }
    return exact ?? loose
}

func post(_ code: CGKeyCode, _ flags: CGEventFlags, text: String? = nil) {
    for down in [true, false] {
        guard let event = CGEvent(keyboardEventSource: CGEventSource(stateID: .hidSystemState), virtualKey: code, keyDown: down) else { return }
        event.flags = flags
        if let text {
            let units = Array(text.utf16)
            event.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
        }
        event.post(tap: .cghidEventTap)
        usleep(40_000)
    }
}

switch args[1] {
case "trusted":
    print(AXIsProcessTrusted() ? "yes" : "no")
case "key":
    guard args.count > 2, let code = CGKeyCode(args[2]) else { exit(2) }
    var flags: CGEventFlags = []
    for name in args.dropFirst(3) {
        switch name {
        case "cmd": flags.insert(.maskCommand)
        case "shift": flags.insert(.maskShift)
        case "opt": flags.insert(.maskAlternate)
        case "ctrl": flags.insert(.maskControl)
        default: exit(2)
        }
    }
    post(code, flags)
case "text":
    for character in args[2] { post(0, [], text: String(character)) }
case "texts":
    for root in roots(args[2]) {
        _ = walk(root) { element, role in
            for word in words(element) { print("\(role)\t\(word.replacingOccurrences(of: "\n", with: " "))") }
            return false
        }
    }
case "press":
    guard let element = find(args[2], args[3]) else { exit(1) }
    // 按下去就弹出模态框的按钮，要等框关掉才回话，这里会报超时，其实已经按到了
    let result = AXUIElementPerformAction(element, "AXPress" as CFString)
    print("press \(result.rawValue)")
    exit(result == .success || result == .cannotComplete ? 0 : 3)
case "click":
    guard let element = find(args[2], args[3]),
          let rawPosition = attribute(element, "AXPosition"), let rawSize = attribute(element, "AXSize") else { exit(1) }
    var position = CGPoint.zero, size = CGSize.zero
    AXValueGetValue(rawPosition as! AXValue, .cgPoint, &position)
    AXValueGetValue(rawSize as! AXValue, .cgSize, &size)
    let point = CGPoint(x: position.x + size.width / 2, y: position.y + size.height / 2)
    let right = args.count > 4 && args[4] == "right"
    let kinds: [CGEventType] = [.mouseMoved, right ? .rightMouseDown : .leftMouseDown, right ? .rightMouseUp : .leftMouseUp]
    for kind in kinds {
        CGEvent(mouseEventSource: nil, mouseType: kind, mouseCursorPosition: point, mouseButton: right ? .right : .left)?
            .post(tap: .cghidEventTap)
        usleep(80_000)
    }
case "quit":
    exit(NSRunningApplication(processIdentifier: pid_t(args[2]) ?? 0)?.terminate() == true ? 0 : 1)
case "windows":
    let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
    for window in list where (window[kCGWindowOwnerPID as String] as? Int) == Int(args[2]) {
        let bounds = window[kCGWindowBounds as String] as? [String: Double] ?? [:]
        let numbers = ["X", "Y", "Width", "Height"].map { String(Int(bounds[$0] ?? 0)) }.joined(separator: " ")
        print("\(window[kCGWindowNumber as String] ?? 0) \(window[kCGWindowLayer as String] ?? 0) \(numbers)")
    }
default:
    exit(2)
}
