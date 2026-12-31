// The engine panel's logic: file texts and session values in, rows out. No I/O, no clock of
// its own, so tests run it directly. Everything read from a file is data: cleaned and cut
// before it is shown. An unknown value is said to be unknown, never shown as zero.

/**
 * @typedef {{ status: 'ok', text: string, mtimeMs: number }
 *   | { status: 'missing' } | { status: 'unreadable' }} Source
 * @typedef {{ id: string, type: string, description: string, status: string,
 *   startTime: number, name?: string }} SessionAgent
 * @typedef {{ kind: string, percentUsed: number, resetsAt?: string }} RateLimit
 * @typedef {{ text: string, tail?: string, tone?: 'dim' | 'warn' }} Line
 * @typedef {{ id?: 'usage' | 'asks' | 'agents' | 'goal' | 'stats', title: string, lines: Line[],
 *   foot?: Line[], max?: number }} Section lines is a list that may be shortened to max or to
 *   the room there is; foot always shows.
 * @typedef {{ sections: Section[], short: string, isEngine: boolean }} Panel
 * @typedef {{ role: string, discussion?: number, startedMs?: number }} Start
 * @typedef {{ starts: Map<string, Start>, stopped: Set<string>,
 *   asks: Map<string, { kind: string, discussion?: number, pr?: number }> }} Registry
 */

const MAX_LINE = 160
const PLAN_ROWS = 5
const AGENT_ROWS = 10
const ASK_ROWS = 6
const RUNNING = ['pending', 'running', 'waiting', 'idle']
// An engine-recorded start older than this with no stop is taken for a lost stop record.
const STALE_AGENT_MS = 24 * 60 * 60 * 1000

const ASK_WORDS = /** @type {Record<string, string>} */ ({
  owner_decision: 'needs your decision',
  merge_blocked: 'a merge is blocked',
  credential: 'needs a credential',
  budget: 'budget or usage limit',
  review_blocked: 'a review is blocked',
  other: 'asks for you',
})

/** One line of plain text: no escape sequences, control or direction characters, cut to max.
 * @param {unknown} value @param {number} [max] @returns {string} */
export function clean(value, max = MAX_LINE) {
  if (typeof value !== 'string') return ''
  const flat = value
    .slice(0, 4000)
    .replace(/\u001b\][^\u0007\u001b]*(\u0007|\u001b\\)/g, '')
    .replace(/\u001b\[[0-?]*[ -/]*[@-~]/g, '')
    .replace(/[\u0000-\u001f\u007f-\u009f\u2028\u2029]/g, ' ')
    .replace(/\p{Cf}/gu, '')
    .replace(/ {2,}/g, ' ')
    .trim()
  const chars = Array.from(flat)
  return chars.length > max ? `${chars.slice(0, max - 1).join('')}…` : flat
}

/** @param {Source} source @returns {Record<string, unknown> | undefined} undefined when the
 * text is not a JSON object, a half-written file included. */
export function jsonObject(source) {
  if (source.status !== 'ok') return undefined
  try {
    const value = JSON.parse(source.text)
    return value !== null && typeof value === 'object' && !Array.isArray(value) ? value : undefined
  } catch {
    return undefined
  }
}

/** @param {unknown} value @returns {value is number} */
const isNumber = value => typeof value === 'number' && Number.isFinite(value)

/** @param {number} ms @returns {string} */
export function span(ms) {
  const minutes = Math.floor(Math.max(0, ms) / 60000)
  if (minutes < 1) return 'under a minute'
  if (minutes < 60) return `${minutes}m`
  const hours = Math.floor(minutes / 60)
  if (hours < 48) return `${hours}h ${minutes % 60}m`
  return `${Math.floor(hours / 24)}d`
}

const DAYS = ['Sun', 'Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat']
const MONTHS = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec']
/** @param {number} n */
const two = n => String(n).padStart(2, '0')

