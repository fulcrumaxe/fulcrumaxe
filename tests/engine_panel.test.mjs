// The engine panel's logic (hooks/engine-panel/panel.mjs). Run: node --test tests/engine_panel.test.mjs
import assert from 'node:assert/strict'
import { test } from 'node:test'

import {
  agentRows, askRows, buildPanel, clean, fit, jsonObject, localDay, pickPlan, planGoal, registry, stateDir, statsSection, usageRow,
} from '../hooks/engine-panel/panel.mjs'

const NOW = Date.parse('2026-12-30T12:00:00Z')
const TODAY = localDay(NOW)
const file = (text, mtimeMs = NOW - 60000) => ({ status: 'ok', text, mtimeMs })
const MISSING = { status: 'missing' }
const EMPTY_REG = registry('')
const all = panel => fit(panel.sections).sections.flatMap(s => [s.title, ...s.lines.map(l => l.text)]).join('\n')
const input = extra => ({
  now: NOW, plan: MISSING, cursor: MISSING, events: '', agents: [], limits: [], ...extra,
})
const agent = (id, extra) => ({
  id, type: 'executor', description: 'fix the queue', status: 'running', startTime: NOW - 5 * 60000, ...extra,
})

test('nothing recorded: calm sentences, no zero that looks measured', () => {
  const panel = buildPanel(input({}))
  const text = all(panel)
  assert.match(text, /No plan for the day yet/)
  assert.match(text, /No agents running/)
  assert.match(text, /Nothing recorded here yet/)
  assert.match(text, /Not known yet/)
  assert.doesNotMatch(text, /0% used/)
  assert.equal(panel.short, 'Engine: 0 agents · waiting: not known · week: not known · /engine-panel')
})

test('half-written and wrong-shaped JSON', () => {
  for (const text of ['', '{"open_asks": {"a', 'null', '[]', '7', '{"open_asks": 3}']) {
    const { lines, waiting } = askRows(file(text), EMPTY_REG, NOW, NOW)
    assert.equal(waiting, undefined, text)
    assert.match(lines[0].text, /cannot be read right now/, text)
  }
  assert.equal(jsonObject(file('{"a')), undefined)
  assert.equal(askRows({ status: 'unreadable' }, EMPTY_REG, NOW, NOW).waiting, undefined)
  const reg = registry('art","kind":"x"}\n{"kind":"agent_st\n\nnull\n5')
  assert.equal(reg.starts.size + reg.stopped.size + reg.asks.size, 0)
})

test('control, escape and direction characters never reach a row', () => {
  const evil = 'a\u001b[31mred\u001b]8;;http://x\u0007link\u0000\r\n\t\u009b\u202eb\u200b'
  assert.equal(clean(evil), 'aredlink b')
  assert.equal(clean(undefined), '')
  assert.equal(clean({}), '')
  const panel = buildPanel(input({
    plan: file(`## Goal\n- ${evil}\n`), planName: `PLAN-${TODAY}.md`,
    agents: [agent('a1', { description: evil, name: evil })],
  }))
  assert.doesNotMatch(all(panel).replaceAll('\n', ''), /[\u0000-\u001f\u007f-\u009f\u202e]/)
})

test('very long text is cut', () => {
  const long = 'x'.repeat(100000)
  assert.equal(Array.from(clean(long)).length, 160)
  const panel = buildPanel(input({
    plan: file(`## Goal\n${`- ${long}\n`.repeat(50)}`), planName: `PLAN-${TODAY}.md`,
    agents: [agent('a1', { description: long, type: long, name: long })],
  }))
  for (const section of fit(panel.sections).sections) {
    assert.ok(section.lines.length <= 12)
    for (const line of section.lines) assert.ok(line.text.length <= 200, line.text)
  }
  assert.match(all(panel), /\+45 more/)
})

test('0 and 30 agents', () => {
  assert.deepEqual(agentRows([], EMPTY_REG, NOW), { rows: [], running: 0 })
  const many = Array.from({ length: 30 }, (_, i) => agent(`a${i}`))
  const { rows, running } = agentRows(many, EMPTY_REG, NOW)
  assert.equal(running, 30)
  assert.equal(rows.length, 30)
  assert.match(all(buildPanel(input({ agents: many }))), /\+20 more/)
  assert.equal(rows[0].text, 'executor · 5m · fix the queue')
  assert.equal(agentRows([agent('done', { status: 'completed' })], EMPTY_REG, NOW).running, 0)
})

