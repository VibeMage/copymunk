import CopyoCore
import XCTest

final class TextChunksTests: XCTestCase {
    private let limit = TextChunks.Limit(characters: 100, lines: 10)
    private let family = "👨‍👩‍👧‍👦"

    private var samples: [String: String] {
        ["不分段的中文": String(repeating: "天地玄黄，宇宙洪荒。日月盈昃", count: 60),
         "没有标点和空格": String(repeating: "字", count: 777),
         "家庭表情": String(repeating: family, count: 333),
         "国旗": String(repeating: "🇫🇷🇨🇳", count: 200),
         "组合字": String(repeating: "e\u{301}", count: 555),
         "一行一个字": Array(repeating: "字", count: 333).joined(separator: "\n"),
         "全是空行": String(repeating: "\n", count: 333),
         "Windows 换行": (0..<200).map { "line \($0)" }.joined(separator: "\r\n"),
         "软换行": (0..<200).map { "line \($0)" }.joined(separator: "\u{2028}"),
         "长短混着、头尾空行": "\n\n" + (0..<60).map { String(repeating: "word ", count: $0) }.joined(separator: "\r\n\n") + "\n\n",
         "正好一块": String(repeating: "字", count: 100) + "\n" + String(repeating: "字", count: 110)]
    }

    /// 块与块之间最多少一个换行符，别的一个字都不丢
    func testNothingIsLost() throws {
        for (name, text) in samples {
            let ranges = try XCTUnwrap(TextChunks.ranges(in: text, limit: limit), name)
            var end = text.startIndex
            var rebuilt = ""
            for (index, range) in ranges.enumerated() {
                let gap = text[end..<range.lowerBound]
                XCTAssertTrue(gap.isEmpty || index > 0 && gap.count == 1 && gap.first?.isNewline == true, "\(name) 第 \(index) 块前面丢了 \(gap.debugDescription)")
                rebuilt += gap + text[range]
                end = range.upperBound
            }
            XCTAssertEqual(end, text.endIndex, name)
            XCTAssertEqual(Array(rebuilt.unicodeScalars), Array(text.unicodeScalars), name)
        }
    }

    func testEveryChunkStaysWithinTheLimits() throws {
        for (name, text) in samples {
            for range in try XCTUnwrap(TextChunks.ranges(in: text, limit: limit), name) {
                let chunk = text[range]
                XCTAssertLessThanOrEqual(chunk.count, 110, name)
                XCTAssertLessThanOrEqual(chunk.filter(\.isNewline).count + 1, 10, name)
            }
        }
    }

    /// 切口两边各自数字数，加起来和原文一样，就是没有把一个字劈成两半
    func testCharactersAreNotSplit() throws {
        for (name, text) in samples {
            let ranges = try XCTUnwrap(TextChunks.ranges(in: text, limit: limit), name)
            let inside = ranges.reduce(0) { $0 + text[$1].count }
            let gaps = zip(ranges, ranges.dropFirst()).filter { $0.upperBound < $1.lowerBound }.count
            XCTAssertEqual(inside + gaps, text.count, name)
        }
    }

    func testChunksAreNotNeedlesslySmall() throws {
        let line = String(repeating: "字", count: 1000)
        XCTAssertEqual(try XCTUnwrap(TextChunks.ranges(in: line, limit: limit)).count, 10)
        let list = Array(repeating: "字", count: 100).joined(separator: "\n")
        XCTAssertEqual(try XCTUnwrap(TextChunks.ranges(in: list, limit: limit)).count, 10)
    }

    func testShortTextIsLeftWhole() {
        for text in ["", "字", "\n", String(repeating: "a", count: 200), Array(repeating: "a", count: 10).joined(separator: "\n")] {
            XCTAssertNil(TextChunks.ranges(in: text, limit: limit), text)
        }
        XCTAssertNotNil(TextChunks.ranges(in: Array(repeating: "a", count: 11).joined(separator: "\n"), limit: limit), "行数超了也要切")
    }

    func testFormattedTextIsSplitTheSameWayAndKeepsItsStyle() throws {
        for (name, text) in samples {
            var styled = AttributedString(text)
            let link = try XCTUnwrap(URL(string: "https://example.com"))
            let half = styled.characters.index(styled.startIndex, offsetBy: styled.characters.count / 2)
            styled[half...].link = link
            let chunks = TextChunks.split(styled, limit: limit)
            let expected = try XCTUnwrap(TextChunks.ranges(in: text, limit: limit), name).map { String(text[$0]) }
            XCTAssertEqual(chunks.map { String($0.characters) }, expected, name)
            let linked = { (value: AttributedString) in value.runs.filter { $0.link == link }.reduce(0) { $0 + value[$1.range].unicodeScalars.count } }
            let dropped = text.unicodeScalars.count - expected.reduce(0) { $0 + $1.unicodeScalars.count }
            XCTAssertLessThanOrEqual(linked(styled) - chunks.reduce(0) { $0 + linked($1) }, dropped, name)
            XCTAssertNil(chunks.first?.runs.first?.link, name)
            XCTAssertEqual(chunks.last(where: { !$0.characters.isEmpty })?.runs.reversed().first?.link, link, name)
        }
    }
}
