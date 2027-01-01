import assert from 'node:assert/strict'
import { execFileSync, spawnSync } from 'node:child_process'
import { mkdtempSync, readdirSync, readFileSync, rmSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import test from 'node:test'
import Ajv2020 from 'ajv/dist/2020.js'

const cli = '.build/release/ios-sim-state'
const mcp = '.build/release/ios-sim-state-mcp'
const profilePath = 'Examples/ui-tests.profile.json'
const layerPath = 'Examples/ui-tests.layer.json'
const snapshotPath = 'Examples/ui-tests.snapshot.json'
const options = ['--profile', profilePath, '--preset', 'clean-status-bar', '--layer', layerPath]
const read = path => JSON.parse(readFileSync(path, 'utf8'))
const run = (...args) => JSON.parse(execFileSync(cli, [...args, '--compact'], { encoding: 'utf8' }))

test('CLI preserves dry-run plans and checks options and journal paths before apply', t => {
  const dir = mkdtempSync(join(tmpdir(), 'ios-sim-state-'))
  t.after(() => rmSync(dir, { recursive: true }))
  const path = join(dir, 'plan.json')
  const journal = join(dir, 'journal.json')
  const plan = run('plan', ...options, '--snapshot', snapshotPath)
  writeFileSync(path, JSON.stringify(plan))
  const report = run('apply', '--plan', path, '--journal', journal)
  assert.deepEqual(report, { plan, status: 'dryRun', receipts: [] })
  assert.deepEqual(read(journal), report)

  // Even a regression in option parsing must never run a device command in CI.
  writeFileSync(path, JSON.stringify({ ...plan, operations: [], diff: [] }))
  for (const extra of [['--confirm', 'false'], ['--plan', path], ['--confirm', '--journal']]) {
    const result = spawnSync(cli, ['apply', '--plan', path, ...extra], { encoding: 'utf8' })
    assert.equal(result.status, 1)
    assert.equal(result.stdout, '')
  }

  for (const destination of [dir, join(dir, 'missing', 'report.json')]) {
    const result = spawnSync(cli, ['apply', '--plan', path, '--confirm', '--journal', destination], {
      encoding: 'utf8',
    })
    assert.equal(result.status, 1)
    assert.match(result.stderr, /journal/)
    assert.equal(result.stdout, '')
  }
  const confirmed = run('apply', '--plan', path, '--confirm', '--journal', journal)
  assert.equal(confirmed.status, 'succeeded')
  assert.deepEqual(read(journal), confirmed)
  assert.deepEqual(readdirSync(dir).sort(), ['journal.json', 'plan.json'])
})

test('MCP schemas compile strictly and offline tool results agree with the CLI', () => {
  const version = '2026-07-28'
  const meta = {
    'io.modelcontextprotocol/protocolVersion': version,
    'io.modelcontextprotocol/clientInfo': { name: 'ci', version: '1' },
    'io.modelcontextprotocol/clientCapabilities': {},
  }
  const base = {
    profile: read(profilePath),
    overlays: [{ preset: 'clean-status-bar' }, { layer: read(layerPath) }],
  }
  const offline = { ...base, snapshot: read(snapshotPath) }
  const plan = run('plan', ...options, '--snapshot', snapshotPath)
  const diff = run('diff', ...options, '--snapshot', snapshotPath)
  assert.deepEqual(diff, {
    profileName: plan.profileName,
    targetUDID: plan.targetUDID,
    hasChanges: plan.diff.length > 0,
    diff: plan.diff,
    warnings: plan.warnings,
  })
  const cases = [
    ['simulator_presets', {}, run('presets')],
    ['simulator_compose', base, run('compose', ...options)],
    ['simulator_diff', offline, diff],
    ['simulator_plan', offline, plan],
    ['simulator_apply', { plan }, { plan, status: 'dryRun', receipts: [] }],
  ]
  const requests = [{ method: 'server/discover' }, { method: 'tools/list' }]
  for (const [name, args] of cases) {
    requests.push({ method: 'tools/call', params: { name, arguments: args } })
  }
  const input = requests.map(({ method, params }, id) =>
    JSON.stringify({ jsonrpc: '2.0', id, method, params: { _meta: meta, ...params } }),
  ).join('\n') + '\n'
  const output = execFileSync(mcp, [], { input, encoding: 'utf8' })
  const [discovery, list, ...replies] = output.trim().split('\n').map(line => JSON.parse(line).result)
  assert.ok(discovery.supportedVersions.includes(version))
  const ajv = new Ajv2020({ strict: true })
  const schemas = new Map(list.tools.map(tool => [tool.name, {
    input: ajv.compile(tool.inputSchema), output: ajv.compile(tool.outputSchema),
  }]))
  assert.equal(schemas.size, 7)
  for (const [index, [name, args, expected]] of cases.entries()) {
    const { input, output } = schemas.get(name)
    const { isError, structuredContent } = replies[index]
    assert.equal(isError, false, name)
    assert.ok(input(args), JSON.stringify(input.errors))
    assert.ok(output(structuredContent), JSON.stringify(output.errors))
    if (name === 'simulator_plan') structuredContent.generatedAt = expected.generatedAt
    assert.deepEqual(structuredContent, expected, name)
  }
})
