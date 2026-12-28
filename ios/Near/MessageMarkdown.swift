import Foundation
import Markdown

enum MessagePart {
    case text(AttributedString, color: MessageColor? = nil)
    case math(String)
}

// 缓存原始色值，等显示时再按当前外观调整。八位色遵循 CSS 的 #RRGGBBAA。
struct MessageColor {
    let rgb: UInt32
    let alpha: Double

    private static let names: [String: UInt32] = [
        "red": 0xff0000, "orange": 0xffa500, "yellow": 0xffff00, "green": 0x008000,
        "blue": 0x0000ff, "purple": 0x800080, "pink": 0xffc0cb, "gray": 0x808080,
        "grey": 0x808080, "black": 0x000000, "white": 0xffffff, "teal": 0x008080,
        "cyan": 0x00ffff, "magenta": 0xff00ff, "brown": 0xa52a2a, "navy": 0x000080
    ]

    init?(_ string: String) {
        let value = string.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let named = Self.names[value] {
            rgb = named
        } else if value.hasPrefix("#") {
            let digits = value.dropFirst()
            guard [3, 6, 8].contains(digits.count),
                  digits.allSatisfy({ $0.isASCII && $0.isHexDigit }) else { return nil }
            let hex = digits.count == 3 ? String(digits.flatMap { [$0, $0] }) : String(digits)
            guard let number = UInt32(hex, radix: 16) else { return nil }
            if hex.count == 8 {
                rgb = number >> 8
                alpha = Double(number & 0xff) / 255
                return
            }
            rgb = number
        } else if let m = value.wholeMatch(of: #/rgb\(\s*([0-9]{1,3})\s*,\s*([0-9]{1,3})\s*,\s*([0-9]{1,3})\s*\)/#),
                  let r = UInt8(m.1), let g = UInt8(m.2), let b = UInt8(m.3) {
            rgb = (UInt32(r) << 16) | (UInt32(g) << 8) | UInt32(b)
        } else {
            return nil
        }
        alpha = 1
    }

    typealias Span = (end: Int, color: MessageColor)

    // 只配对同一层的行内节点。无效样式也占一层，避免它的闭标签提前结束外层颜色。
    // 未闭合（含流式半截）或交叉的标签仍由 walk 按原文输出。
    static func spans(in parent: Markup) -> [Int: Span] {
        var stack: [(name: Substring, start: Int, color: MessageColor?)] = []
        var spans: [Int: Span] = [:]
        for (index, child) in parent.children.enumerated() {
            guard let html = child as? InlineHTML else { continue }
            let raw = html.rawHTML.lowercased()
            if let close = raw.wholeMatch(of: #/<\/(span|font)\s*>/#) {
                guard let open = stack.popLast(), open.name == close.1 else {
                    stack.removeAll()
                    continue
                }
                if let color = open.color { spans[open.start] = (index, color) }
            } else if !raw.hasSuffix("/>"), let tag = raw.prefixMatch(of: #/<(span|font)[\s>]/#) {
                let color: MessageColor?
                if let m = raw.wholeMatch(of: #/<span\s+style\s*=\s*(["'])\s*color\s*:([^"';]+)(?:;\s*)?\1\s*>/#) {
                    color = MessageColor(String(m.2))
                } else if let m = raw.wholeMatch(of: #/<font\s+color\s*=\s*(["'])([^"']+)\1\s*>/#) {
                    color = MessageColor(String(m.2))
                } else {
                    color = nil
                }
                stack.append((tag.1, index, color))
            }
        }
        return spans
    }
}

enum MessageBlock {
    case paragraph([MessagePart], level: Int)
    case quote([MessageBlock])
    case item(String, [MessageBlock])
    case rule
    case table(MarkdownTableModel)
    case code(String, String)
    case formula(String)
    case media(URL, String, video: Bool)
    case card(MessageCard)
    case chart(MessageChart)
    case timeline(MessageTimeline)
}

struct MessageCard: Decodable {
    let title: String
    let body: String?
    let items: [String]?
    let url: String?
}

enum MessageMarkdown {
    // 仅独立的顶层表格走旧的窄屏表格布局。含引用链接的文档整体解析，保留定义作用域。
    static func sections(_ text: String) -> [(table: Bool, body: String)] {
        let whole = [(table: false, body: text)]
        guard text.contains("|"), !text.contains("]:") else { return whole }
        let lines = text.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n").components(separatedBy: "\n")
        var result: [(table: Bool, body: String)] = []
        var cursor = 0
        for case let table as Table in Document(parsing: text, options: [.disableSmartOpts]).children {
            guard let range = table.range else { return whole }
            let start = range.lowerBound.line - 1
            let end = range.upperBound.line
            guard start >= cursor, end <= lines.count else { return whole }
            let raw = lines[start..<end].joined(separator: "\n")
            guard raw.contains("|") else { continue }
            if cursor < start { result.append((false, lines[cursor..<start].joined(separator: "\n"))) }
            result.append((true, raw))
            cursor = end
        }
        if cursor == 0 { return whole }
        if cursor < lines.count { result.append((false, lines[cursor...].joined(separator: "\n"))) }
        return result
    }

