// The engine panel: a read-only view of what the engine is doing, beside the chat.
// It reads the engine's own files and the session's own values, starts no process, makes no
// network call, and writes nothing to the project or the engine's state. See docs/engine-panel.md.
import type { EngineInterface, Register } from 'claude-code'

import { buildPanel, fit, jsonObject, localDay, notice, pickPlan, stateDir } from './panel.mjs'
import type { Panel, Source } from './panel.mjs'

const PANE = 'engine-panel'
const EVERY_MS = 15000
const SMALL = 256 * 1024
const TAIL = 128 * 1024

// A file that is a link is not followed: it could name anything on the machine.
async function readFile($: EngineInterface, path: string, tail?: number): Promise<Source> {
  try {
    if (!(await $.fs.exists(path))) return { status: 'missing' }
    const stat = await $.fs.stat(path)
    if (stat.kind !== 'file' || stat.isLink) return { status: 'unreadable' }
    let text: string
    if (tail !== undefined && stat.size > tail) {
      text = await $.fs.read(path, { offset: stat.size - tail, length: tail })
    } else if (stat.size <= SMALL || tail !== undefined) {
      text = await $.fs.read(path)
    } else {
      return { status: 'unreadable' }
    }
    return { status: 'ok', text, mtimeMs: stat.mtimeMs }
  } catch {
    return { status: 'unreadable' }
  }
}

async function exists($: EngineInterface, path: string): Promise<boolean> {
  return $.fs.exists(path).catch(() => false)
}

// The project the session is in: its repository's root when the engine is there, else where
// it started.
async function projectRoot($: EngineInterface): Promise<string> {
  const repo = await $.session.repo().catch(() => null)
  if (repo && (await exists($, `${repo.root}/.autonomous-team/project.json`))) return repo.root
  return $.session.root()
}

async function gather($: EngineInterface, root: string): Promise<Panel> {
  const team = `${root}/.autonomous-team`
  if (!(await exists($, `${team}/project.json`))) {
    return notice('This folder has no fulcrumaxe engine set up, so there is nothing to show.')
  }
  const now = await $.clock.now()
  const config = jsonObject(await readFile($, `${team}/project.json`))
  const isLayout2 = await exists($, `${root}/.fulcrumaxe/engine`)

  const listed = await $.fs.list(team).catch(() => [])
  const planName = pickPlan(listed.filter(e => e.kind === 'file' && !e.isLink), localDay(now))
  const plan: Source = planName ? await readFile($, `${team}/${planName}`) : { status: 'missing' }
  const loopMs = await $.fs.stat(`${team}/loop-metrics.jsonl`).then(
    s => (s.size > 0 ? s.mtimeMs : undefined),
    () => undefined,
  )

  const where = config
    ? stateDir({
        envDir: await $.env.get('AUTONOMOUS_TEAM_STATE_DIR'),
        config,
        home: await $.env.get('HOME'),
        isLayout2,
      })
    : { problem: 'project.json cannot be read right now' }
  let stateProblem = 'problem' in where ? where.problem : undefined
  let cursor: Source = { status: 'missing' }
  let asks: Source = { status: 'missing' }
  let stats: Source = { status: 'missing' }
  let events = ''
  if ('dir' in where) {
    // In a project install a state folder is one project's: never show another's records.
    const owner = isLayout2 ? await readFile($, `${where.dir}/owner-project`) : undefined
    const owned = owner?.status === 'ok' ? owner.text.split('\n')[0]?.trim() : ''
    // The engine records the checkout's real path, so a link on the way there is no mismatch.
    const real = await $.fs.stat(root, { resolve: true }).then(
      s => s.realPath,
      () => undefined,
    )
    if (owned && owned !== root && owned !== real) {
      stateProblem = 'the state folder is recorded as another project’s'
    } else {
      cursor = await readFile($, `${where.dir}/engine-team-log-cursor.json`)
      asks = await readFile($, `${where.dir}/engine-asks.json`)
      stats = await readFile($, `${where.dir}/panel-stats.json`)
      const log = await readFile($, `${where.dir}/engine-events.jsonl`, TAIL)
      events = log.status === 'ok' ? log.text : ''
    }
  }

  const agents = await $.agent.list().catch(() => undefined)
  const limits = await $.session.usage().then(
    u => u.rateLimits,
    () => undefined,
  )
  return buildPanel({ now, plan, planName, cursor, asks, stats, events, loopMs, stateProblem, agents, limits })
}

