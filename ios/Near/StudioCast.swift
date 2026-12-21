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

private struct StudioStill: @unchecked Sendable {
    let image: CGImage

    nonisolated static func load(_ pose: StudioPose) async -> Self? {
        guard let url = pose.url,
              let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
        return Self(image: image)
    }
}

struct StudioCast<Fallback: View>: View {
    let busy: Bool
    let phase: String
    let tool: Bool
    let browsing: Bool
    @ViewBuilder var fallback: () -> Fallback
    @State private var still: StudioStill?
    @State private var unavailable = false
    @State private var completed = false

    private var pose: StudioPose {
        if phase == "fail" { return .worry }
        if phase == "waiting" { return .pray }
        if browsing { return .read }
        if busy && tool { return .glasses }
        if busy { return .think }
        if completed && phase == "idle" { return .smile }
        return .idle
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            if unavailable {
                fallback()
            } else if let still {
                Image(decorative: still.image, scale: 1, orientation: .up)
                    .resizable().interpolation(.none).scaledToFit()
                    .accessibilityHidden(false).accessibilityLabel("超天酱")
            } else {
                ProgressView()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
        .onChange(of: busy) { active in
            completed = !active && phase == "idle"
        }
        .task(id: pose) { [pose] in
            // Keep the last still through brief tool/browser transitions.
            if still != nil {
                do { try await Task.sleep(nanoseconds: 400_000_000) } catch { return }
            }
            guard !Task.isCancelled else { return }
            let image = await StudioStill.load(pose)
            guard !Task.isCancelled else { return }
            if let image { still = image }
            unavailable = still == nil
        }
    }
}
