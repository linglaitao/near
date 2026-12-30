"""Plan Near device signing, optionally generating local XcodeGen files and a fresh unsigned IPA."""
import argparse
import copy
import json
import plistlib
import re
import shutil
import sys
import tempfile
import zipfile
from pathlib import Path

from check_tunnel_signing import (
    APP_ID, GROUPS, KEYCHAIN, NAMES, NETWORK, PAIR, ROOT, TEAM,
    check_identity, check_profiles, check_targets, parse_profile, require,
)


def identifier(value):
    return re.fullmatch(r"[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)+", value) is not None


def configure(info, bundle, group):
    for item in info.get("CFBundleURLTypes", []):
        if item.get("CFBundleURLName") in ("com.near.app", info.get("CFBundleIdentifier")):
            item["CFBundleURLName"] = bundle
    info["CFBundleIdentifier"] = bundle
    info["NearTunnelGroup"] = group


def target(name, profile, group):
    allowed = profile["Entitlements"]
    prefix, _, bundle = allowed[APP_ID].partition(".")
    require(identifier(bundle) and re.fullmatch("[A-Za-z0-9]+", prefix),
            f"{name}: need an explicit profile App ID")
    info = plistlib.loads((ROOT / name / "Info.plist").read_bytes())
    configure(info, bundle, group)
    # Never copy the entire profile allowlist into a signature.
    ent = {APP_ID: allowed[APP_ID], TEAM: allowed[TEAM], GROUPS: [group]}
    if name != "NearWidget":
        ent[NETWORK] = ["packet-tunnel-provider"]
        ent[KEYCHAIN] = [allowed[APP_ID], prefix + "." + PAIR]
    check_identity(name, info, ent, profile)
    return info, ent, profile


def plan(profiles, group):
    require(group.startswith("group.") and identifier(group), "invalid App Group")
    primary = target("Near", profiles[0], group)
    check_profiles([profiles[0]])
    app = primary[0]["CFBundleIdentifier"]
    print(f"Near {app} · {group} · {primary[1][KEYCHAIN][1]}", flush=True)
    missing = [f"{name} (for example {app}.{name})"
               for name, profile in zip(NAMES, profiles) if profile is None]
    require(not missing, "missing separate profiles: " + ", ".join(missing))
    targets = [primary] + [target(name, p, group) for name, p in zip(NAMES[1:], profiles[1:])]
    check_targets(targets, True, planned=True)
    for name, (info, _, _) in zip(NAMES[1:], targets[1:]):
        print(name, info["CFBundleIdentifier"])
    return targets


def generate_project(folder, targets):
    settings = {}
    for name, (info, ent, _) in zip(NAMES, targets):
        plist, rights = name + ".Info.plist", name + ".entitlements"
        settings[name] = {"settings": {"base": {
            "PRODUCT_BUNDLE_IDENTIFIER": info["CFBundleIdentifier"],
            "INFOPLIST_FILE": "Signing.local/" + plist,
            "CODE_SIGN_ENTITLEMENTS": "Signing.local/" + rights,
        }}}
        source_info = dict(info, CFBundleIdentifier="$(PRODUCT_BUNDLE_IDENTIFIER)")
        (folder / plist).write_bytes(plistlib.dumps(source_info))
        (folder / rights).write_bytes(plistlib.dumps(ent))
    (folder / "targets.json").write_bytes(json.dumps({"targets": settings}, indent=2).encode())


def prepare_ipa(source, destination, targets):
    # Rebuild from the unsigned CI package. Never unpack arbitrary ZIP paths onto disk.
    with zipfile.ZipFile(source) as archive:
        files = set(archive.namelist())
        require(len(files) == len(archive.infolist()), "duplicate ZIP entries")
        updates = {}
        for name, (config, _, _) in zip(NAMES, targets):
            base = "Payload/Near.app/" + ("" if name == "Near" else f"PlugIns/{name}.appex/")
            require(base + "embedded.mobileprovision" not in files and
                    base + "_CodeSignature/CodeResources" not in files, f"{name}: use an unsigned IPA")
            path = base + "Info.plist"
            info = plistlib.loads(archive.read(path))
            require(info["CFBundleExecutable"] == name and base + name in files, f"{name}: missing executable")
            require("NearTunnelGroup" in info, f"{name}: rebuild with configurable group support first")
            configure(info, config["CFBundleIdentifier"], config["NearTunnelGroup"])
            updates[path] = plistlib.dumps(info, fmt=plistlib.FMT_BINARY)
        with zipfile.ZipFile(destination, "x") as output:
            for entry in archive.infolist():
                if entry.filename in updates:
                    output.writestr(copy.copy(entry), updates[entry.filename])
                else:
                    with archive.open(entry) as src, output.open(copy.copy(entry), "w") as dst:
                        shutil.copyfileobj(src, dst, 1024 * 1024)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--app", required=True, type=Path, help="Near .mobileprovision")
    parser.add_argument("--tunnel", type=Path, help="NearTunnel .mobileprovision")
    parser.add_argument("--widget", type=Path, help="NearWidget .mobileprovision")
    parser.add_argument("--group", required=True, help="one dedicated App Group authorized on all three IDs")
    parser.add_argument("--out", type=Path, help="new output directory, use ios/Signing.local for XcodeGen")
    parser.add_argument("--ipa", type=Path, help="also adapt a supported unsigned Near IPA")
    args = parser.parse_args()
    if args.ipa and not args.out:
        parser.error("--ipa requires --out")
    profiles = [parse_profile(p.read_bytes()) if p else None for p in (args.app, args.tunnel, args.widget)]
    targets = plan(profiles, args.group)
    if args.out:
        require(not args.out.exists(), "output already exists; use a fresh directory")
        with tempfile.TemporaryDirectory(dir=args.out.parent) as tmp:
            folder = Path(tmp) / "Signing.local"
            folder.mkdir()
            generate_project(folder, targets)
            if args.ipa:
                prepare_ipa(args.ipa, folder / "Near-configured-unsigned.ipa", targets)
            folder.rename(args.out)
        print(f"Prepared {args.out} (unsigned; profiles and private keys not included)")


if __name__ == "__main__":
    try:
        main()
    except (ValueError, KeyError, TypeError, OSError, zipfile.BadZipFile, plistlib.InvalidFileException) as error:
        sys.exit(f"FAIL {error}")