// One session, one panel: these start over when the module is loaded again.
let panel: Panel = notice('Reading…')
let root = ''
let isHidden = false
let isBusy = false

async function isDrawn($: EngineInterface): Promise<boolean> {
  const panes = await $.ui.panes().catch(() => [])
  return panes.some(p => p.id === PANE && p.isPlaced)
}

// Reads again, redraws, and keeps the one short line only while the pane is not drawn.
async function refresh($: EngineInterface): Promise<void> {
  if (isBusy) return
  isBusy = true
  try {
    panel = await gather($, root)
  } catch {
    panel = notice('The panel could not read the project just now. Trying again shortly.')
  } finally {
    isBusy = false
  }
  $.ui.invalidate('ui.render')
  const isQuiet = !panel.isEngine || isHidden || (await isDrawn($))
  $.ui.status(isQuiet ? undefined : panel.short)
}

// The timer and the events: nothing is read while the panel is closed, or in a folder
// without the engine, unless the pane is up.
async function tick($: EngineInterface): Promise<void> {
  if ((panel.isEngine && !isHidden) || (await isDrawn($))) await refresh($)
}

// The person's choice to close the panel is kept per project, in the plugin's own store.
async function setHidden($: EngineInterface, value: boolean): Promise<void> {
  isHidden = value
  const key = `hidden:${root}`
  await (value ? $.store.set(key, true) : $.store.delete(key)).catch(() => undefined)
}

export const register: Register = on => {
  on('session.start', async ($, e, next) => {
    // First, so that nothing here can keep the event from later modules.
    const started = await next(e)
    try {
      await $.command.register({
        name: PANE,
        description: 'Open or close the engine panel: goal, agents, what waits for you, weekly usage',
        immediate: true,
      })
    } catch {
      // The name is taken or refused: the panel still opens by itself.
    }
    if (!e.isInteractive) return started

    root = await projectRoot($)
    isHidden = (await $.store.get(`hidden:${root}`).catch(() => undefined)) === true
    if (await exists($, `${root}/.autonomous-team/project.json`)) {
      // Unasked, so it waits undrawn on a narrow terminal and the short line stands in.
      if (!isHidden) await $.ui.open({ id: PANE, title: 'Engine' })
      await refresh($)
    }
    $.clock.every(EVERY_MS, () => void tick($))

    return started
  })

  on('command.run', { command: PANE }, async $ => {
    if (await isDrawn($)) {
      await $.ui.close({ id: PANE })
      await setHidden($, true)
      $.ui.status(undefined)
      return { text: 'Engine panel closed. Run /engine-panel to open it again.' }
    }
    root = await projectRoot($)
    await setHidden($, false)
    await $.ui.open({ id: PANE, title: 'Engine' })
    await refresh($)
    return { text: 'Engine panel opened.' }
  })

  on('ui.close', { id: PANE }, async ($, e, next) => {
    const closed = await next(e)
    if (e.origin.kind === 'person') await setHidden($, true)
    return closed
  })

  on('agent.spawn', async ($, e, next) => {
    const spawned = await next(e)
    void tick($)
    return spawned
  })

  on('turn.complete', async ($, e, next) => {
    const done = await next(e)
    void tick($)
    return done
  })

  on('session.measure', async ($, e, next) => {
    const measured = await next(e)
    if (e.changed.includes('rateLimits')) void tick($)
    return measured
  })

  on('ui.render', { component: 'Pane', requestId: PANE }, ($, e) => {
    const { Box, Text } = $.ui.resolve(e)
    const view = fit(panel.sections, e.props.scroll.bodyRows, e.props.bodyColumns)

    return (
      <Box flexDirection="column">
        {view.sections.map((section, i) => (
          <Box flexDirection="column" marginTop={view.isSpaced && i > 0 ? 1 : 0}>
            {section.title !== '' && <Text bold>{section.title}</Text>}
            {section.lines.map(line => (
              <Text
                dimColor={line.tone === 'dim'}
                color={line.tone === 'warn' ? 'warning' : undefined}
                wrap="truncate-end"
              >
                {line.text}
              </Text>
            ))}
          </Box>
        ))}
      </Box>
    )
  })
}
