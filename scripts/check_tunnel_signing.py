"""Read-only entitlement audit. Use --full to include NearWidget and check all three profiles."""
import argparse
import datetime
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
NAMES = ("Near", "NearTunnel", "NearWidget")
APP_ID = "application-identifier"


def require(ok, message):
    if not ok:
        raise ValueError(message)


def parse_profile(raw):
    # Read only the plist payload. This is not certificate or CMS verification.
    start = raw.index(b"<?xml")
    return plistlib.loads(raw[start:raw.index(b"</plist>", start) + 8])


def check_profiles(profiles):
    """For on-device distribution, one signing identity and one device must work across targets."""
    common_certs, common_devices = None, None
    now = datetime.datetime.now(datetime.timezone.utc).replace(tzinfo=None)
    for name, profile in zip(NAMES, profiles):
        require(profile["ExpirationDate"] > now, f"{name}: expired profile")
        certs = set(profile["DeveloperCertificates"])
        common_certs = certs if common_certs is None else common_certs & certs
        require(common_certs, f"{name}: no common signing certificate")
        if not profile.get("ProvisionsAllDevices"):
            devices = set(profile.get("ProvisionedDevices", []))
            common_devices = devices if common_devices is None else common_devices & devices
            require(common_devices, f"{name}: no common provisioned device")


def check_identity(name, info, ent, profile):
    team, bundle = ent[TEAM], info["CFBundleIdentifier"]
    app_id = ent[APP_ID]
    prefix = app_id.split(".")[0] + "."
    require(app_id == prefix + bundle, f"{name}: bundle ID and application-identifier differ")
    allowed = profile["Entitlements"]
    require(team in profile["TeamIdentifier"] and team == allowed[TEAM], f"{name}: team mismatch")
    require(prefix[:-1] in profile["ApplicationIdentifierPrefix"], f"{name}: app prefix mismatch")
    require(app_id == allowed[APP_ID], f"{name}: explicit profile App ID mismatch")
    for key in (NETWORK, GROUPS, KEYCHAIN):
        actual, grants = ent.get(key, []), allowed.get(key, [])
        require(isinstance(actual, list) and isinstance(grants, list), f"{name}: invalid {key}")
        for value in actual:
            # Only the profile may contain a keychain wildcard, never the concrete signature.
            wildcard = key == KEYCHAIN and prefix + "*" in grants and value.startswith(prefix)
            require("*" not in value and (value in grants or wildcard),
                    f"{name}: profile does not authorize {key} value {value}")
    return team, prefix


def check_targets(targets, signed, *, planned=False):
    app, tunnel = targets[:2]
    # build-535 compiled the group into Swift and stored its record in the app's
    # default keychain. Never infer this older contract from missing permissions.
    build535 = signed and not planned and app[0].get("NearBuildCommit") == "ae3b85a"
    if build535:
        group = "group.com.near.app.WQ"
    else:
        group = app[0].get("NearTunnelGroup")
        require(isinstance(group, str) and group.startswith("group.") and
                group == tunnel[0].get("NearTunnelGroup"),
                "NearTunnelGroup must match in both Info.plists")
    full = len(targets) == 3
    if signed:
        ids = [target[0]["CFBundleIdentifier"] for target in targets]
        require(len(set(ids)) == len(ids) and all(i.startswith(ids[0] + ".") for i in ids[1:]),
                "extension bundle IDs must be distinct and start with the app bundle ID plus a dot")
        require(PAIR not in ids, "a default keychain group would collide with NearPair")
        if full:
            check_profiles([target[2] for target in targets])
    identities = set()
    for label, (info, ent, profile) in zip(NAMES, targets):
        require(group in ent.get(GROUPS, []), f"{label}: missing {group}")
        if full:
            require(ent[GROUPS] == [group], f"{label}: expected only the configured App Group")
        if signed:
            team, prefix = check_identity(label, info, ent, profile)
            bundle = info["CFBundleIdentifier"]
            identities.add((team, prefix))
        else:
            prefix, bundle = "$(AppIdentifierPrefix)", "$(PRODUCT_BUNDLE_IDENTIFIER)"
        keys = ent.get(KEYCHAIN, [])
        if label == "NearWidget":
            require(info.get("NearTunnelGroup") == group, "NearWidget: NearTunnelGroup mismatch")
            require(info.get("NSExtension", {}).get("NSExtensionPointIdentifier") == "com.apple.widgetkit-extension",
                    "NearWidget: invalid extension point")
            require(not ent.get(NETWORK) and keys in ([], [prefix + bundle]),
                    "NearWidget must not receive Network Extension or shared keychain access")
            continue
        require("packet-tunnel-provider" in ent.get(NETWORK, []), f"{label}: missing packet-tunnel-provider")
        if not build535 or keys:
            require(keys and keys[0] == prefix + bundle, f"{label}: default keychain group changed")
        if not build535:
            require(prefix + PAIR in keys, f"{label}: missing shared NearPair keychain entitlement")
            if full:
                require(keys == [prefix + bundle, prefix + PAIR], f"{label}: unexpected keychain groups")
                require(ent[NETWORK] == ["packet-tunnel-provider"], f"{label}: unexpected Network Extensions")
    require(not signed or len(identities) == 1, "signing team / prefix differ")
    keychain = "build-535 app-only keychain" if build535 else "NearPair"
    scope = "profile plan" if planned else "signed IPA metadata" if signed else "source declarations only"
    print(f"PASS {scope} ({', '.join(NAMES[:len(targets)])}) · {group} · {keychain} · packet-tunnel-provider")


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
    profile = parse_profile(ipa.read(profile_name))
    entries = [entitlements(part) for part in slices(ipa.read(base + info["CFBundleExecutable"]))]
    require(all(entry == entries[0] for entry in entries), f"{base}: architecture entitlements differ")
    return info, entries[0], profile


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("ipa", type=Path, nargs="?")
    parser.add_argument("--full", action="store_true", help="require all three targets in a device-signed IPA")
    args = parser.parse_args()
    if args.ipa:
        with zipfile.ZipFile(args.ipa) as ipa:
            apps = [n[:-10] for n in ipa.namelist() if re.fullmatch(r"Payload/[^/]+\.app/Info\.plist", n)]
            require(len(apps) == 1, "need one app in Payload")
            paths = [apps[0], apps[0] + "PlugIns/NearTunnel.appex/"]
            if args.full:
                paths.append(apps[0] + "PlugIns/NearWidget.appex/")
            targets = [read_target(ipa, path) for path in paths]
    else:
        targets = []
        for name in NAMES:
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
    check_targets(targets, bool(args.ipa))


if __name__ == "__main__":
    try:
        main()
    except (ValueError, OSError, KeyError, TypeError, struct.error, zipfile.BadZipFile, plistlib.InvalidFileException) as error:
        sys.exit(f"FAIL {error}")
