"""Run from the repo root. Pass a built .ipa to also check its embedded extension."""
from pathlib import Path
from tempfile import TemporaryDirectory
import plistlib
import shutil
import subprocess
import sys
import zipfile

root = Path(__file__).resolve().parents[1]
ios = root / "ios"


def source(name):
    return (ios / "Near" / (name + ".swift")).read_text(encoding="utf-8")


def section(code, start, end):
    return code.split(start, 1)[1].split(end, 1)[0]


app = source("NearApp")
scan = source("NearSandboxScan")
catalog = source("NearContainerLibraryView")
backup = source("NearContainerBackup")
query = source("NearWorseQuery")
tools = source("NearSandboxAbility")
panel = source("NearTunnelPanel")
provider = source("../NearTunnel/PacketTunnelProvider")

assert app.count('"near.sandbox.scanOnLaunch"') == 1
assert '@AppStorage("near.sandbox.scanOnLaunch") private var scanOnLaunch = false' in catalog
assert app.index('"near.sandbox.scanOnLaunch"') < app.index("NearSandboxScan.shared.start()")
boot = section(scan, "func start() {", "private var runId")
assert "NearBackupLibrary.shared.scan()" in boot and "loadSnapshot()" in boot
assert "listContainersReport" not in boot and "grantAccess" not in boot
assert "startAccessingSecurityScopedResource" in backup and "stopAccessingSecurityScopedResource" in backup
assert all(word not in backup for word in ["grantAccess", "owner.path", "owner?.path", "container_read"])
assert all(word in backup for word in ["isSymbolicLink", ".forUploading", "Task.checkCancellation()", "manifest.plist"])
assert 'allowedContentTypes: [.folder]' in catalog and "ActivityView(items: [archive.url])" in catalog
assert "dropFirst(index * pageSize)" in catalog and "localizedCaseInsensitiveContains" in catalog
print("PASS  opt-in launch, authorized sources, archive and catalog wiring")

assert '"indexed_total": snap.list.count' in tools and '"total": total' in tools
assert '"shown": rows.count' in tools and '"last_batch"' in tools
assert 'NearSandboxScan.shared.accept(snapshot)' in query and 'options: .atomic' in query
assert 'snapshot.at > (scannedAt ?? .distantPast)' in scan
assert 'target == home || target.hasPrefix(home + "/")' in query
for func in ["listDirectory", "readFile", "readBytes"]:
    block = section(query, "static func " + func + "(", "\n    }")
    assert "readPermission(path)" in block and "case nil, .granted" in block
assert 'belongsToCurrentHome(p)' in source("SystemPermissionPage")
print("PASS  counts, fresh snapshot delivery and own-home read routing")

assert panel.index("Self.message(1, session)") < panel.index("await Self.connect()") < panel.index("Self.message(2, session)")
assert panel.count("Self.message(2, session)") == 1
assert "if connected && returned" in panel and "NearProbeReceipt.decode(data" in panel
for mark in ["Data([1])", "Data([2])", "Data([3])", "Data([4])", "live ? 1 : 5", "answered ? 1 : 0"]:
    assert mark in provider, mark
for target in ["Near", "NearTunnel"]:
    entitlements = plistlib.loads((ios / target / (target + ".entitlements")).read_bytes())
    assert "packet-tunnel-provider" in entitlements["com.apple.developer.networking.networkextension"]
print("PASS  diagnostic protocol and source entitlements")

if len(sys.argv) > 1:
    with zipfile.ZipFile(sys.argv[1]) as ipa:
        prefix = "Payload/Near.app/"
        main = plistlib.loads(ipa.read(prefix + "Info.plist"))
        extension = "PlugIns/NearTunnel.appex/"
        tunnel = plistlib.loads(ipa.read(prefix + extension + "Info.plist"))
        assert tunnel["CFBundleIdentifier"].startswith(main["CFBundleIdentifier"] + ".")
        assert tunnel["NSExtension"]["NSExtensionPointIdentifier"] == "com.apple.networkextension.packet-tunnel"
        assert tunnel["NSExtension"]["NSExtensionPrincipalClass"].endswith(".PacketTunnelProvider")
        assert ipa.getinfo(prefix + extension + tunnel["CFBundleExecutable"]).file_size > 0
        print("PASS  embedded provider structure, commit", main.get("NearBuildCommit"), "(signature not checked)")

