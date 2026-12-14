import Foundation
import Vision
import UIKit

// MARK: - 认图里的字（`vision` 工具）
//
// 路线图 3.1 最后一个空缺。以前没有这条 —— 她能拿到照片路径、能截图，
// 但**看不懂图里的字**。
//
// 用系统自带 `VNRecognizeTextRequest`：
//   · 离线，不联网，不花钱
//   · `recognitionLanguages` 给 `zh-Hans` + `en-US` —— 中英混排的图才认得出
//   · `recognitionLevel = .accurate`（`.fast` 认中文错得离谱）
//   · 结果**带坐标**（归一化的 boundingBox）—— 她要「点那个按钮」时按
//     坐标换算成屏幕点，这一步别忘了
//
// **不要在主线程做**：一张 1200 万像素的图，OCR 要 1~3 秒，主线程直接卡死

enum NearVision {

    struct Line {
        let text: String
        /// 归一化坐标（0…1，左下原点 —— Vision 的约定，不是 UIKit 的左上原点）
        let x: Double
        let y: Double
        let w: Double
        let h: Double
        let confidence: Double
    }

    /// 认一张图里的字。**在后台线程做**，回调在主线程
    static func recognize(image: UIImage,
                          completion: @escaping ([Line]?, String?) -> Void) {
        guard let cg = image.cgImage else {
            DispatchQueue.main.async { completion(nil, "这张图拿不到像素（cgImage 是 nil）") }
            return
        }
        let box = orientationValue(of: image)
        DispatchQueue.global(qos: .userInitiated).async {
            let req = VNRecognizeTextRequest()
            req.recognitionLevel = .accurate
            // 中英混排：中文优先，英文兜底。
            // **顺序有讲究** —— Vision 按这个顺序尝试，中文排第一才不会把
            // 汉字认成乱码的拉丁字母
            req.recognitionLanguages = ["zh-Hans", "en-US"]
            req.usesLanguageCorrection = true

            let handler = VNImageRequestHandler(cgImage: cg, orientation: box, options: [:])
            do {
                try handler.perform([req])
            } catch {
                DispatchQueue.main.async {
                    completion(nil, "识别失败：\(error.localizedDescription)")
                }
                return
            }
            let out: [Line] = (req.results ?? []).compactMap { obs in
                guard let top = obs.topCandidates(1).first else { return nil }
                let b = obs.boundingBox
                return Line(text: top.string,
                            x: Double(b.minX), y: Double(b.minY),
                            w: Double(b.width), h: Double(b.height),
                            confidence: Double(top.confidence))
            }
            DispatchQueue.main.async { completion(out, nil) }
        }
    }

    /// `UIImage.imageOrientation` → `CGImagePropertyOrientation`。
    ///
    /// **这张表不能省。** 相机拍的图常常带 EXIF 旋转变（`imageOrientation`
    /// 不是 `.up`），直接拿 cgImage 去认会把横图当竖图 —— 字全是躺着的，
    /// Vision 认不出。这里逐项映射，不偷懒
    static func orientationValue(of image: UIImage) -> CGImagePropertyOrientation {
        switch image.imageOrientation {
        case .up: return .up
        case .down: return .down
        case .left: return .left
        case .right: return .right
        case .upMirrored: return .upMirrored
        case .downMirrored: return .downMirrored
        case .leftMirrored: return .leftMirrored
        case .rightMirrored: return .rightMirrored
        @unknown default: return .up
        }
    }

    /// 结果 → 一行字。**给模型看的**：原文 + 坐标（让它能接着点那个位置）
    static func format(_ lines: [Line]) -> String {
        if lines.isEmpty { return "图里没认出文字" }
        // 从上到下、从左到右排 —— Vision 给的是按识别顺序，不一定按位置
        let sorted = lines.sorted { a, b in
            // y 越大越靠上（Vision 是左下原点）
            if abs(a.y - b.y) > 0.02 { return a.y > b.y }
            return a.x < b.x
        }
        var out = "认出 \(sorted.count) 行："
        for l in sorted {
            // 坐标只给两位小数，省 token；置信度低于 0.5 标一句低
            let low = l.confidence < 0.5 ? "（置信度低）" : ""
            out += String(format: "\n· %@  [x=%.2f y=%.2f w=%.2f h=%.2f]%@",
                          l.text, l.x, l.y, l.w, l.h, low)
        }
        return out
    }
}
