import SwiftUI

/// 本机引擎那一页：现在到底跑到哪一步、起没起来、为什么起不来。
/// 以前这些全都埋在后台上，用户点进来只看到一行写死的「● 运行中」。
struct EnginePage: View {

    @ObservedObject private var engine = NearEngine.shared
    var push: (String) -> Void
    var toast: (String) -> Void

    @State private var busy = false

    var body: some View {
        VStack(spacing: 18) {
            statusCard
            if engine.phase == .installing {
                progressCard
            }
            actionCard
            if let err = engine.lastError, !err.isEmpty {
                errorCard(err)
            }
            detailCard
        }
        .padding(.horizontal, 16)
        .padding(.top, 14)
    }

    // MARK: 状态

    private var statusCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                ZStack {
                    Circle()
                        .fill(tint.opacity(0.14))
                        .frame(width: 46, height: 46)
                    Circle()
                        .fill(tint)
                        .frame(width: 10, height: 10)
                        .shadow(color: tint.opacity(0.7), radius: 6)
                }

                VStack(alignment: .leading, spacing: 3) {
                    Text(engine.phase.label)
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundColor(Palette.ink)
                    Text(subtitle)
                        .font(.system(size: 12))
                        .foregroundColor(Palette.dim)
                        .lineLimit(2)
                }
                Spacer()
            }

            if engine.phase == .running, let u = engine.baseUrl {
                Divider().overlay(Color(hex: 0x8C9BAF).opacity(0.14))
                HStack {
                    Text("接口")
                        .font(.system(size: 12.5))
                        .foregroundColor(Palette.dim)
                    Spacer()
                    Text(u)
                        .font(.system(size: 11.5, design: .monospaced))
                        .foregroundColor(Palette.ink)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
        }
        .padding(16)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(Color.white)
                .shadow(color: Palette.shadow.opacity(0.07), radius: 12, x: 0, y: 4)
        )
    }

    private var subtitle: String {
        switch engine.phase {
        case .running:
            return "已在本机跑起来了，对话和工具都走它"
        case .starting:
            return "Node 正在加载，等它报 running"
        case .installing:
            return engine.installNote.isEmpty ? "正在解开运行时" : engine.installNote
        case .installed:
            return "运行时已解好，随时可以启动"
        case .notInstalled:
            return "App 里那份 runtime.zip 还没解出来"
        case .error:
            return engine.lastError ?? "起不来了，下面有原因"
        case .stopping:
            return "正在收尾"
        case .idle:
            return "还没动过"
        }
    }

    private var tint: Color {
        switch engine.phase {
        case .running: return Palette.green
        case .error: return Color(hex: 0xE0603F)
        case .installing, .starting, .stopping: return Color(hex: 0xE0A22F)
        default: return Color(hex: 0x9AA3AE)
        }
    }

    // MARK: 进度

    private var progressCard: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Text("解压运行时")
                    .font(.system(size: 12.5))
                    .foregroundColor(Palette.dim)
                Spacer()
                Text("\(Int(engine.installProgress * 100))%")
                    .font(.system(size: 12.5, weight: .medium, design: .monospaced))
                    .foregroundColor(Palette.ink)
            }
            GeometryReader { g in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color(hex: 0xE6EBF1))
                    Capsule()
                        .fill(Palette.blue)
                        .frame(width: max(6, g.size.width * engine.installProgress))
                }
            }
            .frame(height: 6)

            Text("上万个小文件，每个都要算一遍 sha256，慢是正常的")
                .font(.system(size: 11))
                .foregroundColor(Color(hex: 0xA0AAB5))
        }
        .padding(16)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(Color.white)
                .shadow(color: Palette.shadow.opacity(0.07), radius: 12, x: 0, y: 4)
        )
    }

    // MARK: 按钮

    private var actionCard: some View {
        VStack(spacing: 0) {
            row("启动引擎", cta: "启动", enabled: !busy && engine.phase != .running && engine.phase != .starting) {
                busy = true
                engine.start { r in
                    busy = false
                    switch r {
                    case .success: toast("开始启了")
                    case .failure(let e): toast((e as? EngineFailure)?.message ?? e.localizedDescription)
                    }
                }
            }
            Divider().overlay(Color(hex: 0x8C9BAF).opacity(0.12)).padding(.leading, 16)
            row("停止引擎", cta: "停止", enabled: !busy && engine.phase == .running) {
                engine.stop()
                toast("停了")
            }
            Divider().overlay(Color(hex: 0x8C9BAF).opacity(0.12)).padding(.leading, 16)
            row("重装运行时", cta: "重装", enabled: !busy) {
                busy = true
                engine.install { r in
                    busy = false
                    switch r {
                    case .success: toast("装好了")
                    case .failure(let e): toast((e as? EngineFailure)?.message ?? e.localizedDescription)
                    }
                }
            }
        }
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(Color.white)
                .shadow(color: Palette.shadow.opacity(0.07), radius: 12, x: 0, y: 4)
        )
    }

    private func row(_ label: String, cta: String, enabled: Bool, action: @escaping () -> Void) -> some View {
        HStack {
            Text(label)
                .font(.system(size: 14))
                .foregroundColor(enabled ? Palette.ink : Palette.ink.opacity(0.35))
            Spacer()
            Button(action: action) {
                Text(cta)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundColor(enabled ? Palette.blue : Palette.dim.opacity(0.4))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(
                        Capsule().fill(enabled ? Palette.blue.opacity(0.1) : Color.clear)
                    )
            }
            .disabled(!enabled)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 13)
    }

    // MARK: 错误

    private func errorCard(_ text: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 11))
                    .foregroundColor(Color(hex: 0xE0603F))
                Text("起不来的原因")
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundColor(Color(hex: 0xC0503A))
            }
            Text(text)
                .font(.system(size: 11.5, design: .monospaced))
                .foregroundColor(Color(hex: 0x8A5A50))
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(Color(hex: 0xFDF2EF))
                .shadow(color: Palette.shadow.opacity(0.05), radius: 10, x: 0, y: 3)
        )
    }

    // MARK: 详情

    private var detailCard: some View {
        VStack(spacing: 0) {
            detail("运行时版本", engine.installedVersion ?? "—")
            Divider().overlay(Color(hex: 0x8C9BAF).opacity(0.12)).padding(.leading, 16)
            detail("Node 版本", engine.nodeVersion ?? "—")
            Divider().overlay(Color(hex: 0x8C9BAF).opacity(0.12)).padding(.leading, 16)
            detail("对话走", engine.phase == .running ? "本机引擎" : "云端 API")
        }
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(Color.white)
                .shadow(color: Palette.shadow.opacity(0.07), radius: 12, x: 0, y: 4)
        )
    }

    private func detail(_ label: String, _ value: String) -> some View {
        HStack {
            Text(label)
                .font(.system(size: 13))
                .foregroundColor(Palette.dim)
            Spacer()
            Text(value)
                .font(.system(size: 12.5, design: .monospaced))
                .foregroundColor(Palette.ink)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }
}
