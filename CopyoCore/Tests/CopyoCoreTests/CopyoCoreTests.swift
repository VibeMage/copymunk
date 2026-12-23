import Foundation
import SwiftData
import XCTest
@testable import CopyoCore

final class CopyoCoreTests: XCTestCase {

    /// 内存容器要活到测试结束：ModelContainer 一旦释放，从它取出的 context 就跟着失效
    private var containers: [ModelContainer] = []

    override func tearDown() {
        containers.removeAll()
        super.tearDown()
    }

    /// 在临时目录建真实存储的容器，插入两类模型后读回，验证 schema 与关系可用
    @MainActor
    func testInsertAndFetchModels() throws {
        let storeURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("CopyoCoreTests-\(UUID().uuidString)")
            .appendingPathComponent("Copyo.store")
        try FileManager.default.createDirectory(at: storeURL.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: storeURL.deletingLastPathComponent()) }

        let schema = Schema(CopyoSchema.models)
        let config = ModelConfiguration(schema: schema, url: storeURL)
        let container = try ModelContainer(for: schema, configurations: config)
        let context = container.mainContext

        let board = Pinboard(name: "Snippets", sortIndex: 0)
        context.insert(board)

        let item = ClipItem(kind: .link,
                            plainText: "https://example.com",
                            sourceAppBundleID: "dev.vibemage.Copyo",
                            sourceAppName: "Copyo")
        item.pinboard = board
        context.insert(item)
        try context.save()

        let items = try context.fetch(FetchDescriptor<ClipItem>())
        XCTAssertEqual(items.count, 1)
        XCTAssertEqual(items.first?.kind, .link)
        XCTAssertEqual(items.first?.plainText, "https://example.com")
        XCTAssertEqual(items.first?.charCount, "https://example.com".count)
        XCTAssertEqual(items.first?.pinboard?.name, "Snippets")

