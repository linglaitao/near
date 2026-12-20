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

    case idle = "Kangelidle"
    case smile = "Kangel_happy_with_hand_on_face"
    case look = "Kangel_side_eyes"
    case glasses = "Kangel_glasses"
    case explain = "Kangel_hands_up_explaining"
    case point = "Kangel_pointaing_with_glasses"
    case phone = "Kangel_looking_at_her_phone_then_show_to_the_veiwer"
    case pray = "Kangel_praying"
    case sad = "Kangel_eyes_close_sad"
    case worry = "Kangel_worry_during_Sponsorship_2_superchat_reaction"
    case cry = "Kangel_crying"
    case cheer = "Kangel_waving_happily"
    case read = "Kangel_in_Kangel_explain_with_glasses_superchat_reaction"
    case talk = "Kangel_explain_hands_up"

    var url: URL? {
        Bundle.main.url(forResource: rawValue, withExtension: "gif", subdirectory: "StudioCast")
    }
}

private enum StudioSequence: Equatable {
    case idle, thinking, working, browsing, waiting, completed, failed

    var poses: [StudioPose] {
        switch self {
        case .idle: return [.idle, .look, .smile, .cheer, .idle, .rest, .smile]
        case .thinking: return [.think, .look, .glasses, .read, .think, .pray]
        case .working: return [.talk, .explain, .glasses, .point, .read, .play]
        case .browsing: return [.phone, .read, .point, .glasses, .look]
        case .waiting: return [.pray, .look, .idle, .peace]
        case .completed: return [.cheer, .peace, .award, .kiss, .smile]
        case .failed: return [.worry, .sad, .cry, .pray, .look]
        }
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
    @State private var wasBusy = false
    @State private var requested: StudioSequence = .idle

    private var activity: StudioSequence {
        if phase == "fail" { return .failed }
        if phase == "waiting" { return .waiting }
        if browsing { return .browsing }
        if busy { return tool ? .working : .thinking }
        return .idle
    }

    private struct Signal: Equatable {
        let state: StudioSequence
        let busy: Bool
    }

    private enum Playback: Equatable {
        case paused, still(StudioSequence), moving
    }

    private var playback: Playback {
        guard scene == .active else { return .paused }
        return reduce || !animate ? .still(activity) : .moving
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
        .onChange(of: Signal(state: activity, busy: busy)) { next in
            if wasBusy && !next.busy && phase == "idle" && playback == .moving {
                requested = .completed
            } else {
                requested = next.state
            }
            wasBusy = next.busy
        }
        .task(id: playback) {
            guard !Task.isCancelled else { return }
            wasBusy = busy
            requested = activity
            switch playback {
            case .paused: return
            case .still(let state): await play(state, still: true)
            case .moving: await play(activity, still: false)
            }
        }
    }

    // Coalesce rapid engine events. Read the latest state only after the
    // current GIF has displayed its final frame for the full encoded delay.
    @MainActor
    private func play(_ initial: StudioSequence, still: Bool) async {
        var sequence = initial
        var last: StudioPose?
        while !Task.isCancelled {
            var played = false
            for pose in sequence.poses {
                guard !Task.isCancelled else { return }
                if pose == last { continue }
                let decode = Task.detached(priority: .userInitiated) { StudioClip.load(pose) }
                let result = await withTaskCancellationHandler(operation: { await decode.value },
                                                               onCancel: { decode.cancel() })
                guard !Task.isCancelled else { return }
                guard let clip = result else { continue }
                unavailable = false
                played = true
                last = pose
                for i in clip.frames.indices {
                    guard !Task.isCancelled else { return }
                    frame = clip.frames[i]
                    guard !still else { return }
                    do { try await Task.sleep(nanoseconds: clip.delays[i]) } catch { return }
                }
                if requested != sequence { break }
            }

            if requested != sequence {
                sequence = requested
            } else if !played {
                // A damaged queue must never loop a single surviving clip.
                unavailable = last == nil
                return
            } else if sequence == .completed {
                // Completion is a transient event; the engine is already idle.
                requested = .idle
                sequence = .idle
            }
        }
    }
}