/** @param {number} ms @returns {string} YYYY-MM-DD in the local time zone. */
export function localDay(ms) {
  const d = new Date(ms)
  return `${d.getFullYear()}-${two(d.getMonth() + 1)}-${two(d.getDate())}`
}

/** @param {number} ms @returns {string} weekday, date, time and offset in the local zone. */
export function localMoment(ms) {
  const d = new Date(ms)
  const offset = -d.getTimezoneOffset()
  const size = Math.abs(offset)
  const minutes = size % 60 ? `:${two(size % 60)}` : ''
  const zone = `UTC${offset < 0 ? '-' : '+'}${Math.floor(size / 60)}${minutes}`
  return `${DAYS[d.getDay()]} ${d.getDate()} ${MONTHS[d.getMonth()]} ${two(d.getHours())}:${two(d.getMinutes())} (${zone})`
}

/** The state folder, resolved as the engine's scripts do: the environment variable, then
 * project.json's state_dir, then (layout 1 only) the engine's default in the home folder.
 * @param {{ envDir?: string, config?: Record<string, unknown>, home?: string, isLayout2: boolean }} at
 * @returns {{ dir: string } | { problem: string }} */
export function stateDir({ envDir, config, home, isLayout2 }) {
  /** @param {string} path */
  const expand = path => (home && (path === '~' || path.startsWith('~/')) ? home + path.slice(1) : path)
  if (envDir) { // set but empty counts as unset, as in state-dir.sh
    const dir = expand(envDir)
    return dir.startsWith('/') ? { dir } : { problem: 'AUTONOMOUS_TEAM_STATE_DIR is not an absolute path' }
  }
  const named = config?.['state_dir']
  if (typeof named === 'string' && named.trim() !== '') {
    const dir = expand(named)
    return dir.startsWith('/') ? { dir } : { problem: 'state_dir in project.json is not an absolute path' }
  }
  if (isLayout2 || !home) return { problem: 'this project names no state folder' }
  return { dir: `${home}/.autonomous-forever-state` }
}

/** Today's plan, else the newest one, as scripts/start-the-day.sh picks it.
 * @param {readonly { name: string, mtimeMs: number }[]} entries @param {string} today
 * @returns {string | undefined} */
export function pickPlan(entries, today) {
  const plans = entries.filter(e => /^PLAN-\d{4}-\d{2}-\d{2}\.md$/.test(e.name))
  const todays = plans.find(e => e.name === `PLAN-${today}.md`)
  return (todays ?? [...plans].sort((a, b) => b.mtimeMs - a.mtimeMs)[0])?.name
}

/** The plan's goal: the list under its "goal" heading, else its P0 list, else P1.
 * @param {string} text @returns {{ heading: string, items: { text: string, isDone: boolean }[] }} */
export function planGoal(text) {
  /** @type {{ heading: string, items: { text: string, isDone: boolean }[] }[]} */
  const found = []
  const lines = text.replace(/<!--[\s\S]*?(-->|$)/g, '').split('\n')
  for (const line of lines) {
    const heading = /^#{1,4}\s+(.*)$/.exec(line)
    if (heading) {
      found.push({ heading: clean(heading[1], 60), items: [] })
      continue
    }
    const item = /^(?:[-*]|\d+\.)\s+(?:\[([ xX])\]\s*)?(.*)$/.exec(line)
    const words = clean(item?.[2])
    if (item && words && !/^(\(none yet\)|TODO|TBD)$/i.test(words)) {
      found.at(-1)?.items.push({ text: words, isDone: item[1] === 'x' || item[1] === 'X' })
    }
  }
  for (const wanted of [/\bgoals?\b/i, /^P0\b/i, /^P1\b/i]) {
    const section = found.find(s => wanted.test(s.heading) && s.items.length > 0)
    if (section) return section
  }
  return { heading: '', items: [] }
}

/** What the tail of engine-events.jsonl says. A line that does not parse (the cut first one,
 * a half-written last one) is left out.
 * @param {string} tail @returns {Registry} */
