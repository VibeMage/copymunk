import Foundation

/// 把长正文切成几块来画。
///
/// 一段文字画出来太高，系统会整段留白，什么都看不到。高度由字数和行数一起决定，所以两样都要管：
/// 一行一个字的清单，字不多也能很高。
public enum TextChunks {
    public struct Limit: Hashable, Sendable {
        /// 每块大约多少字。切在行与行之间，单独一行最多可以超出一成
        public let characters: Int
        /// 每块最多几行（原文里的行，不是折行之后的）
        public let lines: Int

        public init(characters: Int, lines: Int) {
            self.characters = characters
            self.lines = lines
        }

        fileprivate var longestLine: Int { characters + characters / 10 }
    }

    /// 每一块在原文里的范围。nil 就是不长，不用切。
    ///
    /// 优先切在行与行之间，那个换行符不算进任何一块：两块本来就上下排。
    /// 单独一行就超过一块的（压成一行的 JSON、不分段的长文）只能切进行内，接缝那一行会提前折行
    public static func ranges(in text: String, limit: Limit) -> [Range<String.Index>]? {
        guard isLong(text, limit: limit) else { return nil }
        var ranges: [Range<String.Index>] = []
        var pending: Range<String.Index>?
        var characters = 0
        var lines = 0
        func flush() {
            if let pending { ranges.append(pending) }
            pending = nil
            characters = 0
            lines = 0
        }
        // 不能只认 "\n"：Windows 的 "\r\n" 在 Swift 里是一个字符，富文本里的软换行是 U+2028，都切不开
        for line in text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            let count = line.count
            if characters + count > limit.characters || lines == limit.lines { flush() }
            if count > limit.longestLine {
                ranges += pieces(of: line, limit: limit)
            } else {
                pending = (pending?.lowerBound ?? line.startIndex)..<line.endIndex
                // +1 是被 split 吃掉的那个换行符
                characters += count + 1
                lines += 1
            }
        }
        flush()
        return ranges
    }

    /// 带格式的正文，切法与纯文本相同
    public static func split(_ text: AttributedString, limit: Limit) -> [AttributedString] {
        let plain = String(text.characters)
        guard let ranges = ranges(in: plain, limit: limit) else { return [text] }
        // 两边的字符一一对应，挨着往后数，整串只走一遍。按 Unicode 标量数，不受字怎么合并影响
        var seen = plain.startIndex
        var position = text.startIndex
        func advance(to index: String.Index) -> AttributedString.Index {
            position = text.unicodeScalars.index(position, offsetBy: plain.unicodeScalars.distance(from: seen, to: index))
            seen = index
            return position
        }
        return ranges.map { range in
            let start = advance(to: range.lowerBound)
            return AttributedString(text[start..<advance(to: range.upperBound)])
        }
    }

    /// 绝大多数剪贴板只有几行字，不值得切。长短看 `utf8.count`：现成的，而且只会比字数大，
    /// 宁可多切一篇中文长文。过了这一关的都不长，再数一遍行数不费什么
    private static func isLong(_ text: String, limit: Limit) -> Bool {
        if text.utf8.count > limit.characters * 2 { return true }
        var breaks = 0
        for character in text where character.isNewline {
            breaks += 1
            if breaks >= limit.lines { return true }
        }
        return false
    }

    /// 把一整行切开。尽量切在空白或标点后面，附近找不到就按字数切；按 `Character` 走，不会劈开 emoji
    private static func pieces(of line: Substring, limit: Limit) -> [Range<String.Index>] {
        var pieces: [Range<String.Index>] = []
        var start = line.startIndex
        while line.index(start, offsetBy: limit.longestLine, limitedBy: line.endIndex) ?? line.endIndex < line.endIndex {
            let end = line.index(start, offsetBy: limit.characters)
            let nearby = line[line.index(end, offsetBy: -limit.characters / 20)..<end]
            let cut = nearby.lastIndex { $0.isWhitespace || $0.isPunctuation }.map(line.index(after:)) ?? end
            pieces.append(start..<cut)
            start = cut
        }
        pieces.append(start..<line.endIndex)
        return pieces
    }
}
