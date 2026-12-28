"""Check the actual unsigned iPhoneOS archive before distributing it."""
import plistlib
import struct
import sys
from zipfile import ZipFile


def check_binary(binary, target, expected):
    # build-ipa produces thin arm64 Mach-O binaries for the generic iOS destination.
    magic, cpu, _, _, commands, size, _, _ = struct.unpack("<8I", binary.read(32))
    if (magic, cpu) != (0xFEEDFACF, 0x0100000C):
        raise ValueError(f"{target}: expected arm64 executable")
    data = binary.read(size)
    offset = 0
    for _ in range(commands):
        cmd, length = struct.unpack_from("<2I", data, offset)
        if cmd == 0x32:  # LC_BUILD_VERSION
            platform, version = struct.unpack_from("<2I", data, offset + 8)
            minimum = f"{version >> 16}.{(version >> 8) & 255}"
            if platform != 2 or minimum != expected:
                raise ValueError(f"{target}: platform={platform}, minos={minimum}, expected iOS {expected}")
            return
        offset += length
    raise ValueError(f"{target}: missing LC_BUILD_VERSION")


def check(ipa):
    for name, minimum in (("Near", "16.0"), ("NearWidget", "16.2"), ("NearTunnel", "16.0")):
        app = name == "Near"
        prefix = "Payload/Near.app/" + ("" if app else f"PlugIns/{name}.appex/")
        info = plistlib.loads(ipa.read(prefix + "Info.plist"))
        expected = {
            "CFBundleExecutable": name,
            "CFBundleIdentifier": "com.near.app" + ("" if app else "." + name),
            "MinimumOSVersion": minimum,
            "UIDeviceFamily": [1, 2],
        }
        for key, value in expected.items():
            if info.get(key) != value:
                raise ValueError(f"{name}: {key}={info.get(key)!r}, expected {value!r}")
        if app:
            orientations = {"UIInterfaceOrientation" + suffix for suffix in (
                "Portrait", "PortraitUpsideDown", "LandscapeLeft", "LandscapeRight")}
            if set(info.get("UISupportedInterfaceOrientations~ipad", [])) != orientations:
                raise ValueError("Near: missing iPad orientations")
            if info.get("UIRequiresFullScreen") or info.get("UIRequiresFullScreen~ipad"):
                raise ValueError("Near: full screen required")
        with ipa.open(prefix + name) as binary:
            check_binary(binary, name, minimum)
        print(f"{name}: iOS {minimum}, arm64, iPhone + iPad")


if __name__ == "__main__":
    with ZipFile(sys.argv[1]) as archive:
        check(archive)
