import SwiftUI
import Charts
import AVKit
import SwiftMath

struct MessageBlocks: View {
    @Environment(\.colorScheme) private var colorScheme
    let blocks: [MessageBlock]
    let font: Font
    let ink: Color
    var depth = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(blocks.indices, id: \.self) { index in
                content(blocks[index])
                    .padding(.top, index == 0 ? 0 : spacing(blocks[index]))
            }
        }
        .font(font)
        .lineLimit(nil)
        .fixedSize(horizontal: false, vertical: true)
        .foregroundStyle(ink)
        .tint(ink)
    }

    private func spacing(_ block: MessageBlock) -> CGFloat {
        switch block {
        case .item: return 6
        case .paragraph(_, let level) where level > 0: return 18
        default: return 11
        }
    }

    private func nested(_ children: [MessageBlock]) -> MessageBlocks {
        MessageBlocks(blocks: children, font: font, ink: ink, depth: depth + 1)
    }

    @ViewBuilder private func content(_ block: MessageBlock) -> some View {
        switch block {
        case let .paragraph(parts, level):
            let line = parts.reduce(Text(verbatim: "")) { line, part in
                switch part {
                case .text(var value, let color):
                    if let color {
                        value.foregroundColor = Color(hex: color.readableRGB(dark: colorScheme == .dark),
                                                      alpha: color.alpha)
                    }
                    if value.inlinePresentationIntent?.contains(.code) == true {
                        value.backgroundColor = Color.gray.opacity(0.13)
                        value.font = Font.system(.callout, design: .monospaced)
                    }
                    if value.link != nil { value.underlineStyle = .single }
                    return line + Text(value)
                case .math(let tex):
                    if let image = Equation.image(tex, display: false, dark: colorScheme == .dark), image.size.width < 235 {
                        return line + Text(Image(uiImage: image)).baselineOffset(-3)
                    }
                    return line + Text(verbatim: tex).font(.system(.body, design: .monospaced))
                }
            }
            if level == 0 {
                line.fixedSize(horizontal: false, vertical: true)
            } else {
                line.font(heading(level)).accessibilityAddTraits(.isHeader)
                    .fixedSize(horizontal: false, vertical: true)
            }
        case let .item(marker, children):
            HStack(alignment: .firstTextBaseline, spacing: 7) {
                Text(verbatim: marker).monospacedDigit()
                    .frame(minWidth: depth < 3 ? 16 : 8, alignment: .trailing)
                nested(children)
            }
        case .quote(let children):
            nested(children).opacity(0.8).padding(.leading, 13).padding(.vertical, 3)
                .overlay(alignment: .leading) {
                    Capsule().fill(ink.opacity(0.28)).frame(width: 3)
                }
        case .rule: Divider().padding(.vertical, 4)
        case .table(let model): MarkdownTable(model: model)
        case let .code(language, code): CodePanel(language: language, code: code)
        case .formula(let tex):
            ScrollView(.horizontal, showsIndicators: false) {
                Group {
                    if let image = Equation.image(tex, display: true, dark: colorScheme == .dark) {
                        Image(uiImage: image).accessibilityLabel(Text(verbatim: tex))
                    } else {
                        Text(verbatim: tex)
                            .font(.system(.body, design: .monospaced))
                            .textSelection(.enabled)
                    }
                }.padding(12)
            }
            .background(Palette.cardSoft, in: RoundedRectangle(cornerRadius: 12))
        case let .media(url, label, video):
            MessageMedia(url: url, label: label, video: video).id(url)
        case .card(let card):
            MessageCardView(card: card).id(card.title)
        case .chart(let chart):
            MessageChartView(chart: chart).id(chart)
        case .timeline(let timeline):
            MessageTimelineView(timeline: timeline)
        }
    }

    private func heading(_ level: Int) -> Font {
        if VisualTheme.isStudio { return .studio(level == 1 ? 19 : level == 2 ? 16 : 14, relativeTo: .headline).bold() }
        switch level {
        case 1: return .title2.bold()
        case 2: return .title3.bold()
        case 3: return .headline
        case 4: return .body.bold()
        default: return .callout.bold()
        }
    }
}