const ev = (kind, extra) => JSON.stringify({ kind, ts: '2026-12-30T11:30:00.000Z', ...extra })
const started = (spawn, agentId, extra) => [
  ev('agent_started', { spawn_id: spawn, role: 'executor', ...extra }),
  ev('agent_linked', { spawn_id: spawn, agent_id: agentId }),
]

test('an agent the session and the engine both know is shown once', () => {
  const reg = registry([
    ...started('toolu_1', 'a1', { discussion: 14 }),
    ...started('toolu_2', 'other'),
    ...started('toolu_3', 'gone'), ev('agent_stopped', { agent_id: 'gone' }),
    ...started('toolu_4', 'ancient', { ts: '2026-12-01T00:00:00.000Z' }),
    ...started('toolu_5', 'ended'),
  ].join('\n'))
  const { rows, running } = agentRows([agent('a1'), agent('ended', { status: 'completed' })], reg, NOW)
  assert.equal(running, 2)
  assert.equal(rows[0].text, 'executor D#14 · 5m · fix the queue')
  assert.equal(rows[1].text, 'executor · 30m · engine record, not in this session')
})

test('asks: issues and team-log lines, newest first, with their age', () => {
  const cursor = file(JSON.stringify({
    open_asks: { aaaa: 11, bbbb: 12 }, open_issue_asks: { c: 40 },
  }), NOW - 3 * 3600000)
  const reg = registry(ev('ask_raised', { ask_id: 'bbbb', ask_kind: 'merge_blocked', pr: 12, discussion: 3 }))
  const { lines, foot, waiting } = askRows(cursor, reg, NOW - 12 * 60000, NOW)
  assert.equal(waiting, 3)
  assert.deepEqual([...lines, ...foot].map(l => l.text), [
    'Issue #40 is labelled needs-boss',
    'PR #12 D#3: a merge is blocked',
    'Team log: asks for you',
    'record changed 3h 0m ago · loop last ran 12m ago',
  ])
  const none = askRows(file('{"open_asks":{},"open_issue_asks":{}}'), reg, undefined, NOW)
  assert.equal(none.waiting, 0)
  assert.match(none.lines[0].text, /Nothing open/)
  assert.match(none.foot[0].text, /no loop run recorded/)
})

test('asks: issues never looked up are not known, not none', () => {
  const unknown = askRows(file('{"open_asks":{}}'), registry(''), undefined, NOW)
  assert.equal(unknown.waiting, undefined)
  assert.deepEqual(unknown.lines.map(l => l.text), ['Issues labelled needs-boss: not known yet.'])
  const some = askRows(file('{"open_asks":{"a":1}}'), registry(''), undefined, NOW)
  assert.equal(some.waiting, 1)
  assert.equal(some.lines.at(-1).text, 'Issues labelled needs-boss: not known yet.')
  const at = JSON.stringify({ open_asks: {}, open_issue_asks: {}, open_issue_asks_at: (NOW - 7 * 60000) / 1000 })
  assert.match(askRows(file(at), registry(''), undefined, NOW).foot[0].text, /issues looked up 7m ago/)
})