export function registry(tail) {
  /** @type {Registry} */
  const out = { starts: new Map(), stopped: new Set(), asks: new Map() }
  /** @type {Map<string, Start>} */
  const spawns = new Map()
  for (const line of tail.split('\n')) {
    let event
    try {
      event = JSON.parse(line)
    } catch {
      continue
    }
    if (!event || typeof event !== 'object') continue
    const discussion = isNumber(event.discussion) ? event.discussion : undefined
    if (event.kind === 'agent_started' && typeof event.spawn_id === 'string') {
      const startedMs = Date.parse(event.ts)
      spawns.set(event.spawn_id, {
        role: clean(event.role, 40),
        discussion,
        startedMs: Number.isNaN(startedMs) ? undefined : startedMs,
      })
    } else if (event.kind === 'agent_linked' && typeof event.agent_id === 'string') {
      const start = spawns.get(event.spawn_id)
      if (start) out.starts.set(event.agent_id, start)
    } else if (event.kind === 'agent_stopped' && typeof event.agent_id === 'string') {
      out.stopped.add(event.agent_id)
    } else if (event.kind === 'ask_raised' && typeof event.ask_id === 'string') {
      const pr = isNumber(event.pr) ? event.pr : undefined
      out.asks.set(event.ask_id, { kind: String(event.ask_kind), discussion, pr })
    }
  }
  return out
}

/** The session's own agents, with what the engine's records add, each agent once.
 * @param {readonly SessionAgent[]} session @param {Registry} reg @param {number} now
 * @returns {{ rows: Line[], running: number }} */
export function agentRows(session, reg, now) {
  const rows = []
  for (const agent of session) {
    if (!RUNNING.includes(agent.status)) continue
    const start = reg.starts.get(agent.id)
    const type = clean(agent.type, 40) || 'agent'
    const name = clean(agent.name, 40)
    const who = name && name !== type ? `${name} (${type})` : type
    const on = start?.discussion ? ` D#${start.discussion}` : ''
    const since = isNumber(agent.startTime) && agent.startTime > 0 ? ` · ${span(now - agent.startTime)}` : ''
    const state = agent.status === 'running' ? '' : ` · ${agent.status}`
    const what = clean(agent.description, 80)
    rows.push({ text: clean(`${who}${on}${since}${state}${what ? ` · ${what}` : ''}`) })
  }
  const inSession = new Set(session.map(a => a.id))
  for (const [id, start] of reg.starts) {
    if (inSession.has(id) || reg.stopped.has(id)) continue
    if (start.startedMs === undefined || now - start.startedMs > STALE_AGENT_MS) continue
    const on = start.discussion ? ` D#${start.discussion}` : ''
    rows.push({
      text: `${start.role || 'agent'}${on} · ${span(now - start.startedMs)} · engine record, not in this session`,
      tone: /** @type {const} */ ('dim'),
    })
  }
  return { rows, running: rows.length }
}

/** Open needs-boss items as the team-log poll last recorded them.
 * @param {Source} cursor engine-team-log-cursor.json @param {Registry} reg
 * @param {number | undefined} loopMs when the loop last ran @param {number} now
 * @param {Source} [titles] engine-asks.json: what each ask is about
 * @returns {{ lines: Line[], foot?: Line[], waiting: number | undefined }} */
