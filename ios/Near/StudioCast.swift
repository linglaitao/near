import SwiftUI
import ImageIO

enum StudioPose: String, CaseIterable {
    case wave = "KAngel-waving-excited"
    case kiss = "KAngel-kiss-blow"
    case play = "KAngel-ball-bounce"
    case peace = "KAngel-peace-shine"
    case rest = "KAngel-sleepytime"
    case failure = "KAngel-stress-breakdown"
    case snack = "KAngel-icecream"
    case think = "KNAGEL_THINKING"
    case happy = "Crazy_Knagel_happy"
    case award = "KAngel_100k_silver_award"
    case browse = "KAngel-riding-something"

    var url: URL? {
        Bundle.main.url(forResource: rawValue, withExtension: "gif", subdirectory: "StudioCast")
    }
}

private struct StudioClip: @unchecked Sendable {
    let frames: [CGImage]
    let delays: [UInt64]

    static func load(_ pose: StudioPose) -> Self? {
        guard let url = pose.url, let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        var images: [CGImage] = []
        var times: [UInt64] = []
        for i in 0..<CGImageSourceGetCount(source) {
            guard !Task.isCancelled,
                  let image = CGImageSourceCreateImageAtIndex(source, i, nil) else { return nil }
            let props = CGImageSourceCopyPropertiesAtIndex(source, i, nil) as? [String: Any]
            let gif = props?[kCGImagePropertyGIFDictionary as String] as? [String: Any]
            let delay = (gif?[kCGImagePropertyGIFUnclampedDelayTime as String] as? NSNumber)
                ?? (gif?[kCGImagePropertyGIFDelayTime as String] as? NSNumber)
            times.append(UInt64(max(0.02, delay?.doubleValue ?? 0.1) * 1_000_000_000))
            images.append(image)
        }
        return images.isEmpty ? nil : Self(frames: images, delays: times)
    }
}

struct StudioCast<Fallback: View>: View {
    let busy: Bool
    let phase: String
    let tool: Bool
    let browsing: Bool
    @ViewBuilder var fallback: () -> Fallback
    @Environment(\.accessibilityReduceMotion) private var reduce
    @Environment(\.scenePhase) private var scene
    @AppStorage("near.animOn") private var animate = true
    @State private var frame: CGImage?
    @State private var unavailable = false
    @State private var idle: StudioPose = .wave
    @State private var finished = false
    @State private var turn = 0

    private var pose: StudioPose {
        if phase == "fail" { return .failure }
        if phase == "waiting" { return .peace }
        if browsing { return .browse }
        if busy { return tool ? .play : .think }
        if finished { return [StudioPose.kiss, .happy, .award][turn % 3] }
        return idle
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            if unavailable {
                fallback()
            } else if let frame {
                Image(decorative: frame, scale: 1, orientation: .up)
                    .resizable().interpolation(.none).scaledToFit()
                    .accessibilityHidden(false).accessibilityLabel("超天酱")
            } else {
                ProgressView()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
        .onChange(of: busy) { running in
            finished = !running && phase == "idle"
            if running { turn += 1 }
        }
        .task(id: finished) {
            guard finished else { return }
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            if !Task.isCancelled { finished = false }
        }
        .task(id: busy || reduce || !animate || scene != .active) {
            idle = .wave
            guard !busy, !reduce, animate, scene == .active else { return }
            let cycle: [StudioPose] = [.wave, .peace, .snack, .wave, .rest]
            var index = 0
            while !Task.isCancelled {
                do { try await Task.sleep(nanoseconds: 12_000_000_000) } catch { return }
                index = (index + 1) % cycle.count
                idle = cycle[index]
            }
        }
        .task(id: pose.rawValue + String(reduce || !animate) + String(scene == .active)) {
            guard scene == .active else { return }
            let selected = pose
            let decode = Task.detached(priority: .userInitiated) { StudioClip.load(selected) }
            let result = await withTaskCancellationHandler(operation: { await decode.value },
                                                           onCancel: { decode.cancel() })
            guard !Task.isCancelled else { return }
            guard let clip = result else { unavailable = true; frame = nil; return }
            unavailable = false
            var i = 0
            while !Task.isCancelled {
                frame = clip.frames[i]
                guard !reduce, animate else { return }
                do { try await Task.sleep(nanoseconds: clip.delays[i]) } catch { return }
                i = (i + 1) % clip.frames.count
            }
        }
    }
}