    // 先保护 TeX，避免 Markdown 消耗反斜线或把下标识别为强调。代码原样还原。
    private static let math = try! NSRegularExpression(pattern:
        #"(?ms)^[ \t]*(`{3,}|~{3,})[^\n]*(?:\n.*?^\h*\1\h*$|\z)|(`+)[^\n]*?\2|(?<!\\)(\$\$.+?\$\$|\\\[.+?\\\]|\\\(.+?\\\)|(?<!\$)\$(?![\s$])[^$\n]+?(?<![\s\\])\$(?![\d$]))"#)
    private static let token = try! NSRegularExpression(pattern: #"\uE000([0-9]+)\uE001"#)

    static func parse(_ input: String) -> [MessageBlock] {
        var source = input
        var formulas: [String] = []
        if !input.contains("\u{E000}"), input.contains("$") || input.contains("\\") {
            let matches = math.matches(in: input, range: NSRange(input.startIndex..., in: input))
                .filter { $0.range(at: 3).location != NSNotFound }
            let original = input as NSString
            let buffer = NSMutableString(string: input)
            formulas = matches.map { original.substring(with: $0.range) }
            for (index, match) in matches.enumerated().reversed() {
                buffer.replaceCharacters(in: match.range, with: "\u{E000}\(index)\u{E001}")
            }
            source = buffer as String
        }
        let parser = Parser(formulas: formulas, hasHTML: source.contains("<"))
        let blocks = parser.blocks(Document(parsing: source, options: [.disableSmartOpts]), depth: 0)
        // 只有引用定义等不产生可见节点的输入，仍应能读到原文。
        if blocks.isEmpty, !input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return [.paragraph([.text(AttributedString(input))], level: 0)]
        }
        return blocks
    }

    private struct Parser {
        let formulas: [String]
        let hasHTML: Bool

        // CommonMark 在 EOF 也会结束围栏。显式闭合时源码范围比正文多一行，
        // 可防止流式 JSON 刚好完整但后面还要继续输出时提前切成图表。
        private func visual(_ code: CodeBlock, language: String, raw: String) -> MessageBlock? {
            guard language == "near-chart" || language == "near-timeline",
                  raw.utf8.count <= 16_384, let range = code.range else { return nil }
            let bodyLines = code.code.utf8.reduce(0) { $0 + ($1 == 10 ? 1 : 0) }
            guard range.upperBound.line - range.lowerBound.line == bodyLines + 1 else { return nil }
            switch language {
            case "near-chart": return MessageChart(raw).map(MessageBlock.chart)
            case "near-timeline": return MessageTimeline(raw).map(MessageBlock.timeline)
            default: return nil
            }
        }

        func fragments(_ value: String, emit: (String, Bool) -> Void) {
            guard !formulas.isEmpty, value.contains("\u{E000}") else { emit(value, false); return }
            let s = value as NSString
            var start = 0
            for match in token.matches(in: value, range: NSRange(location: 0, length: s.length)) {
                guard let index = Int(s.substring(with: match.range(at: 1))), formulas.indices.contains(index) else { continue }
                emit(s.substring(with: NSRange(location: start, length: match.range.location - start)), false)
                emit(formulas[index], true)
                start = NSMaxRange(match.range)
            }
            emit(s.substring(from: start), false)
        }

        func restore(_ value: String) -> String {
            var result = ""
            fragments(value) { part, _ in result += part }
            return result
        }

        func blocks(_ parent: Markup, depth: Int) -> [MessageBlock] {
            var output: [MessageBlock] = []
            for node in parent.children {
                if depth >= 12 { output.append(.code("", restore(node.format()))); continue }
                switch node {
                case let code as CodeBlock:
                    let language = code.language ?? ""
                    let raw = restore(code.code)
                    let tag = language.lowercased()
                    if ["math", "latex", "tex"].contains(tag) {
                        output.append(.formula(raw))
                    } else if let block = visual(code, language: tag, raw: raw) {
                        output.append(block)
                    } else if ["near-card", "card"].contains(tag),
                              let card = try? JSONDecoder().decode(MessageCard.self, from: Data(raw.utf8)),
                              !card.title.isEmpty {
                        output.append(.card(card))
                    } else {
                        output.append(.code(language, raw))
                    }
                case is ThematicBreak: output.append(.rule)
                case is BlockQuote: output.append(.quote(blocks(node, depth: depth + 1)))
                case is OrderedList, is UnorderedList:
                    let start = (node as? OrderedList)?.startIndex
                    for (offset, item) in node.children.enumerated() {
                        var marker = start.map { "\($0 + UInt(offset))." } ?? "•"
                        if let check = (item as? ListItem)?.checkbox {
                            switch check {
                            case .checked: marker = "☑"
                            case .unchecked: marker = "☐"
                            }
                        }
                        output.append(.item(marker, blocks(item, depth: depth + 1)))
                    }
                case is Table:
                    let raw = restore(node.format())
                    if let table = MarkdownTableModel.parse(raw) { output.append(.table(table)) }
                    else { output.append(.code("", raw)) }
                case is Paragraph, is Heading:
                    output += paragraph(node)
                default: output.append(.paragraph([.text(AttributedString(restore(node.format())))], level: 0))
                }
            }
            return output
        }

        func paragraph(_ parent: Markup) -> [MessageBlock] {
            let level = (parent as? Heading)?.level ?? 0
            var result: [MessageBlock] = []
            var parts: [MessagePart] = []
            func media(_ url: URL, label: String, image: Bool) -> Bool {
                guard url.scheme?.lowercased() == "https", url.host != nil else { return false }
                let ext = url.pathExtension.lowercased()
                let movie = ["mp4", "mov", "m4v", "m3u8"].contains(ext)
                guard image || movie || ["png", "jpg", "jpeg", "gif", "webp", "heic"].contains(ext) else { return false }
                flush()
                result.append(.media(url, label, video: movie))
                return true
            }
            func flush() {
                guard !parts.isEmpty else { return }
                result.append(.paragraph(parts, level: level))
                parts.removeAll(keepingCapacity: true)
            }
            func walk(_ node: Markup, style: InlinePresentationIntent = [], link: URL? = nil,
                      color: MessageColor? = nil) {
                func append(_ string: String, code: Bool = false) {
                    guard !string.isEmpty else { return }
                    var a = AttributedString(string)
                    a.inlinePresentationIntent = code ? style.union(.code) : style
                    a.link = link
                    parts.append(.text(a, color: color))
                }
                var next = style
                var target = link
                switch node {
                case is Paragraph, is Heading: break
                case let html as InlineHTML: append(restore(html.rawHTML)); return
                case let text as Markdown.Text:
                    if link == nil, text.string.hasPrefix("https://"),
                       !text.string.contains(where: { $0.isWhitespace }),
                       let url = URL(string: text.string), media(url, label: "", image: false) { return }
                    fragments(text.string) { s, isMath in
                        guard isMath else { append(s); return }
                        let display = s.hasPrefix("$$") || s.hasPrefix("\\[")
                        let n = s.hasPrefix("$") && !display ? 1 : 2
                        let tex = String(s.dropFirst(n).dropLast(n)).trimmingCharacters(in: .whitespacesAndNewlines)
                        if display { flush(); result.append(.formula(tex)) }
                        else { parts.append(.math(tex)) }
                    }
                    return
                case is LineBreak, is SoftBreak: append("\n"); return
                case let code as InlineCode: append(restore(code.code), code: true); return
                case is Strong: next.insert(.stronglyEmphasized)
                case is Emphasis: next.insert(.emphasized)
                case is Strikethrough: next.insert(.strikethrough)
                case is Markdown.Image, is Markdown.Link:
                    let image = node as? Markdown.Image
                    let raw = restore(image?.source ?? (node as? Markdown.Link)?.destination ?? "")
                    let label = restore(image?.plainText ?? (node as? Markdown.Link)?.plainText ?? "")
                    if let url = URL(string: raw), media(url, label: label, image: image != nil) { return }
                    if image != nil { append(label.isEmpty ? raw : label); return }
                    if let url = URL(string: raw), ["http", "https", "mailto"].contains(url.scheme?.lowercased() ?? "") {
                        target = url
                    }
                default: append(restore(node.format())); return
                }
                let spans = hasHTML ? MessageColor.spans(in: node) : [:]
                var active: [MessageColor.Span] = []
                for (index, child) in node.children.enumerated() {
                    if let span = spans[index] {
                        active.append(span)
                    } else if active.last?.end == index {
                        active.removeLast()
                    } else {
                        walk(child, style: next, link: target, color: active.last?.color ?? color)
                    }
                }
            }
            walk(parent)
            flush()
            return result
        }
    }
}
