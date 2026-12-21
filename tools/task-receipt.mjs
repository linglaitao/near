// Read one completed check from stdin. Keep logs outside chat, return only the receipt.
import { readFileSync, statSync } from 'node:fs'
import { pathToFileURL } from 'node:url'

export function receipt(result) {
  const { stage, revision, artifact, device, exitCode } = result
  const required = ['write', 'build', 'run', 'test', 'accept']
  if (!required.includes(stage)) throw Error('unknown stage')
  for (const field of [revision, artifact]) {
    if (typeof field !== 'string' || !field.trim() || field.length > 1024) throw Error('missing revision or artifact')
  }
  if (!Number.isInteger(exitCode) || exitCode < 0) throw Error('missing exit status')
  if (required.indexOf(stage) >= 2 && (typeof device !== 'string' || !device.trim())) throw Error('missing device')
  const file = statSync(artifact)
  if (!file.isFile() || !file.size) throw Error('expected a nonempty evidence file')
  const passed = exitCode === 0 && (stage !== 'accept' || result.confirmed === true)
  return { stage, revision, artifact, passed, ...(typeof device === 'string' ? { device } : {}) }
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  try {
    const proof = receipt(JSON.parse(readFileSync(0, 'utf8')))
    console.log(JSON.stringify(proof))
    if (!proof.passed) process.exitCode = 1
  } catch (error) {
    console.error(error.message)
    process.exitCode = 2
  }
}
