"""Verify the actual app resources after XcodeGen and packaging."""
import hashlib
import json
from pathlib import Path
import sys
from zipfile import ZipFile

path = Path(sys.argv[1])
expected = {
    "ggml-tiny-q5_1.bin": "818710568da3ca15689e31a743197b520007872ff9576237bda97bd1b469c3d7",
    "Whisper-LICENSE.txt": "b5d65a59060e68c4ff940e1eddfa6f94b2d68fdf58ed7f4dd57721c997e35e9d",
    "whisper.cpp-LICENSE.txt": "e562a2ddfaf8280537795ac5ecd34e3012b6582a147ef69ba6a6a5c08c84757d",
}
with ZipFile(path) as archive:
    for name, digest in expected.items():
        item = "Payload/Near.app/OfflineSpeech/" + name
        if archive.namelist().count(item) != 1 or hashlib.sha256(archive.read(item)).hexdigest() != digest:
            raise SystemExit(f"missing, duplicate or corrupt ASR resource {item}")
    # The space for the model comes from omitting duplicate web resources.
    # Verify both iOS characters still have every asset referenced by the manifest.
    web = "Payload/Near.app/web/"
    catalog = archive.read(web + "characters.js").decode("utf-8")
    for model in ("models/big/model.model3.json", "models/small/c_0120.model3.json"):
        if model not in catalog:
            raise SystemExit(f"wrong character catalog, missing {model}")
        folder = web + model.rsplit("/", 1)[0] + "/"
        refs = json.loads(archive.read(web + model))["FileReferences"]
        files = [refs["Moc"], *refs["Textures"]]
        files.extend(refs[key] for key in ("Physics", "DisplayInfo", "Pose", "UserData") if key in refs)
        files.extend(entry["File"] for entry in refs.get("Expressions", []))
        for motions in refs.get("Motions", {}).values():
            files.extend(entry["File"] for entry in motions)
        for item in files:
            if archive.getinfo(folder + item).file_size == 0:
                raise SystemExit(f"empty character asset {item}")
size = path.stat().st_size
if size >= 150_000_000:
    raise SystemExit(f"IPA size {size} exceeds the offline speech budget")
print(f"Verified offline speech resources, IPA {size} bytes")