private extension MessageColor {
    // 仅在背景与文字太接近时，逐步向白或黑混合，尽量保留原色。
    func readableRGB(dark: Bool) -> UInt32 {
        func linear(_ c: Double) -> Double {
            c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
        }
        var r = Double(rgb >> 16) / 255
        var g = Double((rgb >> 8) & 255) / 255
        var b = Double(rgb & 255) / 255
        for _ in 0..<8 {
            let luminance = 0.2126 * linear(r) + 0.7152 * linear(g) + 0.0722 * linear(b)
            if dark ? luminance >= 0.23 : luminance <= 0.22 { break }
            let offset = dark ? 0.1 : 0.0
            r = 0.9 * r + offset
            g = 0.9 * g + offset
            b = 0.9 * b + offset
        }
        func byte(_ component: Double) -> UInt32 { UInt32((component * 255).rounded()) }
        return (byte(r) << 16) | (byte(g) << 8) | byte(b)
    }
}

private enum Equation {
    static let cache: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.totalCostLimit = 12 * 1024 * 1024
        return cache
    }()

    static func image(_ tex: String, display: Bool, dark: Bool) -> UIImage? {
        guard !tex.isEmpty, tex.count <= 512 else { return nil }
        let key = "\(dark):\(display):\(tex)" as NSString
        if let image = cache.object(forKey: key) { return image }
        // SwiftMath 1.8.1 的绘制层只读 #RRGGBB。只改颜色参数，保留公式正文和原文回退。
        var valid = true
        let latex = tex.replacing(#/\\textcolor\s*\{([^{}]*)\}/#) { match in
            guard let color = MessageColor(String(match.1)) else {
                valid = false
                return String(match.0)
            }
            let hex = String(format: "#%06X", color.readableRGB(dark: dark))
            return "\\textcolor{\(hex)}"
        }
        guard valid else { return nil }
        var math = MathImage(latex: latex, fontSize: display ? 20 : 16,
                             textColor: dark ? .white : .black, labelMode: display ? .display : .text)
        let (error, image, _) = math.asImage()
        guard error == nil, let image else { return nil }
        cache.setObject(image, forKey: key, cost: Int(image.size.width * image.size.height * image.scale * image.scale * 4))
        return image
    }
}

private struct CodePanel: View {
    let language: String
    let code: String
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(verbatim: language.isEmpty ? "代码" : language).lineLimit(1)
                Spacer()
                Button {
                    UIPasteboard.general.string = code
                    copied = true
                } label: {
                    Label(copied ? "已复制" : "复制", systemImage: copied ? "checkmark" : "doc.on.doc")
                }.buttonStyle(.plain)
            }
            .font(.caption.weight(.medium)).foregroundStyle(Palette.dim)
            .padding(.horizontal, 13).padding(.vertical, 10)
            Divider()
            ScrollView(.horizontal) {
                Text(verbatim: code.hasSuffix("\n") ? String(code.dropLast()) : code)
                    .font(.system(.footnote, design: .monospaced))
                    .lineSpacing(3).fixedSize().textSelection(.enabled).padding(13)
            }
        }
        .background(Palette.cardSoft, in: RoundedRectangle(cornerRadius: 13))
        .onChange(of: code) { _ in copied = false }
        .task(id: copied) {
            guard copied else { return }
            do { try await Task.sleep(nanoseconds: 1_500_000_000) } catch { return }
            copied = false
        }
    }
}

private struct VisualPanel: ViewModifier {
    @Environment(\.colorScheme) private var scheme

