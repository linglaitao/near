import SwiftUI
import AVKit
import AVFoundation

@MainActor
struct TaskPiPButton: View {
    let busy: Bool
    let notice: (String) -> Void
    @ObservedObject private var pip = TaskPiP.shared

    init(busy: Bool, notice: @escaping (String) -> Void) {
        self.busy = busy
        self.notice = notice
    }

    var body: some View {
        if busy || pip.open {
            Button {
                pip.toggle(notice)
            } label: {
                Image(systemName: pip.open ? "pip.exit" : "pip.enter")
                    .frame(width: 36, height: 40)
                    .background(TaskVideoSource(layer: pip.layer).frame(width: 32, height: 16))
                    .contentShape(Rectangle())
            }
            .accessibilityLabel(pip.open ? "关闭任务画中画" : "开启任务画中画")
        }
    }
}

private struct TaskVideoSource: UIViewRepresentable {
    let layer: AVSampleBufferDisplayLayer
    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        layer.frame = CGRect(x: 0, y: 0, width: 32, height: 16)
        view.layer.addSublayer(layer)
        return view
    }
    func updateUIView(_ view: UIView, context: Context) {}
}

@MainActor
final class TaskPiP: NSObject, ObservableObject, AVPictureInPictureControllerDelegate, AVPictureInPictureSampleBufferPlaybackDelegate {
    static let shared = TaskPiP()
    let layer = AVSampleBufferDisplayLayer()
    @Published private(set) var open = false
    private var controller: AVPictureInPictureController?
    private var startup: Task<Void, Never>?
    private var notice: ((String) -> Void)?
    private var status = (key: "", title: "", progress: "")

    func update(key: String, title: String, progress: String) {
        status = (key, title.isEmpty ? "Near" : String(title.prefix(40)), progress)
        if open { drawFrame() }
    }

    func toggle(_ report: @escaping (String) -> Void) {
        if let controller {
            if startup != nil { reset() }
            else { controller.stopPictureInPicture() }
            return
        }
        guard AVPictureInPictureController.isPictureInPictureSupported() else {
            report("这台设备不支持画中画")
            return
        }
        // 前台点开时 BackgroundKeeper 尚未启动，保留录音和朗读已有的配置。
        do {
            let session = AVAudioSession.sharedInstance()
            if session.category == .ambient || session.category == .soloAmbient {
                try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            }
            try BackgroundKeeper.shared.activateAudio(session)
            BackgroundKeeper.shared.setPictureInPicture(true)
        } catch {
            report("画中画启动失败：" + error.localizedDescription)
            return
        }
        let source = AVPictureInPictureController.ContentSource(
            sampleBufferDisplayLayer: layer, playbackDelegate: self)
        let pip = AVPictureInPictureController(contentSource: source)
        pip.delegate = self
        pip.requiresLinearPlayback = true
        controller = pip
        notice = report
        open = true
        drawFrame()
        // 只在用户点开时等首帧就绪。运行期间完全由状态变化驱动。
        startup = Task {
            for _ in 0..<30 {
                guard !Task.isCancelled else { return }
                if pip.isPictureInPicturePossible {
                    startup = nil
                    pip.startPictureInPicture()
                    return
                }
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
            guard !Task.isCancelled else { return }
            reset("画中画暂不可用，请稍后重试")
        }
    }

    private func reset(_ message: String? = nil) {
        startup?.cancel()
        startup = nil
        controller?.delegate = nil
        controller?.contentSource = nil
        controller = nil
        layer.flushAndRemoveImage()
        open = false
        BackgroundKeeper.shared.setPictureInPicture(false)
        if let message { notice?(message) }
        notice = nil
    }

    private func drawFrame() {
        let w = 640, h = 320
        var pixel: CVPixelBuffer?
        guard CVPixelBufferCreate(nil, w, h, kCVPixelFormatType_32BGRA,
            [kCVPixelBufferIOSurfacePropertiesKey: [:] as NSDictionary] as CFDictionary,
            &pixel) == kCVReturnSuccess, let pixel else { return }
        CVPixelBufferLockBaseAddress(pixel, [])
        do {
            defer { CVPixelBufferUnlockBaseAddress(pixel, []) }
            guard let ctx = CGContext(data: CVPixelBufferGetBaseAddress(pixel), width: w, height: h,
                bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(pixel),
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue)
                else { return }
            ctx.translateBy(x: 0, y: CGFloat(h))
            ctx.scaleBy(x: 1, y: -1)
            UIGraphicsPushContext(ctx)
            defer { UIGraphicsPopContext() }
            UIColor(white: 0.09, alpha: 1).setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 640, height: 320))
            let badge: (String, UIColor)
            switch status.key {
            case "waiting": badge = ("等待中", .systemOrange)
            case "fail": badge = ("失败", .systemRed)
            case "idle": badge = ("已结束", .systemMint)
            default: badge = ("运行中", .systemCyan)
            }
            func line(_ value: String, y: CGFloat, size: CGFloat, color: UIColor) {
                let style = NSMutableParagraphStyle()
                style.lineBreakMode = .byTruncatingTail
                (value as NSString).draw(in: CGRect(x: 36, y: y, width: 568, height: size * 1.45),
                    withAttributes: [.font: UIFont.systemFont(ofSize: size, weight: .semibold),
                                     .foregroundColor: color, .paragraphStyle: style])
            }
            line("●  " + badge.0, y: 36, size: 36, color: badge.1)
            line(status.title, y: 108, size: 48, color: .white)
            line(status.progress, y: 198, size: 42, color: .lightGray)
        }
        var format: CMVideoFormatDescription?
        guard CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: pixel,
            formatDescriptionOut: &format) == noErr, let format else { return }
        var timing = CMSampleTimingInfo(duration: .invalid,
            presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()), decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        guard CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: pixel,
            formatDescription: format, sampleTiming: &timing, sampleBufferOut: &sample) == noErr,
            let sample else { return }
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true)
            as? [NSMutableDictionary] {
            attachments.first?[kCMSampleAttachmentKey_DisplayImmediately] = true
        }
        if layer.status == .failed { layer.flush() }
        layer.enqueue(sample)
    }

    func pictureInPictureControllerDidStopPictureInPicture(_ pip: AVPictureInPictureController) {
        guard pip === controller else { return }
        reset()
    }

    func pictureInPictureController(_ pip: AVPictureInPictureController,
        failedToStartPictureInPictureWithError error: Error) {
        guard pip === controller else { return }
        reset("无法开启画中画：" + error.localizedDescription)
    }

    func pictureInPictureControllerTimeRangeForPlayback(_ pip: AVPictureInPictureController) -> CMTimeRange {
        CMTimeRange(start: .zero, duration: .positiveInfinity)
    }

    func pictureInPictureControllerIsPlaybackPaused(_ pip: AVPictureInPictureController) -> Bool { false }
    func pictureInPictureController(_ pip: AVPictureInPictureController, setPlaying playing: Bool) {}
    func pictureInPictureController(_ pip: AVPictureInPictureController,
                                    didTransitionToRenderSize newRenderSize: CMVideoDimensions) {
        drawFrame()
    }
    func pictureInPictureController(_ pip: AVPictureInPictureController, skipByInterval interval: CMTime,
                                    completion: @escaping () -> Void) { completion() }
}