export function askRows(cursor, reg, loopMs, now, titles) {
  if (cursor.status === 'missing') {
    return { lines: [{ text: 'Nothing recorded here yet. The loop records it when it runs.', tone: 'dim' }], waiting: undefined }
  }
  const data = jsonObject(cursor)
  const comments = data?.['open_asks']
  if (cursor.status !== 'ok' || !comments || typeof comments !== 'object') {
    return { lines: [{ text: 'The record cannot be read right now. Trying again shortly.', tone: 'dim' }], waiting: undefined }
  }
  const issues = data?.['open_issue_asks']
  // Absent: no look-up of the labelled issues has worked. That is not "none open".
  const isLooked = Boolean(issues && typeof issues === 'object')
  const lookedAt = data?.['open_issue_asks_at']
  const kept = titles && jsonObject(titles)?.['asks']
  /** @param {string} id @returns {Record<string, any> | undefined} */
  const entryOf = id => (kept && typeof kept === 'object' ? /** @type {Record<string, any>} */ (kept)[id] : undefined)
  /** @param {string} id @returns {string} the ask's title, or nothing */
  const titleOf = id => clean(entryOf(id)?.title, 120)
  /** @type {Line[]} */
  const lines = []
  if (issues && typeof issues === 'object') {
    const open = Object.entries(issues).flatMap(([id, n]) => (isNumber(n) ? [{ id, number: n }] : []))
    for (const { id, number } of open.sort((a, b) => b.number - a.number)) {
      const title = titleOf(id)
      const by = clean(entryOf(id)?.by, 45)
      lines.push(
        title
          ? { text: title, tail: ` · #${number}${by ? ` by ${by}` : ''}`, tone: 'warn' }
          : { text: `Issue #${number} is labelled needs-boss`, tone: 'warn' },
      )
    }
  }
  // Newest first, and a stranger's after the team's, so it cannot push theirs under "+n more".
  const isOutside = /** @param {string} id */ id => Number(entryOf(id)?.outside === true)
  for (const id of Object.keys(comments).reverse().sort((a, b) => isOutside(a) - isOutside(b))) {
    const ask = reg.asks.get(id)
    const words = ASK_WORDS[ask?.kind ?? 'other'] ?? 'asks for you'
    const about = [ask?.pr && `PR #${ask.pr}`, ask?.discussion && `D#${ask.discussion}`].filter(Boolean).join(' ')
    const title = titleOf(id)
    lines.push(
      title
        ? { text: title, ...(about ? { tail: ` · ${about}` } : {}), tone: 'warn' }
        : { text: `${about || 'Team log'}: ${words}`, tone: 'warn' },
    )
  }
  // Without a look-up, an empty list says nothing about how many wait.
  const waiting = lines.length === 0 && !isLooked ? undefined : lines.length
  if (!isLooked) lines.push({ text: 'Issues labelled needs-boss: not known yet.', tone: 'dim' })
  else if (waiting === 0) lines.push({ text: 'Nothing open in the last record.' })
  const ran = loopMs === undefined ? 'no loop run recorded' : `loop last ran ${span(now - loopMs)} ago`
  const looked = isNumber(lookedAt) ? ` · issues looked up ${span(now - lookedAt * 1000)} ago` : ''
  /** @type {Line[]} */
  const foot = [{ text: `record changed ${span(now - cursor.mtimeMs)} ago${looked} · ${ran}`, tone: 'dim' }]
  return { lines, foot, waiting }
}

/** The weekly window as the session reports it. Never an estimate.
 * @param {readonly RateLimit[] | undefined} limits @param {number} now
 * @returns {{ line: Line, reset?: Line, percent: number | undefined }} */
export function usageRow(limits, now) {
  const week = limits?.find(l => l.kind === 'seven_day')
  if (!week || !isNumber(week.percentUsed)) return { line: { text: 'Not known yet.', tone: 'dim' }, percent: undefined }
  const resets = week.resetsAt === undefined ? Number.NaN : Date.parse(week.resetsAt)
  if (resets <= now) {
    return { line: { text: 'Not known yet: the last figure was from a week that has reset.', tone: 'dim' }, percent: undefined }
  }
  const when = Number.isNaN(resets) ? 'reset time not known' : `resets ${localMoment(resets)}`
  const percent = week.percentUsed
  /** @type {Line} */
  const line = { text: `${percent}% used as of the last answer`, ...(percent >= 90 ? { tone: 'warn' } : {}) }
  return { line, reset: { text: when, tone: 'dim' }, percent }
}

/** @param {Source} source @param {string} today @param {string | undefined} name @param {number} now
 * @returns {{ lines: Line[], foot?: Line[] }} */
