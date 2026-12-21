import assert from 'node:assert/strict'
import { fileURLToPath } from 'node:url'
import { readFileSync } from 'node:fs'
import { spawnSync } from 'node:child_process'
import { receipt } from './task-receipt.mjs'

const read = name => readFileSync(new URL('../ios/Near/' + name + '.swift', import.meta.url), 'utf8')
const desk = read('TaskDesk'), report = read('TaskReport')
const source = { stage: 'write', revision: 'fixture', artifact: fileURLToPath(import.meta.url), exitCode: 0 }
const stages = ['write', 'build', 'run', 'test', 'accept']
assert.ok(report.includes(JSON.stringify(stages).replaceAll(',', ', ')))
for (const stage of stages) {
  const sample = { ...source, stage, device: 'sample', confirmed: true }
  const proc = spawnSync(process.execPath, [fileURLToPath(new URL('./task-receipt.mjs', import.meta.url))],
    { input: JSON.stringify(sample), encoding: 'utf8' })
  assert.equal(proc.status, 0, proc.stderr)
  assert.deepEqual(JSON.parse(proc.stdout), receipt(sample))
  assert.equal(receipt({ ...sample, exitCode: 1 }).passed, false)
}
assert.throws(() => receipt({ ...source, stage: 'run' }))
assert.throws(() => receipt({ ...source, stage: 'unknown' }))
assert.throws(() => receipt({ ...source, artifact: '' }))
assert.throws(() => receipt({ ...source, exitCode: undefined }))
assert.equal(receipt({ ...source, stage: 'accept', device: 'sample' }).passed, false)
assert.ok(read('EngineEventReducer').includes('TaskReportCheck.run()'))
assert.ok(report.includes('calls.remove(id) != nil') && report.includes('seq > sequence'))
assert.ok(report.includes('proofs.first?.revision == receipt.revision') && report.includes('proofs[2].device == receipt.device'))
assert.ok(desk.includes('EngineHistory.shared.load') && desk.includes('item.cursor') && desk.includes('completeFileProtection'))
assert.ok(desk.includes('id != parent') && desk.includes('guard save(copy) else { return }'))
assert.doesNotMatch(desk.slice(0, desk.indexOf('func delegate(')), /session\/prompt|session\/create/)
assert.ok(read('TaskDeskView').includes('store.openEngineSession(row)'))
console.log('Task receipts, evidence gates, recovery and explicit delegation checks passed')
