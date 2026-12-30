// The types of what register.tsx takes from panel.mjs. The logic stays JavaScript so that
// Node's test runner can import it on every Node version the engine's CI uses.

export type Source =
  | { status: 'ok'; text: string; mtimeMs: number }
  | { status: 'missing' }
  | { status: 'unreadable' }

export type Line = { text: string; tail?: string; tone?: 'dim' | 'warn' }

export type Section = {
  id?: 'usage' | 'asks' | 'agents' | 'goal' | 'stats'
  title: string
  lines: Line[]
  foot?: Line[]
  max?: number
}

export type Panel = {
  sections: Section[]
  short: string
  isEngine: boolean
}

export function fit(
  sections: readonly Section[],
  rows?: number,
  columns?: number,
): { sections: { title: string; lines: Line[] }[]; isSpaced: boolean }

export function jsonObject(source: Source): Record<string, unknown> | undefined

export function localDay(ms: number): string

export function stateDir(at: {
  envDir?: string
  config?: Record<string, unknown>
  home?: string
  isLayout2: boolean
}): { dir: string } | { problem: string }

export function pickPlan(
  entries: readonly { name: string; mtimeMs: number }[],
  today: string,
): string | undefined

export function notice(sentence: string, isEngine?: boolean): Panel

export function buildPanel(input: {
  now: number
  plan: Source
  planName?: string
  cursor: Source
  asks?: Source
  stats?: Source
  events: string
  loopMs?: number
  stateProblem?: string
  agents:
    | readonly {
        id: string
        type: string
        description: string
        status: string
        startTime: number
        name?: string
      }[]
    | undefined
  limits: readonly { kind: string; percentUsed: number; resetsAt?: string }[] | undefined
}): Panel
