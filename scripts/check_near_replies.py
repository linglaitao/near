"""Exercise the shipped prompt expression and real PluginManager with a wrapped ZIP."""
from pathlib import Path
import json
import subprocess
import sys
import tempfile
import zipfile

repo = Path(__file__).resolve().parents[1]
with tempfile.TemporaryDirectory() as temp:
    root = Path(temp).resolve()
    out = root / "runtime.zip"
    subprocess.run([sys.executable, repo / "ios/PluginSource/compose.py",
                    repo / "ios/Resources/engine-runtime.zip", out,
                    "--guest-migration", "--ios-plugins"], check=True)
    with zipfile.ZipFile(out) as archive:
        for item in archive.namelist():
            if item.startswith(("files/node_modules/", "files/runtime/ohos/plugins/",
                                "files/runtime/ohos/process/node_modules/modern-tar/", "files/package.json")):
                archive.extract(item, root)
    files = root / "files"
    subprocess.run(["node", "--input-type=module", "-"], cwd=files, check=True, input=r"""
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { renderPrompt } from './node_modules/@deepseek-ai/dsh-system-prompt/lib/index.js';
const loop = readFileSync('node_modules/@deepseek-ai/dsh-agent-loop/lib/index.js', 'utf8');
const expression = loop.match(/const renderedPrompt = renderPrompt\(assembly\) \+ (".*");/);
assert(expression);
const rules = JSON.parse(expression[1]);
for (const online of [false, true]) {
  const sections = [{name:'persona', text:'Near', interpolate:false}];
  if (online) sections.push({name:'mcp:near-local', text:'device()', interpolate:false});
  for (let turn=0; turn<3; ++turn) {
    const prompt = renderPrompt({sections}) + rules;
    assert.equal(prompt.split('```near-card').length, 2);
    for (const format of ['tables', '$$x$$', 'HTTPS', 'items', 'by default']) assert(prompt.includes(format));
    const card = JSON.parse(prompt.split('```near-card\n')[1].split('\n```')[0]);
    assert(card.title && card.items.every(x => typeof x === 'string') && card.url.startsWith('https://'));
  }
}
console.log('PASS system prompt with and without MCP, three turns, example JSON');
""", text=True)
    sample = root / "wrapped.zip"
    with zipfile.ZipFile(sample, "w", zipfile.ZIP_DEFLATED) as archive:
        archive.writestr("README.md", "not part of the plugin")
        archive.writestr("._Near", "metadata")
        archive.writestr("export/plugin/package.json", json.dumps({
            "name": "near-offline-test", "version": "1.2.3", "os": ["darwin"],
            "dsh": {"bundle": {"patch": "./cordis.patch.yml"}}
        }))
        archive.writestr("export/plugin/cordis.patch.yml", "- insert:\n    - id: near-test\n      name: near-offline-test\n")
        archive.writestr("export/plugin/index.js", "module.exports = {}")
    subprocess.run(["node", repo / "scripts/test_ios_plugin.mjs", sample], cwd=files, check=True)
