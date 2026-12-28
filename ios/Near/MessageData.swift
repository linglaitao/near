import Foundation
import CoreFoundation

// 只接收能完整展示的字段。不要用 compactMap 静默丢行，任一行有误就回退整块。
private struct BlockFields {
    let values: [String: Any]
    let title: String?

    init?(_ raw: String, allowed: Set<String>) {
        guard raw.utf8.count <= 16_384,
              let object = try? JSONSerialization.jsonObject(with: Data(raw.utf8)),
              let fields = object as? [String: Any],
              allowed.isSuperset(of: fields.keys) else { return nil }
        values = fields
        if let value = fields["title"] {
            guard let text = Self.text(value, limit: 120) else { return nil }
            title = text
        } else {
            title = nil
        }
    }

    static func text(_ value: Any, limit: Int) -> String? {
        guard let string = value as? String, string.count <= limit,
              !string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return string
    }
}

struct MessageChart: Hashable {
    enum Kind: String { case line, bar, pie }
    struct Point: Identifiable, Hashable {
        let label: String
        let value: Double
        var id: String { label }
    }

    let kind: Kind
    let title: String?
    let points: [Point]

    init?(_ raw: String) {
        guard let fields = BlockFields(raw, allowed: ["title", "type", "data"]),
              let type = fields.values["type"] as? String, let kind = Kind(rawValue: type),
              let rows = fields.values["data"] as? [[Any]],
              (1...32).contains(rows.count), kind != .pie || rows.count <= 8 else { return nil }
        var labels = Set<String>()
        var points: [Point] = []
        for row in rows {
            // NSNumber 也会桥接 JSON 布尔值。拒绝布尔值和会使坐标刻度失真的极端数值。
            guard row.count == 2, let label = BlockFields.text(row[0], limit: 64),
                  labels.insert(label).inserted, let n = row[1] as? NSNumber,
                  CFGetTypeID(n) != CFBooleanGetTypeID() else { return nil }
            let value = n.doubleValue
            guard value.isFinite, value == 0 || (1e-12...1e15).contains(abs(value)),
                  kind != .pie || value >= 0 else { return nil }
            points.append(Point(label: label, value: value))
        }
        guard kind != .pie || points.contains(where: { $0.value > 0 }) else { return nil }
        self.kind = kind
        title = fields.title
        self.points = points
    }
}

struct MessageTimeline {
    struct Event: Identifiable {
        let id: Int
        let time: String
        let text: String
    }

    let title: String?
    let events: [Event]

    init?(_ raw: String) {
        guard let fields = BlockFields(raw, allowed: ["title", "events"]),
              let rows = fields.values["events"] as? [[String]],
              (1...32).contains(rows.count) else { return nil }
        var events: [Event] = []
        for (index, row) in rows.enumerated() {
            guard row.count == 2, let time = BlockFields.text(row[0], limit: 64),
                  let text = BlockFields.text(row[1], limit: 512) else { return nil }
            events.append(Event(id: index, time: time, text: text))
        }
        title = fields.title
        self.events = events
    }
}
