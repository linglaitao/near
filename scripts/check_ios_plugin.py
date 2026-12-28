"""Run the iOS build's actual plugin preload and manager offline, with a disposable profile."""
from pathlib import Path
import json
import subprocess
import sys
import tempfile
import zipfile

repo = Path(__file__).resolve().parents[1]
with tempfile.TemporaryDirectory() as temp:
    root = Path(temp).resolve()
    output = root / 'runtime.zip'
    subprocess.run([sys.executable, repo / 'ios/PluginSource/compose.py',
                    repo / 'ios/Resources/engine-runtime.zip', output,
                    '--guest-migration', '--ios-plugins'], check=True)
    with zipfile.ZipFile(output) as archive:
        for item in archive.namelist():
            if item.startswith(('files/node_modules/', 'files/runtime/ohos/plugins/',
                                'files/runtime/ohos/process/node_modules/modern-tar/', 'files/package.json')):
                archive.extract(item, root)
    sample = root / 'test.zip'
    with zipfile.ZipFile(sample, 'w', zipfile.ZIP_DEFLATED) as archive:
        archive.writestr('wrapper/package.json', json.dumps({
            'name': 'near-offline-test', 'version': '1.2.3', 'os': ['darwin'],
            'dsh': {'bundle': {'patch': './cordis.patch.yml'}}
        }))
        archive.writestr('wrapper/cordis.patch.yml', '- insert:\n    - id: near-test\n      name: near-offline-test\n')
        archive.writestr('wrapper/index.js', 'module.exports = {}')
    subprocess.run(['node', repo / 'scripts/test_ios_plugin.mjs', sample], cwd=root / 'files', check=True)