        let boards = try context.fetch(FetchDescriptor<Pinboard>())
        XCTAssertEqual(boards.count, 1)
        XCTAssertEqual(boards.first?.items?.count, 1)
    }

    /// 兼容性回归：把本机现有数据库拷到临时目录，用 CopyoSchema 打开副本并读出条目。
    /// 模型移到 CopyoCore 后实体名若发生变化，这里会因为读不到数据而失败。
    @MainActor
    func testOpenExistingStoreCopy() throws {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let sourceDirectory = appSupport.appendingPathComponent("Copyo", isDirectory: true)
        let sourceStore = sourceDirectory.appendingPathComponent("Copyo.store")
        guard FileManager.default.fileExists(atPath: sourceStore.path) else {
            throw XCTSkip("本机没有现有数据库，跳过兼容性检查")
        }

        let workDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("CopyoCoreStoreCopy-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: workDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workDirectory) }

        // 三个文件按存在情况逐个拷贝：-shm/-wal 只有数据库打开过才有
        for name in ["Copyo.store", "Copyo.store-shm", "Copyo.store-wal"] {
            let source = sourceDirectory.appendingPathComponent(name)
            guard FileManager.default.fileExists(atPath: source.path) else { continue }
            try FileManager.default.copyItem(at: source, to: workDirectory.appendingPathComponent(name))
        }

        let schema = Schema(CopyoSchema.models)
        let config = ModelConfiguration(schema: schema, url: workDirectory.appendingPathComponent("Copyo.store"))
        let container = try ModelContainer(for: schema, configurations: config)
        let context = ModelContext(container)

        // 空库和「读不出来」是两回事：刚装上、或刚清过历史的机器上这个库就是空的，
        // 那种情况下没什么兼容性可验，跳过——否则 swift test 在干净机器上必然失败。
        let count = try context.fetchCount(FetchDescriptor<ClipItem>())
        guard count > 0 else {
            throw XCTSkip("本机数据库是空的，跳过兼容性检查")
        }

        var descriptor = FetchDescriptor<ClipItem>(sortBy: [SortDescriptor(\.createdAt, order: .reverse)])
        descriptor.fetchLimit = 1
        let newest = try XCTUnwrap(try context.fetch(descriptor).first)
        XCTAssertTrue(ClipKind.allCases.contains(newest.kind), "类型应当是已知枚举值")
        XCTAssertEqual(newest.kindRaw, newest.kind.rawValue, "存储的类型字符串应当能还原成枚举")
        XCTAssertGreaterThan(newest.createdAt.timeIntervalSince1970, 0, "创建时间应当是合理时间戳")
        XCTAssertLessThanOrEqual(newest.createdAt, Date().addingTimeInterval(60), "创建时间不应当在未来")
        if newest.kind == .text || newest.kind == .richText || newest.kind == .link || newest.kind == .color {
            XCTAssertNotNil(newest.plainText, "文本类条目应当有正文")
        }

        // Pinboard 一并读一次，确认关系模型也在同一个库里可用
        _ = try context.fetchCount(FetchDescriptor<Pinboard>())
    }

    func testClassify() {
        XCTAssertEqual(ClipClassifier.classify(text: "#FF8800", hasRTF: false), .color)
        XCTAssertEqual(ClipClassifier.classify(text: "#FF8800CC", hasRTF: false), .color)
        XCTAssertEqual(ClipClassifier.classify(text: "https://example.com", hasRTF: false), .link)
        XCTAssertEqual(ClipClassifier.classify(text: "ftp://example.com", hasRTF: false), .text)
        XCTAssertEqual(ClipClassifier.classify(text: "hello world", hasRTF: true), .richText)
        XCTAssertEqual(ClipClassifier.classify(text: "hello world", hasRTF: false), .text)
    }

    func testContentHash() {
        XCTAssertEqual(ContentHash.sha256(Data()),
                       "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
    }

    // MARK: - 新增字段

    /// 新加的三个可选字段：默认为空（老数据读上来就是这样），显式写入后能读回
    @MainActor
    func testNewOptionalFieldDefaults() throws {
        let context = try makeMemoryContext()

        let plain = ClipItem(kind: .text, plainText: "hello")
        context.insert(plain)
        XCTAssertNil(plain.sourceColorHex, "没指定来源色时应当为空，iOS 本机条目就是这种")

        let fromApp = ClipItem(kind: .text,
                               plainText: "hi",
                               sourceAppBundleID: "com.example.App",
                               sourceAppName: "App",
                               sourceColorHex: "#07C160")
        context.insert(fromApp)

        let board = Pinboard(name: "Colors", sortIndex: 0)
        context.insert(board)
        XCTAssertNil(board.iconName)
        XCTAssertNil(board.colorHex)
        board.iconName = "paintpalette"
        board.colorHex = "#FF9F0A"
        try context.save()

        let items = try context.fetch(FetchDescriptor<ClipItem>())
        XCTAssertEqual(items.compactMap(\.sourceColorHex), ["#07C160"])
        let boards = try context.fetch(FetchDescriptor<Pinboard>())
        XCTAssertEqual(boards.first?.iconName, "paintpalette")
        XCTAssertEqual(boards.first?.colorHex, "#FF9F0A")
    }

    func testHexColorString() {
        XCTAssertEqual(HexColor.string(red: 0, green: 0, blue: 0), "#000000")
        XCTAssertEqual(HexColor.string(red: 1, green: 1, blue: 1), "#FFFFFF")
        XCTAssertEqual(HexColor.string(red: 7.0 / 255, green: 193.0 / 255, blue: 96.0 / 255), "#07C160")
        // 越界分量要夹回 0...1，否则格式化出来的串解析不回颜色
        XCTAssertEqual(HexColor.string(red: -1, green: 2, blue: 0.5), "#00FF80")
    }

    // MARK: - ClipSaver

    /// 同一段文本再存一次：不新增条目，只更新时间与来源，且保留已固定的 Pinboard
    @MainActor
    func testClipSaverRefreshesDuplicateText() throws {
        let context = try makeMemoryContext()
        let board = Pinboard(name: "Snippets", sortIndex: 0)
        context.insert(board)

        let first = try ClipSaver.save(text: "same text",
                                       source: ClipSource(appName: "A", bundleID: "com.a", colorHex: "#111111"),
                                       historyLimit: nil,
                                       in: context)
        guard case .inserted(let item) = first else { return XCTFail("第一次保存应当是新增") }
        item.pinboard = board
        let originalDate = item.createdAt
        try context.save()

        let second = try ClipSaver.save(text: "same text",
                                        source: ClipSource(appName: "B", bundleID: "com.b", colorHex: "#222222"),
                                        historyLimit: nil,
                                        in: context)
        guard case .refreshed(let refreshed) = second else { return XCTFail("重复内容应当命中去重") }

        XCTAssertEqual(try context.fetchCount(FetchDescriptor<ClipItem>()), 1)
        XCTAssertTrue(refreshed === item, "应当复用同一条记录而不是新建")
        XCTAssertGreaterThan(refreshed.createdAt, originalDate, "命中去重要把条目提到最前")
        XCTAssertEqual(refreshed.sourceAppName, "B")
        XCTAssertEqual(refreshed.sourceColorHex, "#222222", "来源色要跟着最近一次采集更新")
        XCTAssertEqual(refreshed.pinboard?.name, "Snippets", "重复复制不该把条目踢出 Pinboard")
    }

    /// 分类由 ClipSaver 内部完成；不同内容各自入库
    @MainActor
    func testClipSaverClassifiesAndSeparatesContent() throws {
        let context = try makeMemoryContext()
        _ = try ClipSaver.save(text: "https://example.com", source: .local, historyLimit: nil, in: context)
        _ = try ClipSaver.save(text: "#FF8800", source: .local, historyLimit: nil, in: context)
        _ = try ClipSaver.save(text: "plain", rtfData: Data([0x01]), source: .local, historyLimit: nil, in: context)

        let kinds = try context.fetch(FetchDescriptor<ClipItem>()).map(\.kind)
        XCTAssertEqual(Set(kinds), [.link, .color, .richText])
        XCTAssertThrowsError(try ClipSaver.save(text: "   \n ", source: .local, historyLimit: nil, in: context),
                             "空白内容不该入库")
    }

    /// 图片按内容哈希去重
    @MainActor
    func testClipSaverDeduplicatesImagesByHash() throws {
        let context = try makeMemoryContext()
        let png = Data("fake-png-bytes".utf8)

        let first = try ClipSaver.save(imagePNG: png, source: .local, historyLimit: nil, in: context)
        XCTAssertTrue(first.isNew)
        XCTAssertEqual(first.item.imageHash, ContentHash.sha256(png))

        let second = try ClipSaver.save(imagePNG: png, source: .local, historyLimit: nil, in: context)
        XCTAssertFalse(second.isNew, "同一张图应当命中去重")

        _ = try ClipSaver.save(imagePNG: Data("another".utf8), source: .local, historyLimit: nil, in: context)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<ClipItem>()), 2)
    }

    /// 上限只清理未固定条目，且从最旧的开始
    @MainActor
    func testClipSaverEnforcesHistoryLimit() throws {
        let context = try makeMemoryContext()
        let board = Pinboard(name: "Keep", sortIndex: 0)
        context.insert(board)

        // 显式排定创建时间，避免连续插入时的时间戳过于接近导致顺序不确定
        var items: [ClipItem] = []
        for index in 0..<6 {
            let result = try ClipSaver.save(text: "entry \(index)", source: .local, historyLimit: nil, in: context)
            result.item.createdAt = Date(timeIntervalSince1970: 1_000 + Double(index))
            items.append(result.item)
        }
        items[0].pinboard = board // 最旧的一条被固定，不该被清理
        try context.save()

        // 事先报给用户的条数，必须等于真删掉的条数
        XCTAssertEqual(try ClipSaver.overflowCount(forLimit: 3, in: context), 2)
        XCTAssertEqual(try ClipSaver.overflowCount(forLimit: 5, in: context), 0)
        XCTAssertEqual(try ClipSaver.overflowCount(forLimit: 0, in: context), 0)
        XCTAssertEqual(try ClipSaver.enforceHistoryLimit(3, in: context).count, 2)

        let remaining = try context.fetch(FetchDescriptor<ClipItem>(sortBy: [SortDescriptor(\.createdAt)]))
        XCTAssertEqual(remaining.map(\.plainText), ["entry 0", "entry 3", "entry 4", "entry 5"])
        XCTAssertEqual(remaining.first?.pinboard?.name, "Keep")

        // 保存路径自带清理：再存一条后未固定条目仍是 3
        _ = try ClipSaver.save(text: "entry 6", source: .local, historyLimit: 3, in: context)
        let unpinned = try context.fetchCount(FetchDescriptor<ClipItem>(predicate: #Predicate { $0.pinboard == nil }))
        XCTAssertEqual(unpinned, 3)

        // 0 与负数表示不限制
        try ClipSaver.enforceHistoryLimit(0, in: context)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<ClipItem>()), 4)
    }

    /// 历史已满时再存一条，留下的必须是新的这条、清掉的是最旧的。
    /// fetchOffset 只作用于已落盘的行，未保存的插入被追加在结果末尾：先清理再 save
    /// 会把新条目当成超额删掉（Mac 1.2.1 及以前的 ClipboardMonitor 就是这样）。
    @MainActor
    func testHistoryLimitKeepsNewestItem() throws {
        let context = try makeMemoryContext()
        for index in 0..<3 {
            let result = try ClipSaver.save(text: "old \(index)", source: .local, historyLimit: nil, in: context)
            result.item.createdAt = Date(timeIntervalSince1970: 1_000 + Double(index))
        }
        try context.save()

        _ = try ClipSaver.save(text: "new", source: .local, historyLimit: 3, in: context)

        let remaining = try context.fetch(FetchDescriptor<ClipItem>(sortBy: [SortDescriptor(\.createdAt)]))
        XCTAssertEqual(remaining.map(\.plainText), ["old 1", "old 2", "new"])
    }

    // MARK: - 该裁到多少条

    func testRetentionLimit() {
        // 主动选过的照选的来，和同步过没有无关
        for mirrored in [true, false, nil] as [Bool?] {
            XCTAssertEqual(HistoryRetention.limit(chosen: 500, everMirrored: mirrored), 500)
            XCTAssertEqual(HistoryRetention.limit(chosen: 0, everMirrored: mirrored), 0)
        }
        // 没选过：从没同步过才按 500；同步过、或还不知道，都不裁
        XCTAssertEqual(HistoryRetention.limit(chosen: nil, everMirrored: false), 500)
        XCTAssertEqual(HistoryRetention.limit(chosen: nil, everMirrored: true), 0)
        XCTAssertEqual(HistoryRetention.limit(chosen: nil, everMirrored: nil), 0)
    }

    func testEverMirroredRecord() {
        func record(_ recorded: Bool?, mounts: Bool = false, entitled: Bool = true, exists: Bool = false) -> Bool {
            HistoryRetention.everMirrored(recorded: recorded, mountsCloudKit: mounts,
                                          hasEntitlement: entitled, storeExists: exists)
        }
        // 这次要挂就算挂过；记下之后关掉同步、换成没权限的构建都不再变回去
        XCTAssertTrue(record(nil, mounts: true))
        XCTAssertTrue(record(false, mounts: true))
        XCTAssertTrue(record(true))
        XCTAssertTrue(record(true, entitled: false))
        // 旧版升级上来：没有记录、库已经在了、现在关着同步
        XCTAssertTrue(record(nil, exists: true))
        // 全新安装且不挂，或构建没有 iCloud 权限
        XCTAssertFalse(record(nil))
        XCTAssertFalse(record(nil, entitled: false, exists: true))
        // 记过「没有」之后，库文件存在不再是证据
        XCTAssertFalse(record(false, exists: true))
    }

    // MARK: - 库打不开

    /// 坏库整组移进备份、一个字节不差，原位置能重新建库；同一秒再移一次也不会撞名覆盖
    @MainActor
    func testSetAsideStoreMovesEverything() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("copyo-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: root) }
        let names = ["Copyo.store", "Copyo.store-wal", "Copyo.store-shm", ".Copyo_SUPPORT/_EXTERNAL_DATA/A"]
        func breakStore() throws -> URL {
            let url = try CopyoStore.storeURL(in: root)
            try fm.createDirectory(at: url.deletingLastPathComponent().appendingPathComponent(".Copyo_SUPPORT/_EXTERNAL_DATA"),
                                   withIntermediateDirectories: true)
            for name in names {
                try Data(repeating: 0x41, count: 65_536).write(to: url.deletingLastPathComponent().appendingPathComponent(name))
            }
            return url
        }
        let now = Date()
        var backups: Set<URL> = []
        for _ in 0..<2 {
            let url = try breakStore()
            XCTAssertThrowsError(try CopyoStore.makeContainer(url: url, cloudKit: false))
            let backup = try CopyoStore.setAsideStore(at: url, date: now)
            XCTAssertFalse(fm.fileExists(atPath: url.path))
            backups.insert(backup)
        }
        XCTAssertEqual(backups.count, 2)
        for backup in backups {
            for name in names {
                XCTAssertEqual(try Data(contentsOf: backup.appendingPathComponent(name)), Data(repeating: 0x41, count: 65_536), name)
            }
        }

        let container = try CopyoStore.makeContainer(url: CopyoStore.storeURL(in: root), cloudKit: false)
        try CopyoStore.checkReadable(container)
        _ = try ClipSaver.save(text: "fresh", source: .local, historyLimit: nil, in: ModelContext(container))
        XCTAssertEqual(try ModelContext(container).fetchCount(FetchDescriptor<ClipItem>()), 1)
    }

    // MARK: - 代码识别与展示派生值

    func testLooksLikeCode() {
        let code = [
            "git commit -m \"fix crash\"",
            "npm install --save-dev typescript",
            "brew install ripgrep && brew cleanup",
            "xcodebuild -project Copyo.xcodeproj -scheme Copyo build",
            "cat Package.swift | grep platforms",
            "import Foundation",
            "func classify(text: String) -> ClipKind {\n    return .text\n}",
            "const timeout = 30;\nconst retries = 3;",
            "{\n  \"name\": \"copyo\",\n  \"version\": \"1.0.0\"\n}",
            "$ swift test",
            "docker run -it --rm ubuntu bash",
            "Color(red: 0.97, green: 0.95, blue: 0.92)",
            "CGSize(width: 320, height: 44)",
        ]
        for sample in code {
            XCTAssertTrue(ClipClassifier.looksLikeCode(sample), "应当识别为代码：\(sample)")
        }

        let prose = [
            "今天下午三点开会，记得把设计稿带上",
            "The quick brown fox jumps over the lazy dog.",
            "Let me know if you need anything else, I will be around all day.",
            "会议纪要：下周一上线，需要产品和设计各自确认一遍",
            "Copyo is an open source clipboard manager for the Mac.",
            "https://example.com/docs/getting-started",
            "地址：北京市朝阳区建国路 88 号",
            "",
            "1234567890",
            "Find the report and open it before the meeting",
            "| Mac 版能力 | iOS 现状 | 替代方案 |",
            "/Users/me/Documents/2026 年度总结.pdf",
            "Lunch(with: Anna)",
            "TODO(alan: fix later)",
            "Meeting notes (see: page 3)",
        ]
        for sample in prose {
            XCTAssertFalse(ClipClassifier.looksLikeCode(sample), "不应当识别为代码：\(sample)")
        }
    }

    func testDisplayHelpers() {
        let link = ClipItem(kind: .link, plainText: " https://www.example.com/a/b?q=1 ")
        XCTAssertEqual(link.linkURL?.absoluteString, "https://www.example.com/a/b?q=1")
        XCTAssertEqual(link.linkDomain, "example.com", "域名要去掉 www.")
        XCTAssertEqual(link.displayTitle, "example.com")

        let bareHost = ClipItem(kind: .link, plainText: "https://docs.example.co.uk/guide")
        XCTAssertEqual(bareHost.linkDomain, "docs.example.co.uk")

        let text = ClipItem(kind: .text, plainText: "\n\n  第一行标题  \n第二行")
        XCTAssertNil(text.linkURL, "非链接条目不给 URL")
        XCTAssertNil(text.linkDomain)
        XCTAssertEqual(text.displayTitle, "第一行标题")
        XCTAssertFalse(text.isCodeLike)

        let command = ClipItem(kind: .text, plainText: "git push origin main")
        XCTAssertTrue(command.isCodeLike)

        let color = ClipItem(kind: .color, plainText: " #ff8800 ")
        XCTAssertEqual(color.displayTitle, "#FF8800")

        let file = ClipItem(kind: .file,
                            plainText: "/Users/me/Documents/report.pdf",
                            filePaths: ["/Users/me/Documents/report.pdf", "/Users/me/notes.txt"])
        XCTAssertEqual(file.displayTitle, "report.pdf")

        let image = ClipItem(kind: .image, imageData: Data([0x00]))
        XCTAssertEqual(image.displayTitle, "", "图片的占位文案要本地化，这里只给空串")
        XCTAssertFalse(image.isCodeLike)

        let long = ClipItem(kind: .text, plainText: String(repeating: "a", count: 500))
        XCTAssertEqual(long.displayTitle.count, 200, "标题最多 200 字")
    }

    /// 渲染色（design-spec 7.4.2、第八节第 31 条）：颜色条目取内容本身的颜色，其余取来源色
    func testRenderColorHex() {
        let color = ClipItem(kind: .color, plainText: " #ff2d55 ", sourceColorHex: "#A259FF")
        XCTAssertEqual(color.renderColorHex, "#FF2D55", "颜色条目取内容本身的颜色，不取来源 App 的色")

        let withAlpha = ClipItem(kind: .color, plainText: "#FF2D5580", sourceColorHex: "#A259FF")
        XCTAssertEqual(withAlpha.renderColorHex, "#FF2D55", "带 alpha 的只取前六位：淡染按不透明色混")

        let unparsable = ClipItem(kind: .color, plainText: "rgb(255, 45, 85)", sourceColorHex: "#A259FF")
        XCTAssertEqual(unparsable.renderColorHex, "#A259FF", "解析失败回退来源色，按普通卡画")

        let text = ClipItem(kind: .text, plainText: "#FF2D55", sourceColorHex: "#147EFB")
        XCTAssertEqual(text.renderColorHex, "#147EFB", "只有颜色条目才取内容色")

        let noSource = ClipItem(kind: .text, plainText: "hello")
        XCTAssertNil(noSource.renderColorHex, "两者都没有时给 nil，由显示层回退 source.local")
    }

    // MARK: - 辅助

    @MainActor
    private func makeMemoryContext() throws -> ModelContext {
        let schema = Schema(CopyoSchema.models)
        let config = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
        let container = try ModelContainer(for: schema, configurations: config)
        containers.append(container)
        return container.mainContext
    }
}