function planLines(source, today, name, now) {
  if (name === undefined || source.status === 'missing') {
    return { lines: [{ text: 'No plan for the day yet.', tone: 'dim' }] }
  }
  if (source.status !== 'ok') return { lines: [{ text: 'The plan cannot be read right now.', tone: 'dim' }] }
  const date = name.slice(5, 15)
  // An old plan is not today's goal: say so instead of showing its list.
  if (date !== today) return { lines: [{ text: `No plan for today (last: ${date})`, tone: 'dim' }] }
  const goal = planGoal(source.text)
  /** @type {Line[]} */
  const lines = goal.items.map(item => ({
    text: `${item.isDone ? '[x]' : '[ ]'} ${item.text}`,
    ...(item.isDone ? { tone: /** @type {const} */ ('dim') } : {}),
  }))
  if (lines.length === 0) lines.push({ text: 'The plan names no goal yet.', tone: 'dim' })
  return { lines, foot: [{ text: `today's plan · changed ${span(now - source.mtimeMs)} ago`, tone: 'dim' }] }
}

/** One line per figure in panel-stats.json: add the next figure here.
 * @type {readonly ((data: Record<string, any>, todays: string) => string)[]} */
const STAT_LINES = [
  ({ merged }, todays) =>
    isNumber(merged?.today) && isNumber(merged?.week)
      ? `PRs merged: ${merged.today} ${todays} · ${merged.week} in 7 days`
      : 'PRs merged: not measured',
  ({ merge_median_s: median }) =>
    isNumber(median) && median > 0 ? `Median open to merge: ${span(median * 1000)} (7 days)` : 'Median open to merge: not measured',
  ({ repairs }) =>
    isNumber(repairs?.average) && isNumber(repairs?.none) && isNumber(repairs?.prs)
      ? `Repair rounds per PR: ${repairs.average} · ${repairs.none} of ${repairs.prs} needed none`
      : 'Repair rounds: not measured',
]

/** The statistics the engine wrote last. A number it did not measure is said so, never shown as 0.
 * @param {Source | undefined} source panel-stats.json @param {string} today @param {number} now
 * @returns {Section | undefined} nothing without the file */
export function statsSection(source, today, now) {
  if (!source || source.status === 'missing') return undefined
  const data = jsonObject(source)
  if (source.status !== 'ok' || !data || typeof data['day'] !== 'string') {
    return { id: 'stats', title: 'Engine today / 7 days', lines: [{ text: 'The figures cannot be read right now.', tone: 'dim' }] }
  }
  const day = clean(data['day'], 10)
  const isToday = day === today
  const age = `${span(now - source.mtimeMs)} ago`
  return {
    id: 'stats',
    title: isToday ? `Engine today / 7 days (${age})` : `Engine as of ${day} (${age})`,
    lines: STAT_LINES.map(line => ({ text: line(data, isToday ? 'today' : 'that day') })),
  }
}

/** What fits in the pane: lists are shortened with "+n more", the agents first, so that no
 * heading and no line disappears below the pane's edge unsaid. Each line is one row.
 * @param {readonly Section[]} sections @param {number} [rows] the pane's body rows
 * @param {number} [columns] its body width, to cut a title before its number
 * @returns {{ sections: { title: string, lines: Line[] }[], isSpaced: boolean }} */
