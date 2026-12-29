"""首配实时活动的静态回归。可另传 IPA 路径检查实际产物，不代替设备测试。"""
from pathlib import Path
import plistlib
import re
import sys
from zipfile import ZipFile


def check_sources(ios):
    def read(path):
        return (ios / path).read_text(encoding="utf-8")

    service = read("Near/NearSelfPair.swift")
    activity = read("Near/NearPairActivity.swift")
    panel = read("Near/NearTunnelPanel.swift")
    widget = read("NearWidget/NearPairWidget.swift")
    pairing, reconnect = service.split("func localPort()", 1)
    pairing = pairing.split("func pair(on", 1)[1]
    assert "activity.start(" not in reconnect
    assert pairing.index("defer { stop() }") < pairing.index("activity.start(") < pairing.index(
        "link.request(.prepareBonjour)"), "必须在等待 Bonjour 和权限弹窗之前申请"
    discovery, poll = pairing.split("let poll = Task", 1)
    assert "activity.refresh()" in discovery and "activity.refresh()" in poll
    assert poll.index('activity.update("待确认", pin: pin)') < poll.index("activity.refresh()")
    assert pairing.index("link.request(.accept)") < pairing.index("activity.end()")
    assert "activity.end()" in service.split("func stop()", 1)[1].split("func pair(", 1)[0]
    assert "ActivityAuthorizationInfo().areActivitiesEnabled" in activity
    assert "case .disabled:" in panel and "没开实时活动" in panel and "UIApplication.openSettingsURLString" in panel
    assert "self?.pairActivityStatus = status" in panel and "self?.pin = code" in panel
    assert "guard attempts < 2" in activity and "retryAt = clock.now" in activity
    assert "self.phase = phase" in activity and "self.pin = pin" in activity
    assert "self?.current === activity" in activity and "await previous?.value" in activity
    end = activity.split("func end()", 1)[1]
    assert "report = nil" in end and "pin = nil" in end and "dismissalPolicy: .immediate" in end
    assert not re.search(r'NearLog\.log\([^\n]*\\\([^)]*\bpin\b', activity + service, re.I)
    assert "NearPairWidget()" in read("NearWidget/NearWidgetBundle.swift")
    lock, island = widget.split("dynamicIsland:", 1)
    assert "context.state.pin" not in lock and "context.isStale ? nil : context.state.pin" in island
    assert "privacySensitive" in island and "compactTrailing:" in island
    print("PASS  首配启动顺序、补启动、权限提示、结束清码、锁屏与灵动岛接线")


def check_ipa(path):
    with ZipFile(path) as archive:
        app = next(name.removesuffix("Info.plist") for name in archive.namelist()
                   if re.fullmatch(r"Payload/[^/]+\.app/Info\.plist", name))
        info = plistlib.loads(archive.read(app + "Info.plist"))
        assert info.get("NSSupportsLiveActivities") is True
        binary = archive.read(app + info["CFBundleExecutable"])
        assert all(name in binary for name in (b"NearSelfPair", b"NearPairActivity", b"NearPairAttributes"))
        for name in archive.namelist():
            if not name.startswith(app + "PlugIns/") or not name.endswith(".appex/Info.plist"):
                continue
            ext = plistlib.loads(archive.read(name))
            if ext.get("NSExtension", {}).get("NSExtensionPointIdentifier") != "com.apple.widgetkit-extension":
                continue
            widget = archive.read(name.removesuffix("Info.plist") + ext["CFBundleExecutable"])
            if all(symbol in widget for symbol in (b"NearWidgetBundle", b"NearPairWidget", b"NearPairAttributes")):
                print("PASS ", info.get("NearBuildCommit"), "主程序与 WidgetKit 扩展均含配对类型")
                return
        raise AssertionError("IPA 中未找到含 NearPairWidget 的可执行扩展")


if __name__ == "__main__":
    check_sources(Path(__file__).resolve().parents[1] / "ios")
    for archive_path in sys.argv[1:]:
        check_ipa(archive_path)
