import Foundation
import Combine

/// 每个阶段保留最近 60 次样本。报告不包含端口、设备标识、坐标、输入内容或截图路径。
@MainActor
final class NearPhoneTimings: ObservableObject {
    static let shared = NearPhoneTimings()
    struct Row: Identifiable {
        var id: String { label }
        let label: String
        var samples: [Double]
        var value: String { String(format: "%.1f ms", samples.last ?? 0) }
        var summary: String {
            let values = samples.sorted()
            let median = (values[(values.count - 1) / 2] + values[values.count / 2]) / 2
            let p95 = values[Int(ceil(Double(values.count) * 0.95)) - 1]
            return "\(label)  \(value)  n=\(values.count)  " + String(format: "P50 %.1f ms  P95 %.1f ms", median, p95)
        }
    }
    @Published private(set) var rows: [Row] = []
    var report: String {
        (["Near · 本机直连 · 最近 60 次用时（含失败和取消的阶段）"] + rows.map(\.summary)).joined(separator: "\n")
    }

    func start(_ label: String) -> () -> Void {
        let begin = DispatchTime.now().uptimeNanoseconds
        var recorded = false
        return { [weak self] in
            // 连接成功时立即记账，提前返回或抛错则由 defer 补记。
            guard !recorded else { return }
            recorded = true
            let ms = Double(DispatchTime.now().uptimeNanoseconds - begin) / 1_000_000
            guard let self else { return }
            var samples = self.rows.first(where: { $0.label == label })?.samples ?? []
            samples.append(ms)
            if samples.count > 60 { samples.removeFirst() }
            let row = Row(label: label, samples: samples)
            if let index = self.rows.firstIndex(where: { $0.label == label }) { self.rows[index] = row }
            else { self.rows.append(row) }
            NearLog.log("phone.time", "\(label) \(row.value)")
        }
    }
}
