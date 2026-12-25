import UIKit
import XCTest

/// 旧系统检查的关键流程。由 `scripts/ci/old-systems-build-ios.sh` 临时拷进 `CopyoIOSUITests/` 编译，
/// 由 `scripts/ci/old_systems_ios.py` 一条一条地跑，每条之前 App 都是刚装好的（升级那两条除外）。
///
/// 走的是**真实库**，不带 `-demoData`。一步没过不停下来，接着做下一步：来回一趟要一个多小时，要一次看全。
/// 每一步的结果写进 `OLDSYS_DIR/steps.jsonl`，截图写进 `OLDSYS_DIR/shots/`。
/// 剪贴板由宿主机用 `simctl pbcopy` 放，通过 `OLDSYS_DIR/cmd/` 里的文件传话。
final class OldSystemChecks: XCTestCase {
    private let app = XCUIApplication(bundleIdentifier: "dev.vibemage.Copyo")
    private let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
    private let safari = XCUIApplication(bundleIdentifier: "com.apple.mobilesafari")
    private let env = ProcessInfo.processInfo.environment

    private var folder: String { env["OLDSYS_DIR"] ?? NSTemporaryDirectory() }
    private var isPad: Bool { env["OLDSYS_PAD"] == "1" }

    private var issues: [String] = []
    private var notes: [String] = []
    private var shotNumber = 0

    private let alpha = "Alpha note for the check"
    private let beta = "Beta address for the check"
    private let gamma = "Gamma order for the check"

    override func setUp() {
        continueAfterFailure = true
        app.launchArguments = ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
    }

    /// XCUITest 自己报的错（点不到、找不到）不会抛出来，记在这里，算到当前这一步头上
    override func record(_ issue: XCTIssue) {
        issues.append(issue.compactDescription)
        super.record(issue)
    }

    // MARK: - 主流程

    func testCoreFlow() {
        app.launch()
        finishOnboarding()
        step("empty-history") {
            try self.need(self.app.staticTexts["No clips yet"], "空历史的说明")
        }
        step("save-text") {
            for text in [self.alpha, self.beta, self.gamma] { try self.save(text) }
        }
        step("tap-to-copy") {
            try self.card(self.alpha).tap()
            self.pause(1.5)
            let copied = self.host("pbpaste") ?? "(没读到)"
            guard copied == self.alpha else { throw Missing("点了卡片，剪贴板里是「\(copied)」") }
        }
        step("search") {
            let field = self.isPad ? self.app.textFields["Search"].firstMatch : self.app.searchFields.firstMatch
            try self.need(field, "搜索框")
            field.tap()
            self.pause(1)
            field.typeText("Beta")
            self.pause(1.5)
            self.shoot("search-typed")
            try self.need(self.cards(self.beta).firstMatch, "搜得到的那张")
            guard !self.cards(self.alpha).firstMatch.exists else { throw Missing("搜 Beta 时 Alpha 还在") }
        }
        step("search-close") {
            try self.closeSearch()
            try self.need(self.cards(self.alpha).firstMatch, "关掉搜索后的整个列表")
        }
        step("pin-to-new-pinboard") {
            try self.pinToNewBoard(self.beta, board: "Checks")
        }
        step("open-pinboard") {
            try self.goPinboard("Checks")
            try self.need(self.cards(self.beta).firstMatch, "Pinboard 里的那张")
        }
        step("back-to-history") {
            if !self.isPad { try self.back(from: "Checks") }
            try self.goHistory()
            try self.need(self.cards(self.alpha).firstMatch, "历史里的卡片")
        }
        step("open-detail") {
            try self.openDetail(self.alpha)
            self.pause(1)
            self.shoot("detail")
            try self.back(from: "Text")
            try self.need(self.cards(self.alpha).firstMatch, "返回后的历史")
        }
        step("delete-from-menu") {
            try self.longPress(self.gamma)
            try self.tapButton("Delete")
            try self.gone(self.gamma)
        }
        step("delete-from-detail") {
            try self.openDetail(self.alpha)
            try self.tapButton("Delete")
            let confirm = self.app.alerts.buttons["Delete"]
            try self.need(confirm, "删除前的确认框")
            self.shoot("delete-confirm")
            confirm.tap()
            self.pause(1.5)
            try self.gone(self.alpha)
            try self.need(self.cards(self.beta).firstMatch, "没被删的那张")
        }
        step("relaunch-keeps-history") {
            self.app.terminate()
            self.app.launch()
            try self.need(self.cards(self.beta).firstMatch, "重开后的历史", timeout: 20)
            guard !self.cards(self.alpha).firstMatch.exists else { throw Missing("删掉的那条重开后又回来了") }
        }
        settingsPages()
        step("clear-history") {
            try self.goHistory()
            try self.save("Delta to be cleared")
            try self.goSettings()
            try self.reveal("Clear History").tap()
            let clear = self.app.buttons["Clear"].firstMatch
            try self.need(clear, "清空历史的确认")
            self.pause(1)
            self.shoot("clear-confirm")
            clear.tap()
            self.pause(1)
            try self.goHistory()
            try self.gone("Delta to be cleared")
            try self.need(self.cards(self.beta).firstMatch, "固定过的那条应该留着")
        }
        finished()
    }