if sys.platform != "darwin" or not shutil.which("swiftc"):
    print("SKIP  native Swift checks require macOS and swiftc")
    sys.exit(0)

# Compile the actual receipt parser and archive writer with two controlled test directories.
with TemporaryDirectory() as temp:
    tmp = Path(temp)
    harness = tmp / "Check.swift"
    swift = "import Foundation\n"
    swift += "struct NearPhoneFailure" + section(source("NearPhoneBackend"), "struct NearPhoneFailure", "struct NearPhoneScreen")
    swift += "enum NearProbeReceipt" + section(panel, "enum NearProbeReceipt", "// The provider callback")
    swift += "struct NearBackupError" + section(backup, "struct NearBackupError", "@MainActor\nfinal class NearBackupLibrary")
    swift += """
    struct NearBackupFolder: Sendable {
        let root: URL
        let title = "Test", bundleID = "com.example.fixture"
        let bookmark: Data? = Data()
        func read<T>(_ body: (URL) throws -> T) throws -> T { try body(root) }
    }
    """
    swift += "\nfinal class NearExportedBackup" + backup.split("final class NearExportedBackup", 1)[1]
    swift += """
    @main struct Check {
        static func main() async throws {
            for (byte, result) in [(UInt8(0), false), (UInt8(1), true)] {
                let got = try NearProbeReceipt.decode(Data([byte]), command: 2).get()
                precondition(got == result)
            }
            for data: Data? in [nil, Data(), Data([0,1]), Data([2]), Data([3]), Data([4]), Data([5]), Data([99])] {
                if case .success = NearProbeReceipt.decode(data, command: 2) { fatalError("invalid receipt") }
            }
            let base = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            let sources = ["a","b"].map { NearBackupFolder(root: base.appendingPathComponent($0)) }
            let output = try await NearBackupArchive.export(sources) { _ in }
            try FileManager.default.copyItem(at: output.url, to: base.appendingPathComponent("fixture.zip"))
            try FileManager.default.createSymbolicLink(at: sources[0].root.appendingPathComponent("link"),
                                                       withDestinationURL: sources[1].root)
            do {
                _ = try await NearBackupArchive.export(sources) { _ in }
                fatalError("link was not rejected")
            } catch is NearBackupError {}
            precondition(NearBackupLabel.read(in: base)?.name == "Example")
        }
    }
    """
    harness.write_text(swift, encoding="utf-8")
    for name in ("a", "b"):
        (tmp / name).mkdir()
        (tmp / name / "文稿.txt").write_bytes(name.encode())
    (tmp / "manifest.plist").write_bytes(plistlib.dumps(dict(Complete=True, BundleID="com.example.app", DisplayName="Example")))
    subprocess.run(["swiftc", "-parse-as-library", "Check.swift", "-o", "check"], cwd=tmp, check=True)
    subprocess.run([str(tmp / "check")], cwd=tmp, check=True)
    with zipfile.ZipFile(tmp / "fixture.zip") as archive:
        assert archive.testzip() is None
        for i, name in enumerate(("a", "b"), 1):
            suffix = f"{i:03}/manifest.plist"
            manifest = next(path for path in archive.namelist() if path.endswith(suffix))
            record = plistlib.loads(archive.read(manifest))
            assert record["bytes"] == record["files"] == 1
            assert archive.read(manifest.replace("manifest.plist", "Files/文稿.txt")) == name.encode()
    print("PASS  Swift replies, multi-source ZIP, manifest, symlink refusal")
