import Foundation
import Markdown

enum MessagePart {
    case text(AttributedString)
    case math(String)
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
        let blocks = Parser(formulas: formulas).blocks(Document(parsing: source, options: [.disableSmartOpts]), depth: 0)
        // 只有引用定义等不产生可见节点的输入，仍应能读到原文。
        if blocks.isEmpty, !input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return [.paragraph([.text(AttributedString(input))], level: 0)]
        }
        return blocks
    }

    private struct Parser {
        let formulas: [String]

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
                    if ["math", "latex", "tex"].contains(language.lowercased()) {
                        output.append(.formula(raw))
                    } else if ["near-card", "card"].contains(language.lowercased()),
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
            func walk(_ node: Markup, style: InlinePresentationIntent = [], link: URL? = nil) {
                func append(_ string: String) {
                    guard !string.isEmpty else { return }
                    var a = AttributedString(string)
                    a.inlinePresentationIntent = style
                    a.link = link
                    parts.append(.text(a))
                }
                var next = style
                var target = link
                switch node {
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
                case let code as InlineCode:
                    var a = AttributedString(restore(code.code))
                    a.inlinePresentationIntent = style.union(.code)
                    a.link = link
                    parts.append(.text(a))
                    return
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
                for child in node.children { walk(child, style: next, link: target) }
            }
            for child in parent.children { walk(child) }
            flush()
            return result
        }
    }
}
