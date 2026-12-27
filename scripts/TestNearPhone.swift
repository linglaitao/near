import Foundation

/// Exercise the real controller without an iPhone. No sockets or real input events.
@MainActor
private final class TestPhone: NearPhoneBackend {
    var captures = 0
    var sent = 0
    var fail = false
    var turn = 0

    func info() async throws -> [String: Any] { [:] }
    func screen(matching expected: NearPhoneScreen?) async throws -> NearPhoneScreen {
        NearPhoneScreen(app: "near.fixture", width: 390, height: 844, scale: 3, display: "main", turn: turn)
    }
    func screenshot(on screen: NearPhoneScreen) async throws -> NearPhonePhoto {
        captures += 1
        try await Task.sleep(nanoseconds: 20_000_000)
        return NearPhonePhoto(bytes: Data([1, 2]), format: .png)
    }
    func send(_ input: NearPhoneInput, on screen: NearPhoneScreen) async throws -> [String: Any] {
        sent += 1
        if fail { throw NearPhoneFailure("lost acknowledgement") }
        return ["ok": true]
    }
}

@main
struct TestNearPhone {
    @MainActor
    static func main() async throws {
        let control = NearPhoneControl.shared
        let record = NearPhoneTimings.shared.start("连接测试")
        record()
        record()
        precondition(NearPhoneTimings.shared.rows.first?.samples.count == 1)
        let phone = TestPhone()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {
            control.endDirect(phone)
            try? FileManager.default.removeItem(at: dir)
        }
        @MainActor func reject(_ action: NearPhoneInput) async {
            do {
                _ = try await control.perform(action)
                fatalError("invalid action was accepted")
            } catch {}
        }
        @MainActor func frame() async throws -> String {
            let result = try await control.screenshot(directory: dir)
            guard let marker = result.range(of: "frame=") else { fatalError("missing frame") }
            return String(result[marker.upperBound...].prefix(36))
        }
        await reject(.tap(1, 1, frame: "unknown"))
        try control.useDirect(phone)
        let first = Task { @MainActor in try await frame() }
        let id = try await frame()
        let other = try await first.value
        precondition(id == other && phone.captures == 1)
        await reject(.swipe(0, 0, 390, 20, milliseconds: 200, frame: id))
        await reject(.hold(0, 844, milliseconds: 200, frame: id))
        await reject(.hold(0, 0, milliseconds: 2001, frame: id))
        await reject(.type("no\nsubmit", frame: id))
        precondition(phone.sent == 0)
        _ = try await control.perform(.tap(0, 1, frame: id))
        await reject(.tap(0, 1, frame: id))
        precondition(phone.sent == 1)
        let rotated = try await frame()
        phone.turn = 2
        await reject(.tap(1, 1, frame: rotated))
        precondition(phone.sent == 1)
        let missing = try await frame()
        phone.fail = true
        await reject(.hold(10, 20, milliseconds: 100, frame: missing))
        phone.fail = false
        await reject(.hold(10, 20, milliseconds: 100, frame: missing))
        precondition(phone.sent == 2)
        let next = try await frame()
        _ = try await control.perform(.swipe(0, 0, 389, 843, milliseconds: 150, frame: next))
        let writing = try await frame()
        _ = try await control.perform(.type("保留空格 ", frame: writing))
        let old = try await frame()
        control.endDirect(phone)
        try control.useDirect(phone)
        await reject(.tap(1, 1, frame: old))
        precondition(phone.sent == 4)
        let report = NearPhoneTimings.shared.report
        precondition(report.contains("P95") && !report.contains("保留空格") && !report.contains(dir.path))
        print("NearPhone controller fixture passed")
    }
}