    func body(content: Content) -> some View {
        let dark = scheme == .dark
        let ink = dark ? Color.primary : Palette.ink
        let surface = dark ? Color(uiColor: .secondarySystemBackground) : Palette.cardSoft
        content
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .foregroundStyle(ink).tint(ink)
            .background(surface, in: RoundedRectangle(cornerRadius: VisualTheme.isStudio ? 3 : 14))
    }
}

private struct MessageChartView: View {
    let chart: MessageChart

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let title = chart.title {
                Text(verbatim: title).font(.headline).accessibilityAddTraits(.isHeader)
            }
            if chart.kind == .pie {
                MessagePie(points: chart.points)
            } else {
                plot
                DisclosureGroup("查看数据") {
                    ForEach(chart.points) { point in
                        HStack(alignment: .firstTextBaseline) {
                            Text(verbatim: point.label)
                            Spacer()
                            Text(verbatim: point.displayValue).monospacedDigit()
                        }
                        .accessibilityElement(children: .combine)
                    }
                }
                .font(.footnote)
                .frame(minHeight: 44)
            }
        }
        .modifier(VisualPanel())
    }

    private var plot: some View {
        let values = chart.points.map(\.value)
        let low = min(0, values.min() ?? 0)
        let high = max(0, values.max() ?? 0)
        let domain = low...(low == high ? 1 : high)
        return GeometryReader { viewport in
            ScrollView(.horizontal) {
                Chart(chart.points) { point in
                    if chart.kind == .line {
                        LineMark(x: .value("项目", point.label), y: .value("数值", point.value))
                            .foregroundStyle(Color.blue)
                        PointMark(x: .value("项目", point.label), y: .value("数值", point.value))
                            .foregroundStyle(Color.blue)
                    } else {
                        BarMark(x: .value("项目", point.label), y: .value("数值", point.value))
                            .foregroundStyle(Color.blue)
                            .cornerRadius(3)
                    }
                }
                .chartYScale(domain: domain)
                .chartXAxis {
                    AxisMarks(values: chart.points.map(\.label)) { tick in
                        AxisValueLabel {
                            if let label = tick.as(String.self) {
                                Text(verbatim: label).lineLimit(1).frame(maxWidth: 56)
                            }
                        }
                    }
                }
                .frame(width: max(viewport.size.width, CGFloat(chart.points.count) * 62 + 50), height: 180)
                .padding(.vertical, 6)
            }
        }
        .frame(height: 202)
    }
}

private extension MessageChart.Point {
    var displayValue: String {
        let number = String(value)
        return number.hasSuffix(".0") ? String(number.dropLast(2)) : number
    }
}

private struct MessagePie: View {
    struct Slice: Identifiable {
        let point: MessageChart.Point
        let color: Color
        let share: Double
        var id: String { point.label }
    }
    let slices: [Slice]

    init(points: [MessageChart.Point]) {
        let colors: [Color] = [.blue, .orange, .teal, .purple, .pink, .indigo, .green, .brown]
        let total = points.reduce(0.0) { $0 + $1.value }
        slices = zip(points, colors).map { point, color in
            Slice(point: point, color: color, share: point.value / total)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            pie.frame(height: 164)
                .frame(maxWidth: .infinity)
                .accessibilityHidden(true)
            ForEach(slices) { slice in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Circle().fill(slice.color).frame(width: 9, height: 9)
                    Text(verbatim: slice.point.label)
                    Spacer(minLength: 4)
                    Text(verbatim: slice.point.displayValue).monospacedDigit()
                    Text(slice.share, format: .percent.precision(.fractionLength(0...1)))
                        .monospacedDigit().opacity(0.8)
                }
                .font(.footnote)
                .accessibilityElement(children: .combine)
            }
        }
    }

    @ViewBuilder private var pie: some View {
        if #available(iOS 17.0, *) {
            Chart(slices.filter { $0.share > 0 }) { slice in
                SectorMark(angle: .value("占比", slice.share))
                    .foregroundStyle(slice.color)
            }
            .chartLegend(.hidden)
        } else {
            // iOS 16 没有 SectorMark。使用同一套比例、顺序和图例，从正上方顺时针绘制。
            Canvas { context, size in
                let center = CGPoint(x: size.width / 2, y: size.height / 2)
                let radius = min(size.width, size.height) / 2
                var start = -90.0
                for slice in slices where slice.share > 0 {
                    let end = start + 360 * slice.share
                    var path = Path()
                    path.move(to: center)
                    path.addArc(center: center, radius: radius, startAngle: .degrees(start),
                                endAngle: .degrees(end), clockwise: false)
                    path.closeSubpath()
                    context.fill(path, with: .color(slice.color))
                    start = end
                }
            }
        }
    }
}