export function fit(sections, rows, columns) {
  /** @param {Line} line @returns {Line} */
  const joined = ({ tail, ...line }) => {
    if (!tail) return line
    const room = columns === undefined || columns <= 0 ? Infinity : Math.max(columns - tail.length, 12)
    const text = line.text.length > room ? `${line.text.slice(0, room - 1)}…` : line.text
    return { ...line, text: text + tail }
  }
  const shown = sections.map(s => Math.min(s.lines.length, s.max ?? s.lines.length))
  let isSpaced = true
  const height = () =>
    sections.reduce(
      (sum, s, i) =>
        sum + (s.title ? 1 : 0) + (shown[i] ?? 0) + ((shown[i] ?? 0) < s.lines.length ? 1 : 0) + (s.foot?.length ?? 0),
      isSpaced ? sections.length - 1 : 0,
    )
  const isTall = () => rows !== undefined && rows > 0 && height() > rows
  /** @param {Section['id']} id @param {number} floor */
  const shorten = (id, floor) => {
    const i = sections.findIndex(s => s.id === id)
    // A list of one is a sentence or a single item: hiding it would save no row.
    if (i < 0 || (sections[i]?.lines.length ?? 0) <= 1) return
    while (isTall() && (shown[i] ?? 0) > floor) shown[i] = (shown[i] ?? 0) - 1
  }
  shorten('agents', 3)
  if (isTall()) isSpaced = false
  shorten('agents', 0)
  shorten('goal', 0)
  shorten('stats', 0)
  shorten('asks', 0)
  return {
    isSpaced,
    sections: sections.map((s, i) => {
      const hidden = s.lines.length - (shown[i] ?? 0)
      /** @type {Line[]} */
      const more = hidden > 0 ? [{ text: `+${hidden} more`, tone: 'dim' }] : []
      return { title: s.title, lines: [...s.lines.slice(0, shown[i]).map(joined), ...more, ...(s.foot ?? [])] }
    }),
  }
}

/** A panel that is one calm sentence.
 * @param {string} sentence @param {boolean} [isEngine] @returns {Panel} */
export function notice(sentence, isEngine = false) {
  return { sections: [{ title: 'Engine', lines: [{ text: sentence, tone: 'dim' }] }], short: '', isEngine }
}

/** @param {{ now: number, plan: Source, planName?: string, cursor: Source, asks?: Source, stats?: Source, events: string,
 *   loopMs?: number, stateProblem?: string, agents: readonly SessionAgent[] | undefined,
 *   limits: readonly RateLimit[] | undefined }} input @returns {Panel} */
export function buildPanel(input) {
  const { now } = input
  const today = localDay(now)
  const reg = registry(input.events)
  const agents = agentRows(input.agents ?? [], reg, now)
  const asks = input.stateProblem
    ? { lines: [{ text: clean(`Not known: ${input.stateProblem}.`), tone: /** @type {const} */ ('dim') }], waiting: undefined }
    : askRows(input.cursor, reg, input.loopMs, now, input.asks)
  const usage = usageRow(input.limits, now)
  /** @type {Line[]} */
  const agentLines = agents.running ? agents.rows : [{ text: 'No agents running.', tone: 'dim' }]
  /** @type {Line[]} */
  const agentFoot =
    input.agents === undefined ? [{ text: `This session's agent list is not available.`, tone: 'dim' }] : []
  /** @type {Section[]} */
  const sections = [
    { id: 'usage', title: 'Weekly usage', lines: [usage.line], foot: usage.reset ? [usage.reset] : [] },
    {
      id: 'asks',
      title: asks.waiting ? `Waiting for you (${asks.waiting})` : 'Waiting for you',
      lines: asks.lines,
      foot: asks.foot,
      max: ASK_ROWS,
    },
    {
      id: 'agents',
      title: agents.running ? `Agents (${agents.running})` : 'Agents',
      lines: agentLines,
      foot: agentFoot,
      max: AGENT_ROWS,
    },
    { id: 'goal', title: `Today's goal`, ...planLines(input.plan, today, input.planName, now), max: PLAN_ROWS },
  ]
  const stats = statsSection(input.stats, today, now)
  if (stats) sections.push(stats)
  sections.push(
    { title: '', lines: [{ text: `checked ${localMoment(now)}`, tone: /** @type {const} */ ('dim') }] },
  )
  const short = [
    `${agents.running} agent${agents.running === 1 ? '' : 's'}`,
    asks.waiting === undefined ? 'waiting: not known' : `${asks.waiting} waiting for you`,
    usage.percent === undefined ? 'week: not known' : `week ${usage.percent}%`,
  ].join(' · ')
  return { sections, short: `Engine: ${short} · /engine-panel`, isEngine: true }
}
