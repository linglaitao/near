"""Read-only Near/NearTunnel entitlement audit. Does not verify the CMS signature or certificate."""
import argparse
import fnmatch
import plistlib
import re
import struct
import sys
import zipfile
from pathlib import Path

GROUPS = "com.apple.security.application-groups"
NETWORK = "com.apple.developer.networking.networkextension"
KEYCHAIN = "keychain-access-groups"
PAIR = "com.near.app.NearPair"
TEAM = "com.apple.developer.team-identifier"
ROOT = Path(__file__).resolve().parents[1] / "ios"


def require(ok, message):
    if not ok:
        raise ValueError(message)


def check_pair(targets, signed):
    app, tunnel = targets
    # build-535 compiled the group into Swift and stored its record in the app's
    # default keychain. Never infer this older contract from missing permissions.
    build535 = signed and app[0].get("NearBuildCommit") == "ae3b85a"
    if build535:
        group = "group.com.near.app.WQ"
    else:
        group = app[0].get("NearTunnelGroup")
        require(isinstance(group, str) and group.startswith("group.") and
                group == tunnel[0].get("NearTunnelGroup"),
                "NearTunnelGroup must match in both Info.plists")
    if signed:
        require(tunnel[0]["CFBundleIdentifier"].startswith(app[0]["CFBundleIdentifier"] + "."),
                "extension bundle ID must start with the app bundle ID")
    identities = set()
    for label, (info, ent, profile) in zip(("Near", "NearTunnel"), targets):
        require(group in ent.get(GROUPS, []), f"{label}: missing {group}")
        require("packet-tunnel-provider" in ent.get(NETWORK, []), f"{label}: missing packet-tunnel-provider")
        if signed:
            team = ent[TEAM]
            bundle = info["CFBundleIdentifier"]
            app_id = ent["application-identifier"]
            prefix = app_id.split(".")[0] + "."
            require(app_id == prefix + bundle, f"{label}: bundle ID and application-identifier differ")
            allowed = profile["Entitlements"]
            require(team in profile["TeamIdentifier"] and team == allowed[TEAM], f"{label}: team mismatch")
            require(prefix[:-1] in profile["ApplicationIdentifierPrefix"], f"{label}: app prefix mismatch")
            require(fnmatch.fnmatchcase(app_id, allowed["application-identifier"]), f"{label}: profile App ID mismatch")
            for key in (NETWORK, GROUPS, KEYCHAIN):
                for value in ent.get(key, []):
                    require(any(fnmatch.fnmatchcase(value, pattern) for pattern in allowed.get(key, [])),
                            f"{label}: profile does not authorize {key} value {value}")
            identities.add((team, prefix))
        else:
            prefix, bundle = "$(AppIdentifierPrefix)", "$(PRODUCT_BUNDLE_IDENTIFIER)"
        keys = ent.get(KEYCHAIN, [])
        if not build535 or keys:
            require(keys and keys[0] == prefix + bundle, f"{label}: default keychain group changed")
        if not build535:
            require(prefix + PAIR in keys, f"{label}: missing shared NearPair keychain entitlement")
    require(not signed or len(identities) == 1, "signing team / prefix differ")
    keychain = "build-535 app-only keychain" if build535 else "NearPair"
    print(f"PASS {'signed IPA metadata' if signed else 'source declarations only'} · {group} · {keychain} · packet-tunnel-provider")


def slices(data):
    # Universal Mach-O (FAT_MAGIC/FAT_MAGIC_64) and thin 64-bit iPhone executables.
    magic, count = struct.unpack_from(">II", data)
    if magic not in (0xcafebabe, 0xcafebabf):
        yield data
        return
    require(0 < count <= 16, "invalid universal executable")
    for index in range(count):
        wide = magic == 0xcafebabf
        off, size = struct.unpack_from(">QQ" if wide else ">II", data, 16 + index * (32 if wide else 20))
        require(off + size <= len(data), "truncated universal executable")
        yield data[off:off+size]


def entitlements(data):
    magic, _, _, _, count, size = struct.unpack_from("<6I", data)
    require(magic == 0xfeedfacf and 32 + size <= len(data), "invalid 64-bit executable")
    offset = 32
    for _ in range(count):
        command, length = struct.unpack_from("<II", data, offset)
        require(8 <= length <= 32 + size - offset, "bad Mach-O load command")
        if command == 0x1d:  # LC_CODE_SIGNATURE
            start, span = struct.unpack_from("<II", data, offset + 8)
            blob = data[start:start+span]
            magic, end, slots = struct.unpack_from(">III", blob)
            require(magic == 0xfade0cc0 and 12 + 8 * slots <= end <= len(blob), "invalid code signature")
            for idx in range(slots):
                kind, pos = struct.unpack_from(">II", blob, 12 + idx * 8)
                if kind == 5:  # CSSLOT_ENTITLEMENTS
                    magic, length = struct.unpack_from(">II", blob, pos)
                    require(magic == 0xfade7171 and pos + length <= end, "invalid XML entitlements")
                    return plistlib.loads(blob[pos+8:pos+length].rstrip(b"\0"))
            break
        offset += length
    raise ValueError("no signed XML entitlements (unsigned or DER-only executable)")


def read_target(ipa, base):
    info = plistlib.loads(ipa.read(base + "Info.plist"))
    profile_name = base + "embedded.mobileprovision"
    require(profile_name in ipa.namelist(), f"{base} lacks embedded.mobileprovision; need the re-signed IPA")
    raw = ipa.read(profile_name)
    start = raw.index(b"<?xml")
    profile = plistlib.loads(raw[start:raw.index(b"</plist>", start)+8])
    entries = [entitlements(part) for part in slices(ipa.read(base + info["CFBundleExecutable"]))]
    require(all(entry == entries[0] for entry in entries), f"{base}: architecture entitlements differ")
    return info, entries[0], profile


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("ipa", type=Path, nargs="?")
    args = parser.parse_args()
    if args.ipa:
        with zipfile.ZipFile(args.ipa) as ipa:
            apps = [n[:-10] for n in ipa.namelist() if re.fullmatch(r"Payload/[^/]+\.app/Info\.plist", n)]
            require(len(apps) == 1, "need one app in Payload")
            paths = (apps[0], apps[0] + "PlugIns/NearTunnel.appex/")
            targets = [read_target(ipa, path) for path in paths]
    else:
        targets = []
        for name in ("Near", "NearTunnel"):
            def read(file):
                return plistlib.loads((ROOT / name / file).read_bytes())
            targets.append((read("Info.plist"), read(name + ".entitlements"), None))
    extension = targets[1][0].get("NSExtension", {})
    require(isinstance(extension, dict) and
            extension.get("NSExtensionPointIdentifier") == "com.apple.networkextension.packet-tunnel",
            "NearTunnel: missing packet-tunnel extension point")
    principal = "NearTunnel" if args.ipa else "$(PRODUCT_MODULE_NAME)"
    require(extension.get("NSExtensionPrincipalClass") == principal + ".PacketTunnelProvider",
            "NearTunnel: invalid packet-tunnel principal class")
    check_pair(targets, bool(args.ipa))


if __name__ == "__main__":
    try:
        main()
    except (ValueError, OSError, KeyError, TypeError, struct.error, zipfile.BadZipFile, plistlib.InvalidFileException) as error:
        sys.exit(f"FAIL {error}")