    private func settingsPages() {
        step("settings-open") {
            try self.goSettings()
            try self.need(self.app.navigationBars["Settings"], "设置页标题")
        }
        for title in ["How Copymunk Saves Clips", "Quick Save", "Allow Paste from Other Apps", "About"] {
            step("settings-" + title.lowercased().replacingOccurrences(of: " ", with: "-")) {
                try self.goSettings()
                try self.reveal(title).tap()
                try self.need(self.app.navigationBars[title], "「\(title)」页")
                self.pause(0.8)
                self.shoot("page-" + title.lowercased().replacingOccurrences(of: " ", with: "-"))
                try self.back(from: title)
                try self.need(self.app.navigationBars["Settings"], "返回后的设置页")
            }
        }
        step("settings-history-limit") {
            try self.goSettings()
            try self.chooseLimit("300 items")
        }
        step("settings-system-search-switch") {
            try self.goSettings()
            _ = try self.flip("Show Clips in System Search")
            self.pause(1.5)
            _ = try self.flip("Show Clips in System Search")
        }
    }

    // MARK: - 长按菜单

    /// 演示数据下长按一张卡片，浅色深色各拍一张。`-demoScreen history-menu` 自己不会弹出菜单，只能真的去按
    func testCardMenu() {
        for theme in ["light", "dark"] {
            app.launchArguments = ["-demoData", "-skipOnboarding", "-localOnly", "-demoTheme", theme,
                                   "-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
            app.launch()
            step("history-menu-\(theme)") {
                try self.longPress("verification code is 482913")
                for label in ["Preview", "Open Details", "Pin to…", "Delete"] {
                    try self.need(self.app.buttons[label].firstMatch, "菜单里的「\(label)」")
                }
            }
        }
        finished()
    }

    // MARK: - 粘贴授权

    func testPasteAllow() { checkPaste(allow: true); finished() }
    func testPasteDeny() { checkPaste(allow: false); finished() }

    /// 系统的「允许粘贴」框弹不弹，和内容是谁放进剪贴板的有关，挨个试到弹出来为止。
    /// 都不弹不算 App 的错，如实记下。但没弹框时也得存下来或者出横幅，两样都没有就是漏掉了
    private func checkPaste(allow: Bool) {
        let name = allow ? "paste-allow" : "paste-deny"
        app.launch()
        finishOnboarding()
        var prompted = false
        var asked = ""
        for source in ["host", "runner", "safari"] where !prompted {
            step("\(name)-\(source)") {
                var text = "Paste check from \(source)"
                switch source {
                case "host":
                    XCUIDevice.shared.press(.home)
                    self.pause(1)
                    try self.copyOnHost(text)
                case "runner":
                    XCUIDevice.shared.press(.home)
                    self.pause(1)
                    UIPasteboard.general.string = text
                default:
                    text = "Tram 28"
                    try self.copyInSafari()
                }
                self.pause(1)
                self.app.activate()
                guard let button = self.pasteButton(allow: allow, timeout: 10) else {
                    let landed = self.cards(text).firstMatch.waitForExistence(timeout: 5)
                    let banner = self.app.staticTexts["New clipboard content"].exists
                    guard landed || banner else { throw Missing("没有弹框，没存下来，也没有横幅") }
                    self.notes.append("没有弹框；\(landed ? "直接存下了" : "没存，出了横幅")")
                    return
                }
                prompted = true
                asked = text
                self.shoot("\(name)-prompt")
                self.saveTree(self.springboard, "\(name)-prompt")
                button.tap()
                self.pause(1.5)
                if allow {
                    try self.need(self.cards(text).firstMatch, "点「允许」后存下的卡片")
                } else {
                    try self.need(self.app.staticTexts["New clipboard content"], "点「不允许」后的横幅")
                    guard !self.cards(text).firstMatch.exists else { throw Missing("点了「不允许」还是存下了") }
                }
            }
        }
        write(name: "\(name)-prompt-seen", status: prompted ? "pass" : "blocked",
              note: prompted ? "" : "三种来源都没弹出系统的授权框", shot: nil)
        guard prompted, !allow else { return }
        step("paste-deny-not-asked-again") {
            XCUIDevice.shared.press(.home)
            self.pause(1.5)
            self.app.activate()
            guard self.pasteButton(allow: true, timeout: 5) == nil else { throw Missing("同一份内容又问了一次") }
        }
        step("paste-deny-banner-paste") {
            try self.tapButton("Paste")
            try self.need(self.cards(asked).firstMatch, "点横幅上的「粘贴」之后存下的卡片")
        }
    }

    private func pasteButton(allow: Bool, timeout: TimeInterval) -> XCUIElement? {
        // 「不允许」在有的系统上写作 Don’t，用的是弯引号，所以不写死
        let format = allow ? "label == 'Allow Paste'" : "label BEGINSWITH 'Don' AND label CONTAINS 'Allow Paste'"
        let button = springboard.buttons.matching(NSPredicate(format: format)).firstMatch
        return button.waitForExistence(timeout: timeout) ? button : nil
    }

    // MARK: - 升级

    /// 在旧版里跑
    func testUpgradeSeed() {
        app.launch()
        finishOnboarding()
        step("upgrade-seed-save") {
            for text in [self.alpha, self.beta, self.gamma] { try self.save(text) }
        }
        step("upgrade-seed-pin") { try self.pinToNewBoard(self.beta, board: "Keep") }
        step("upgrade-seed-setting") {
            try self.goSettings()
            try self.chooseLimit("300 items")
        }
        step("upgrade-seed-home") {
            // 退到后台等一下，让设置落盘
            XCUIDevice.shared.press(.home)
            self.pause(3)
        }
        app.terminate()
        finished()
    }

    /// 盖着装上新版之后跑
    func testUpgradeVerify() {
        app.launch()
        step("upgrade-history-kept") {
            guard !self.app.buttons["Continue"].waitForExistence(timeout: 4) else { throw Missing("升级后又出了引导页") }
            for text in [self.alpha, self.beta, self.gamma] {
                try self.need(self.cards(text).firstMatch, "升级前存的「\(text)」", timeout: 15)
            }
        }
        step("upgrade-pin-kept") {
            let pinned = self.app.buttons.matching(
                NSPredicate(format: "label CONTAINS %@ AND label CONTAINS 'Pinned'", self.beta)).firstMatch
            try self.need(pinned, "带着「Pinned」的那张")
            try self.goPinboard("Keep")
            try self.need(self.cards(self.beta).firstMatch, "Pinboard 里的那张")
        }
        step("upgrade-setting-kept") {
            try self.goSettings()
            let row = try self.reveal("History Limit")
            let text = row.label + " " + String(describing: row.value ?? "")
            guard text.contains("300") else { throw Missing("历史上限写着「\(text)」") }
        }
        step("upgrade-save-new") {
            try self.goHistory()
            try self.save("Epsilon after the upgrade")
        }
        finished()
    }

    // MARK: - 界面动作

    private func finishOnboarding() {
        for page in 1...3 {
            step("onboarding-\(page)") {
                let button = self.app.buttons[page < 3 ? "Continue" : "Get Started"]
                try self.need(button, "引导页的按钮", timeout: 20)
                self.pause(0.8)
                self.shoot("onboarding-page-\(page)")
                button.tap()
                self.pause(1)
            }
        }
    }

    /// 从后台把一段文字存进来，弹框就点允许，出横幅就点横幅上的粘贴
    private func save(_ text: String) throws {
        XCUIDevice.shared.press(.home)
        pause(1)
        try copyOnHost(text)
        app.activate()
        if let allow = pasteButton(allow: true, timeout: 6) {
            allow.tap()
            if !notes.contains("弹框点了允许") { notes.append("弹框点了允许") }
        }
        if cards(text).firstMatch.waitForExistence(timeout: 10) { return }
        if app.staticTexts["New clipboard content"].exists {
            notes.append("没弹框也没存，点了横幅上的粘贴")
            try tapButton("Paste")
            if let allow = pasteButton(allow: true, timeout: 3) { allow.tap() }
        }
        try need(cards(text).firstMatch, "存下的「\(text)」")
    }

    private func pinToNewBoard(_ text: String, board: String) throws {
        try longPress(text)
        try tapButton("Pin to…")
        pause(0.8)
        try tapButton("New Pinboard…")
        let field = app.alerts.textFields.firstMatch
        try need(field, "新建 Pinboard 的输入框")
        field.tap()
        field.typeText(board)
        shoot("new-pinboard")
        app.alerts.buttons["Create"].tap()
        pause(1.5)
        let pinned = app.buttons.matching(
            NSPredicate(format: "label CONTAINS %@ AND label CONTAINS 'Pinned'", text)).firstMatch
        try need(pinned, "固定后的卡片")
    }

    private func openDetail(_ text: String) throws {
        try longPress(text)
        try tapButton("Open Details")
        try need(app.navigationBars["Text"], "详情页")
    }

    private func chooseLimit(_ option: String) throws {
        try reveal("History Limit").tap()
        let choice = app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", option))
        try need(choice.firstMatch, "选项「\(option)」")
        pause(0.8)
        shoot("page-history-limit")
        guard let target = choice.allElementsBoundByIndex.first(where: { $0.isHittable }) else {
            throw Missing("点得到的选项「\(option)」")
        }
        target.tap()
        pause(1.5)
        let row = try reveal("History Limit")
        let text = row.label + " " + String(describing: row.value ?? "")
        guard text.contains(option.prefix(3)) else { throw Missing("选了 \(option)，这一行写着「\(text)」") }
    }

    private func flip(_ title: String) throws -> String {
        let query = app.switches.matching(NSPredicate(format: "label BEGINSWITH %@", title))
        for _ in 0..<8 where !(query.firstMatch.exists && query.firstMatch.isHittable) { scrollDown() }
        let toggle = query.firstMatch
        try need(toggle, "开关「\(title)」")
        let before = String(describing: toggle.value ?? "")
        // 整行是一个元素，点正中间只点到文字，要点右边的开关
        toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.93, dy: 0.5)).tap()
        pause(1)
        let after = String(describing: toggle.value ?? "")
        guard before != after else { throw Missing("点了开关「\(title)」，值还是 \(before)") }
        return after
    }

    private func closeSearch() throws {
        if isPad { return try tapButton("Clear Search") }
        for label in ["Cancel", "Close"] {
            let button = app.buttons[label].firstMatch
            if button.exists, button.isHittable { button.tap(); return pause(1) }
        }
        // iOS 26 起是搜索框右边的 ✕，名字不固定
        let field = app.searchFields.firstMatch
        field.coordinate(withNormalizedOffset: CGVector(dx: 1, dy: 0.5)).withOffset(CGVector(dx: 24, dy: 0)).tap()
        pause(1)
    }

    private func goHistory() throws { try go("History") }
    private func goSettings() throws {
        // 已经在设置首页就不动：再点一次标签会滚回顶部
        if app.navigationBars["Settings"].exists { return }
        try go("Settings")
    }

    private func goPinboard(_ name: String) throws {
        if isPad { return try sidebar(name).tap() }
        try go("Pinboard")
        let row = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", name)).firstMatch
        try need(row, "Pinboard 列表里的「\(name)」")
        row.tap()
        try need(app.navigationBars[name], "「\(name)」的内容页")
    }

    private func go(_ tab: String) throws {
        if isPad {
            try sidebar(tab).tap()
        } else {
            let button = app.tabBars.buttons[tab]
            try need(button, "底部的「\(tab)」")
            button.tap()
        }
        pause(1)
    }

    /// iPad 侧栏里的一行。内容区可能也有同名的字，取最靠左的
    private func sidebar(_ name: String) throws -> XCUIElement {
        let query = app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH %@", name))
        for attempt in 0..<3 {
            let rows = query.allElementsBoundByIndex.filter { $0.isHittable && $0.frame.height < 90 }
            if let row = rows.min(by: { $0.frame.minX < $1.frame.minX }), row.frame.minX < 300 { return row }
            if attempt == 1 {
                for label in ["Show Sidebar", "Toggle Sidebar", "ToggleSidebar"] {
                    let toggle = app.buttons[label].firstMatch
                    if toggle.exists, toggle.isHittable { toggle.tap(); break }
                }
            }
            pause(1)
        }
        throw Missing("侧栏里的「\(name)」")
    }

    private func back(from title: String) throws {
        let button = app.navigationBars[title].buttons.element(boundBy: 0)
        try need(button, "「\(title)」页的返回")
        button.tap()
        pause(1)
    }

    /// 设置里的一行，看不见就往下滚
    private func reveal(_ title: String) throws -> XCUIElement {
        let query = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", title))
        _ = query.firstMatch.waitForExistence(timeout: 3)
        for _ in 0..<8 {
            if let row = query.allElementsBoundByIndex.first(where: { $0.isHittable }) { return row }
            scrollDown()
        }
        // 可能在上面
        for _ in 0..<8 {
            app.swipeDown()
            if let row = query.allElementsBoundByIndex.first(where: { $0.isHittable }) { return row }
        }
        throw Missing("设置里的「\(title)」")
    }

    private func scrollDown() {
        // 只滚小半屏，免得一下滚过头
        let start = app.coordinate(withNormalizedOffset: CGVector(dx: isPad ? 0.7 : 0.5, dy: 0.65))
        let end = app.coordinate(withNormalizedOffset: CGVector(dx: isPad ? 0.7 : 0.5, dy: 0.35))
        start.press(forDuration: 0.05, thenDragTo: end)
        pause(0.6)
    }

    // MARK: - 卡片

    private func cards(_ text: String) -> XCUIElementQuery {
        // 卡片的标签是「Text, 来源, 时间, 正文」
        text.isEmpty
            ? app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Text, ' OR label BEGINSWITH 'Link, '"))
            : app.buttons.matching(NSPredicate(format: "label CONTAINS %@", text))
    }

    private func card(_ text: String) throws -> XCUIElement {
        try need(cards(text).firstMatch, "卡片「\(text)」")
        return cards(text).allElementsBoundByIndex.first { $0.isHittable } ?? cards(text).firstMatch
    }

    private func longPress(_ text: String) throws {
        try card(text).press(forDuration: 1.2)
        pause(1)
    }

    private func gone(_ text: String) throws {
        guard cards(text).firstMatch.waitForNonExistence(timeout: 5) else { throw Missing("「\(text)」应该没了，还在") }
    }

    private func tapButton(_ label: String) throws {
        for _ in 0..<12 {
            let query = app.buttons.matching(NSPredicate(format: "label == %@", label))
            if let button = query.allElementsBoundByIndex.first(where: { $0.isHittable }) {
                button.tap()
                return
            }
            pause(0.4)
        }
        throw Missing("按钮「\(label)」")
    }

    // MARK: - 剪贴板

    private func copyOnHost(_ text: String) throws {
        guard host("pbcopy", text) != nil else { throw Missing("宿主机没有回应 pbcopy") }
    }

    private func copyInSafari() throws {
        guard let page = URL(string: env["REVIEW_PAGE_URL"] ?? "") else { throw Missing("演示网页的地址") }
        XCUIDevice.shared.system.open(page)
        let button = safari.webViews.buttons["Copy meeting point"]
        try need(button, "网页上的复制按钮", timeout: 40)
        pause(2)
        button.tap()
        if !safari.webViews.buttons["Copied"].waitForExistence(timeout: 3) { button.tap() }
        pause(1)
    }

    /// 请宿主机做一件事，等它回话。模拟器里的进程能直接读写宿主机的文件
    private func host(_ command: String, _ argument: String = "") -> String? {
        let base = "\(folder)/cmd/\(UUID().uuidString)"
        do {
            try "\(command)\n\(argument)".write(toFile: base + ".req", atomically: true, encoding: .utf8)
        } catch {
            notes.append("写不了 \(command) 请求：\(error.localizedDescription)")
            return nil
        }
        for _ in 0..<150 {
            if let reply = try? String(contentsOfFile: base + ".res", encoding: .utf8) { return reply }
            pause(0.2)
        }
        return nil
    }

    // MARK: - 记录

    private struct Missing: Error, CustomStringConvertible {
        let what: String
        init(_ what: String) { self.what = what }
        var description: String { what }
    }

    private func need(_ element: XCUIElement, _ what: String, timeout: TimeInterval = 8) throws {
        guard element.waitForExistence(timeout: timeout) else { throw Missing("没等到：\(what)") }
    }

    private func pause(_ seconds: TimeInterval) { Thread.sleep(forTimeInterval: seconds) }

    private func step(_ name: String, _ body: () throws -> Void) {
        notes = []
        let before = issues.count
        if app.state != .runningForeground {
            notes.append("开始时 App 不在前台（state \(app.state.rawValue)），重新打开")
            app.activate()
            pause(2)
        }
        var failure: String?
        do { try body() } catch { failure = "\(error)" }
        let own = issues.dropFirst(before)
        if failure == nil, !own.isEmpty { failure = own.joined(separator: " / ") }
        if app.state == .notRunning { failure = (failure.map { $0 + "；" } ?? "") + "App 不在运行了" }
        let shot = shoot(name)
        if let failure {
            saveTree(app, name)
            notes.insert(failure, at: 0)
        }
        write(name: name, status: failure == nil ? "pass" : "fail", note: notes.joined(separator: "；"), shot: shot)
    }

    @discardableResult
    private func shoot(_ name: String) -> String {
        shotNumber += 1
        let method = self.name.filter { $0.isLetter || $0 == " " }.split(separator: " ").last ?? "test"
        let file = "\(method)-\(String(format: "%02d", shotNumber))-\(name).png"
        try? XCUIScreen.main.screenshot().pngRepresentation.write(to: URL(fileURLWithPath: "\(folder)/shots/\(file)"))
        return file
    }

    private func saveTree(_ target: XCUIApplication, _ name: String) {
        try? target.debugDescription.write(toFile: "\(folder)/trees/\(name).txt", atomically: true, encoding: .utf8)
    }

    /// 每条测试走到最后写一行。宿主机没看到它，就知道后面还有步骤没跑
    private func finished() { write(name: "走完了", status: "pass", note: "", shot: nil) }

    private func write(name: String, status: String, note: String, shot: String?) {
        let entry = ["step": name, "status": status, "note": note, "shot": shot ?? ""]
        guard let data = try? JSONSerialization.data(withJSONObject: entry),
              let line = String(data: data, encoding: .utf8) else { return }
        // 日志里也留一份：万一写不了宿主机的文件，还能从日志里捡回来
        print("OLDSYS " + line)
        let path = "\(folder)/steps.jsonl"
        if !FileManager.default.fileExists(atPath: path) { FileManager.default.createFile(atPath: path, contents: nil) }
        guard let file = FileHandle(forWritingAtPath: path) else { return }
        file.seekToEndOfFile()
        file.write(Data((line + "\n").utf8))
        try? file.close()
    }
}
