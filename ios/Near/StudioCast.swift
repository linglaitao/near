import SwiftUI
import ImageIO

struct StudioCast: View {
    enum Activity { case idle, thinking, working, waiting, failed }
    let activity: Activity
    @Environment(\.scenePhase) private var scene
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var latest: Activity = .idle
    @State private var frame: CGImage?

    private enum Clip: String {
        case blink = "Kangelidle"
        case smile = "Kangel_in_Kangel_explain_with_glasses_superchat_reaction"
        case wave = "Kangel_waving_happily"
        case think = "KNAGEL_THINKING"
        case look = "Crazy_Knagel_looking"
        case puzzled = "Kangel_conspiract_theory_super_chat_reaction"
        case happy = "Crazy_Knagel_happy"
        case explain = "Kangel_explain_hands_up"
        case raiseHand = "Crazy_Knagel_one_hands_up"
    }

    private static let portrait: CGImage? = {
        guard let url = Bundle.main.url(forResource: "Kangelidle", withExtension: "gif", subdirectory: "StudioCast"),
              let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }()

    @AppStorage("near.animOn") private var animationsEnabled = true
    private var enabled: Bool { scene == .active && !reduceMotion && animationsEnabled }

    var body: some View {
        Group {
            if let image = (enabled ? frame : nil) ?? Self.portrait {
                Image(decorative: image, scale: 1, orientation: .up)
                    .resizable().interpolation(.none).scaledToFit()
                    .accessibilityHidden(false).accessibilityLabel("超天酱")
            } else {
                Text("立绘未加载").font(.studio())
            }
        }
        .onChange(of: activity) { latest = $0 }
        .task(id: enabled) {
            guard enabled else { frame = nil; return }
            latest = activity
            do { try await runPlayback() } catch { /* View disappeared or paused. */ }
        }
    }

    private func reaction(from previous: Activity, to next: Activity) -> Clip? {
        switch next {
        case .idle: return previous == .thinking || previous == .working ? .wave : nil
        case .thinking: return previous == .waiting ? .happy : .think
        case .working: return .explain
        case .waiting: return .raiseHand
        case .failed: return .puzzled
        }
    }

    @MainActor private func runPlayback() async throws {
        var previous = activity
        var idleCount = 0
        while !Task.isCancelled {
            // Keep a still interval between clips and coalesce transient tool updates.
            try await Task.sleep(nanoseconds: 450_000_000)
            for _ in 0..<Int.random(in: 12...24) {
                if latest != previous { break }
                try await Task.sleep(nanoseconds: 200_000_000)
            }
            let next = latest
            if previous != next {
                let clip = reaction(from: previous, to: next)
                previous = next
                if let clip { try await playOnce(clip) }
            } else {
                idleCount += 1
                let subtle: Clip = idleCount.isMultiple(of: 6) ? .look : .smile
                try await playOnce(next == .idle && idleCount.isMultiple(of: 3) ? subtle : .blink)
            }
        }
    }

    @MainActor private func playOnce(_ clip: Clip) async throws {
        guard let url = Bundle.main.url(forResource: clip.rawValue, withExtension: "gif", subdirectory: "StudioCast"),
              let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return }
        defer { frame = nil }
        for index in 0..<CGImageSourceGetCount(source) {
            try Task.checkCancellation()
            guard let image = CGImageSourceCreateImageAtIndex(source, index, nil) else { return }
            let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any]
            let gif = properties?[kCGImagePropertyGIFDictionary] as? [CFString: Any]
            let delay = (gif?[kCGImagePropertyGIFUnclampedDelayTime] as? Double)
                ?? (gif?[kCGImagePropertyGIFDelayTime] as? Double) ?? 0.1
            frame = image
            try await Task.sleep(nanoseconds: UInt64(max(0.02, delay) * 1_000_000_000))
        }
    }
}