private struct MessageTimelineView: View {
    let timeline: MessageTimeline
    @ScaledMetric(relativeTo: .caption) private var dot: CGFloat = 10

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let title = timeline.title {
                Text(verbatim: title).font(.headline).padding(.bottom, 14)
                    .accessibilityAddTraits(.isHeader)
            }
            ForEach(timeline.events) { event in
                let last = event.id == timeline.events.last?.id
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: event.time).font(.caption.bold()).monospacedDigit()
                    Text(verbatim: event.text)
                }
                .padding(.leading, dot + 12)
                .padding(.bottom, last ? 0 : 16)
                .background(alignment: .topLeading) {
                    ZStack(alignment: .top) {
                        if !last {
                            Rectangle().fill(Color.blue.opacity(0.3))
                                .frame(width: 2).offset(y: dot / 2 + 3)
                        }
                        Circle().fill(Color.blue).frame(width: dot, height: dot).padding(.top, 3)
                    }
                }
                .accessibilityElement(children: .combine)
            }
        }
        .modifier(VisualPanel())
    }
}

private struct MessageMedia: View {
    let url: URL
    let label: String
    let video: Bool
    @State private var player: AVPlayer?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if video {
                if let player {
                    VideoPlayer(player: player).aspectRatio(16/9, contentMode: .fit)
                        .clipShape(RoundedRectangle(cornerRadius: 12))
                        .onDisappear { player.pause() }
                } else {
                    Button {
                        let next = AVPlayer(url: url)
                        player = next
                        next.play()
                    } label: {
                        Label("播放视频", systemImage: "play.circle.fill")
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .background(Palette.cardSoft, in: RoundedRectangle(cornerRadius: 12))
                    }.buttonStyle(.plain)
                        .aspectRatio(16/9, contentMode: .fit)
                }
            } else {
                RemoteChatPicture(url: url, label: label)
            }
            if video {
                ChatVideoExport(url: url)
            }
            Link(destination: url) {
                Text(verbatim: label.isEmpty || label == url.absoluteString ? (url.host ?? "打开原文件") : label)
                    .font(.caption).foregroundStyle(Palette.dim).lineLimit(2)
            }
        }
    }
}

private struct MessageCardView: View {
    let card: MessageCard
    @State private var selected: Set<Int> = []

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(verbatim: card.title).font(.headline)
            if let body = card.body { Text(RichTextCache.shared.attributed(for: body)) }
            if let items = card.items {
                ForEach(items.indices, id: \.self) { i in
                    Button {
                        if !selected.insert(i).inserted { selected.remove(i) }
                    } label: {
                        Label {
                            Text(verbatim: items[i]).strikethrough(selected.contains(i))
                        } icon: {
                            Image(systemName: selected.contains(i) ? "checkmark.circle.fill" : "circle")
                        }
                    }.buttonStyle(.plain)
                }
            }
            if let raw = card.url, let url = URL(string: raw), url.scheme == "https", let host = url.host {
                Divider()
                Link(destination: url) { Label(host, systemImage: "arrow.up.right").font(.footnote) }
            }
        }
        .padding(14).frame(maxWidth: .infinity, alignment: .leading)
        .background(Palette.cardSoft, in: RoundedRectangle(cornerRadius: 14))
    }
}
