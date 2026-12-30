import { expect, mock, test } from 'claude-code/testing'
import type { On } from 'claude-code'

const PANE = {
  plugin: 'fulcrumaxe',
  component: 'Pane',
  requestId: 'engine-panel',
  props: {
    title: 'Engine',
    isFocused: false,
    bodyColumns: 48,
    placement: 'dock',
    scroll: { offset: 0, bodyRows: 40 },
    view: {},
  },
} as const

const RUN = {
  command: 'engine-panel',
  args: '',
  origin: { kind: 'composer' },
  presentation: { isFullscreen: true, columns: 120 },
} as const

// What stands beneath the plugin: a session in a folder holding `files`, with no agents.
function engine(on: On, files: Record<string, string>) {
  const panes: { id: string; title: string; isShown: boolean; isFocused: boolean; isPlaced: boolean }[] = []
  mock.clock(on, { now: Date.parse('2026-12-30T12:00:00Z') })
  mock.store(on)
  mock.env(on, { HOME: '/home/someone' })
  on('session.repo', () => ({ value: null }))
  on('session.root', () => ({ value: '/work' }))
  on('session.usage', () => ({
    value: { startedAt: 0, context: { percentUsed: 0, tokens: 0, window: 1 }, rateLimits: [] },
  }))
  on('agent.list', () => ({ value: [] }))
  on('fs.exists', (_, e) => ({ value: e.path in files }))
  on('fs.stat', (_, e) => ({
    value: { kind: 'file', size: files[e.path]?.length ?? 0, mtimeMs: 0, isLink: false, version: 1 },
  }))
  on('fs.read', (_, e) => ({ value: files[e.path] ?? '' }))
  on('fs.list', () => ({ value: [] }))
  on('ui.panes', () => ({ value: panes }))
  on('ui.status', () => ({ value: undefined }))
  on('ui.invalidate', () => ({ value: undefined }))
  on('ui.open', (_, e) => {
    panes.push({ id: e.id, title: 'Engine', isShown: true, isFocused: false, isPlaced: true })
    return { value: { isPlaced: true } }
  })
  on('ui.close', () => {
    panes.length = 0
    return { value: undefined }
  })

  return panes
}

test('a folder without the engine gets one calm sentence, on every surface', async ($, on) => {
  engine(on, {})

  await $.command.run(RUN)

  for (const surface of ['terminal', 'desktop', 'vscode', 'mobile'] as const) {
    const ui = await $.ui.mount({ ...PANE, surface })
    expect(await ui.find({ type: 'Text', text: /no fulcrumaxe engine/ })).toBeDefined()
    await ui.unmount()
  }
})

test('the command opens the panel, then closes it', async ($, on) => {
  const panes = engine(on, { '/work/.autonomous-team/project.json': '{"state_dir":"/state"}' })

  await $.command.run(RUN)
  expect(panes.length).toBe(1)

  const ui = await $.ui.mount({ ...PANE, surface: 'terminal' })
  expect(await ui.find({ type: 'Text', text: /No agents running/ })).toBeDefined()
  expect(await ui.find({ type: 'Text', text: /Not known yet/ })).toBeDefined()
  await ui.unmount()

  await $.command.run(RUN)
  expect(panes.length).toBe(0)
})
