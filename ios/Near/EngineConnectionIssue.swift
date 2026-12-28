import Foundation
import Darwin
import Network

/// 只显示端口和错误类别。NSError 的完整 URL 可能包含 /connect 的 token。
enum EngineConnectionIssue {
    static func describe(_ error: Error, base: String?) -> String {
        let port = base.flatMap { URLComponents(string: $0)?.port }.map { "端口 \($0)" } ?? "服务"
        var cause = error as NSError
        var refused = false
        var denied = false
        var timeout = false
        var urlCode: Int?
        for _ in 0..<5 {
            if cause.domain == NSURLErrorDomain { urlCode = cause.code }
            if cause.domain == NSPOSIXErrorDomain {
                refused = refused || cause.code == Int(ECONNREFUSED)
                timeout = timeout || cause.code == Int(ETIMEDOUT)
                denied = denied || cause.code == Int(EACCES) || cause.code == Int(EPERM)
            }
            // 仅识别明确的系统拒绝，不能把无 Wi-Fi 或普通超时错判成权限问题。
            if cause.userInfo.values.contains(where: { value in
                if let path = value as? NWPath { return path.unsatisfiedReason == .localNetworkDenied }
                guard let text = value as? String else { return false }
                return text.localizedCaseInsensitiveContains("local network prohibited") || text.contains("禁止本地网络")
            }) { denied = true }
            guard let next = cause.userInfo[NSUnderlyingErrorKey] as? NSError else { break }
            cause = next
        }
        if denied { return "系统拒绝本机连接，请检查 Near 的本地网络权限" }
        if timeout || urlCode == NSURLErrorTimedOut { return "本机引擎\(port)响应超时" }
        if refused || urlCode == NSURLErrorCannotConnectToHost {
            return "本机引擎\(port)未监听或拒绝连接"
        }
        if urlCode == NSURLErrorNetworkConnectionLost { return "本机引擎连接已中断" }
        if urlCode == NSURLErrorNotConnectedToInternet { return "系统报告网络不可用，正在检查本机引擎" }
        if urlCode == NSURLErrorBadServerResponse { return "引擎握手被拒绝，请重新连接" }
        if let urlCode { return "连接本机引擎\(port)失败（\(urlCode)）" }
        if let chat = error as? EngineChatService.EngineChatError { return chat.localizedDescription }
        return "本机引擎\(port)连接失败（\((error as NSError).code)）"
    }
}