test('weekly usage: the session figure or "not known", never an old one', () => {
  for (const limits of [undefined, [], [{ kind: 'five_hour', percentUsed: 50 }], [{ kind: 'seven_day' }]]) {
    assert.equal(usageRow(limits, NOW).line.text, 'Not known yet.')
  }
  const past = usageRow([{ kind: 'seven_day', percentUsed: 92, resetsAt: '2026-12-24T12:00:00Z' }], NOW)
  assert.equal(past.percent, undefined)
  assert.match(past.line.text, /week that has reset/)
  const now = usageRow([{ kind: 'seven_day', percentUsed: 92, resetsAt: '2026-12-31T12:00:00Z' }], NOW)
  assert.equal(now.percent, 92)
  assert.equal(now.line.tone, 'warn')
  assert.equal(now.line.text, '92% used as of the last answer')
  assert.match(now.reset.text, /^resets \w{3} \d+ (Dec|Jan) \d\d:\d\d \(UTC[+-]/)
  assert.equal(usageRow([{ kind: 'seven_day', percentUsed: 7 }], NOW).reset.text, 'reset time not known')
})

test('the plan: which file, which list, and an old one is not shown as the goal', () => {
  const entries = [
    { name: 'PLAN-2026-12-01.md', mtimeMs: 5 }, { name: 'PLAN-2026-12-02.md', mtimeMs: 9 },
    { name: 'PLAN-template.md', mtimeMs: 99 }, { name: 'config.json', mtimeMs: 100 },
  ]
  assert.equal(pickPlan(entries, TODAY), 'PLAN-2026-12-02.md')
  assert.equal(pickPlan(entries, '2026-12-01'), 'PLAN-2026-12-01.md')
  assert.equal(pickPlan([], TODAY), undefined)
  const plan = [
    '# Plan', '## Morning ritual', '- [ ] run the script', "## Today's wins", '- (none yet)',
    '## P0 — Must ship today', '<!-- - not this -->', '## P1 — High value', '- [x] D#3 — a', '- D#4 — b',
  ].join('\n')
  assert.deepEqual(planGoal(plan).items, [{ text: 'D#3 — a', isDone: true }, { text: 'D#4 — b', isDone: false }])
  assert.equal(planGoal(`${plan}\n## Goal\n1. ship the panel`).items[0].text, 'ship the panel')
  assert.deepEqual(planGoal('').items, [])
  const old = buildPanel(input({ plan: file(plan, NOW - 72 * 3600000), planName: 'PLAN-2026-12-02.md' }))
  assert.match(all(old), /No plan for today \(last: 2026-12-02\)/)
  const said = buildPanel(input({ plan: file('## Goal\n- x'), planName: 'PLAN-2026-12-02.md' }))
  const goal = fit(said.sections, 40, 36).sections.find(s => s.title === "Today's goal")
  assert.ok(goal.lines.every(l => l.text.length <= 36), goal.lines[0].text)
  assert.doesNotMatch(all(old), /D#3|D#4/)
  assert.deepEqual(planGoal('## Goal\n- [ ] TODO\n- tbd').items, [])
  assert.match(all(buildPanel(input({ plan: file(''), planName: `PLAN-${TODAY}.md` }))), /names no goal yet/)
})

test('the state folder is found the way the engine finds it', () => {
  const home = '/home/someone'
  assert.deepEqual(stateDir({ envDir: '/e', config: { state_dir: '/c' }, home, isLayout2: true }), { dir: '/e' })
  assert.deepEqual(stateDir({ config: { state_dir: '~/s' }, home, isLayout2: true }), { dir: `${home}/s` })
  assert.deepEqual(stateDir({ config: {}, home, isLayout2: false }), { dir: `${home}/.autonomous-forever-state` })
  for (const bad of [
    { config: {}, home, isLayout2: true }, { config: { state_dir: 'rel' }, home, isLayout2: false },
    { envDir: 'rel', config: {}, home, isLayout2: false }, { config: {}, isLayout2: false },
  ]) assert.ok('problem' in stateDir(bad), JSON.stringify(bad))
  const panel = buildPanel(input({ stateProblem: 'this project names no state folder' }))
  assert.match(all(panel), /Not known: this project names no state folder\./)
})

const height = view => view.sections.reduce((n, s) => n + (s.title ? 1 : 0) + s.lines.length, 0)
  + (view.isSpaced ? view.sections.length - 1 : 0)

test('the order: usage, waiting, agents, goal', () => {
  const titles = buildPanel(input({})).sections.map(s => s.title)
  assert.deepEqual(titles, ['Weekly usage', 'Waiting for you', 'Agents', "Today's goal", ''])
})

test('a short pane shortens the agents first and says how many are hidden', () => {
  const panel = buildPanel(input({
    agents: Array.from({ length: 9 }, (_, i) => agent(`a${i}`)), cursor: file('{"open_asks":{"a":1,"b":2},"open_issue_asks":{}}'),
    plan: file('## Goal\n- one\n- two\n- three'), planName: `PLAN-${TODAY}.md`,
  }))
  const roomy = fit(panel.sections, 100)
  assert.equal(height(roomy), 26)
  assert.equal(roomy.isSpaced, true)
  for (let rows = 40; rows >= 11; rows -= 1) {
    const view = fit(panel.sections, rows)
    assert.ok(height(view) <= rows, `${rows} rows, got ${height(view)}`)
    assert.deepEqual(view.sections.map(s => s.title),
      ['Weekly usage', 'Waiting for you (2)', 'Agents (9)', "Today's goal", ''])
    const agentsShown = view.sections[2].lines.filter(l => l.text.startsWith('executor')).length
    const hidden = Number(/^\+(\d+) more$/.exec(view.sections[2].lines.at(-1).text)?.[1] ?? 0)
    assert.equal(agentsShown + hidden, 9, `${rows} rows`)
  }
  const some = fit(panel.sections, 20)
  assert.match(some.sections[2].lines.at(-1).text, /^\+\d more$/)
  assert.equal(some.sections[3].lines.length, 4)
})

test('an ask says what it is about, with its number after it', () => {
  const cursor = file('{"open_asks":{"a":1},"open_issue_asks":{"i":40}}')
  const reg = registry('{"kind":"ask_raised","ask_id":"a","ask_kind":"other","pr":52}')
  const asks = file(JSON.stringify({ asks: { a: { title: 'pick\u001b[31m a\nhost '.concat('x'.repeat(300)) }, i: { title: 'Which plan?' } } }))
  const { lines } = askRows(cursor, reg, NOW, NOW, asks)
  const shown = fit([{ id: 'asks', title: 'W', lines }], 20, 40).sections[0].lines.map(l => l.text)
  assert.equal(shown[0], 'Which plan? · #40')
  assert.equal(shown[1].length, 40)
  assert.match(shown[1], /^pick a host x+… · PR #52$/)
  for (const bad of [undefined, { status: 'missing' }, file('{"asks":{"a":'), file('{"asks":{"a":{"title":7}}}')]) {
    const { lines: plain } = askRows(cursor, reg, NOW, NOW, bad)
    assert.deepEqual(plain.map(l => l.text), ['Issue #40 is labelled needs-boss', 'PR #52: asks for you'])
  }
})

test('the statistics: left out without the file, and never 0 for unmeasured', () => {
  assert.equal(statsSection(undefined, TODAY, NOW), undefined)
  assert.equal(statsSection({ status: 'missing' }, TODAY, NOW), undefined)
  assert.ok(buildPanel(input({})).sections.every(s => s.id !== 'stats'))
  assert.match(statsSection(file('{"day":'), TODAY, NOW).lines[0].text, /cannot be read/)
  const none = statsSection(file(JSON.stringify({ day: TODAY, merged: null, merge_median_s: null, repairs: null })), TODAY, NOW)
  assert.equal(none.lines.length, 3)
  assert.ok(none.lines.every(l => /: not measured$/.test(l.text)))
  const data = { day: TODAY, merged: { today: 0, week: 14 }, merge_median_s: 11400, repairs: { prs: 14, average: 0.6, none: 9 }, reviews: { pass: 20 }, agents_today: 12 }
  const full = buildPanel(input({ stats: file(JSON.stringify(data)) })).sections.find(s => s.id === 'stats')
  assert.match(full.title, /^Engine today \/ 7 days \(.+ ago\)$/)
  assert.deepEqual(full.lines.map(l => l.text), [
    'PRs merged: 0 today · 14 in 7 days',
    'Median open to merge: 3h 10m (7 days)',
    'Repair rounds per PR: 0.6 · 9 of 14 needed none',
  ])
  const old = statsSection(file(JSON.stringify({ ...data, day: '2026-12-01' })), TODAY, NOW)
  assert.match(old.title, /^Engine as of 2026-12-01/)
  assert.equal(old.lines[0].text, 'PRs merged: 0 that day · 14 in 7 days')
})

test('a stranger is listed after the team, and a strange issue title names its author', () => {
  const cursor = file('{"open_asks":{"a":1,"s":2},"open_issue_asks":{"i":40}}')
  const asks = file('{"asks":{"a":{"title":"ours"},"s":{"outside":true},"i":{"title":"Odd","by":"mallory"}}}')
  const { lines } = askRows(cursor, registry(''), NOW, NOW, asks)
  const shown = fit([{ id: 'asks', title: 'W', lines, max: 2 }], 20, 40).sections[0].lines.map(l => l.text)
  assert.deepEqual(shown, ['Odd · #40 by mallory', 'ours', '+1 more'])
})

test('invisible format characters are removed from any text', () => {
  assert.equal(clean('a\u00adb\u2060c\u{e0041}d\ufff9e\u202ef'), 'abcdef')
})

test('a state folder variable that is set but empty counts as unset', () => {
  const at = { envDir: '', config: { state_dir: '/named' }, home: '/h', isLayout2: false }
  assert.deepEqual(stateDir(at), { dir: '/named' })
  assert.deepEqual(stateDir({ ...at, config: {} }), stateDir({ config: {}, home: '/h', isLayout2: false }))
})

test('an unavailable agent list is said', () => {
  assert.match(all(buildPanel(input({ agents: undefined }))), /agent list is not available/)
})
