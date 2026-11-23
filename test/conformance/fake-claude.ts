// Stands in for claude in the conformance suite: draws the input box, dialog and
// busy footer the screen reader keys on, records every submitted line, and takes
// orders from a control file so a test can put a draft or a dialog on screen.
import { appendFileSync, mkdirSync, readFileSync, statSync, writeFileSync } from 'node:fs'
import { homedir } from 'node:os'
import { join } from 'node:path'

type State = 'prompt' | 'busy' | 'dialog'

const LOG = process.env.FAKE_CLAUDE_LOG ?? ''
const CTL = process.env.FAKE_CLAUDE_CTL ?? ''
const BUSY_MS = Number(process.env.FAKE_CLAUDE_BUSY_MS ?? 300)

let state: State = 'prompt'
let draft = ''
let suggestion = ''
let reply = 'fake claude ready'
let ctlRead = 0

// Claude Code's own bookkeeping, which the transcript tail reads: a descriptor
// per live pid naming the session, and the session's JSONL.
const resumed = process.argv.indexOf('--resume')
let SESSION_ID = resumed !== -1 ? process.argv[resumed + 1] : `fake-${process.pid}-${Date.now()}`
let TRANSCRIPT = ''
// Enters to ignore, as when one lands while claude is not reading input.
let deaf = 0

// /clear: same pid, same descriptor, a new session id written into it.
function newSession(id: string): void {
  SESSION_ID = id
  TRANSCRIPT = join(homedir(), '.claude', 'projects', process.cwd().replace(/[^A-Za-z0-9-]/g, '-'), `${SESSION_ID}.jsonl`)
  mkdirSync(join(homedir(), '.claude', 'sessions'), { recursive: true })
  mkdirSync(join(TRANSCRIPT, '..'), { recursive: true })
  writeFileSync(join(homedir(), '.claude', 'sessions', `${process.pid}.json`), JSON.stringify({ sessionId: SESSION_ID, cwd: process.cwd() }))
}
newSession(SESSION_ID)

function transcribe(record: Record<string, unknown>): void {
  appendFileSync(TRANSCRIPT, JSON.stringify({ ...record, timestamp: new Date().toISOString() }) + '\n')
}

function record(entry: Record<string, string>): void {
  if (LOG) appendFileSync(LOG, JSON.stringify(entry) + '\n')
}

// Claude Code anchors the input box, or a dialog in its place, to the bottom rows
// of the pane, with the transcript above it.
function render(): void {
  const rule = '─'.repeat(Math.max(20, Math.min(process.stdout.columns || 80, 200)))
  const top = [`● ${reply}`, '', state === 'busy' ? '✻ Working...' : '']
  const bottom =
    state === 'dialog'
      ? ['  Select model', '', '    1. Default', '  ❯ 2. Opus', '', '  Enter to confirm · Esc to cancel']
      : [
          rule,
          `❯ ${draft}${draft === '' && suggestion ? `\x1b[2m${suggestion}\x1b[0m` : ''}`,
          rule,
          state === 'busy' ? '  esc to interrupt' : '  ⏵⏵ auto mode on',
        ]
  const gap = Math.max(0, (process.stdout.rows || 24) - top.length - bottom.length)
  process.stdout.write('\x1b[H\x1b[2J' + [...top, ...Array(gap).fill(''), ...bottom].join('\r\n'))
}

function submit(): void {
  const text = draft
  draft = ''
  if (text === '') return
  record({ submitted: text })
  transcribe({ type: 'user', message: { content: text } })
  if (text === '/dialog') {
    state = 'dialog'
    return
  }
  state = 'busy'
  setTimeout(() => {
    reply = `got: ${text}`
    transcribe({ type: 'assistant', message: { content: [{ type: 'text', text: reply }, { type: 'tool_use', name: 'Read' }] } })
    state = 'prompt'
    render()
  }, BUSY_MS)
}

function input(chunk: string): void {
  for (let i = 0; i < chunk.length; i++) {
    const ch = chunk[i]
    if (ch === '\x1b') {
      if (chunk[i + 1] === '[' || chunk[i + 1] === 'O') {
        i += 2
        continue
      }
      if (state === 'dialog') {
        record({ dialog: 'esc' })
        state = 'prompt'
      }
    } else if (ch === '\r') {
      if (state === 'dialog') {
        record({ dialog: 'enter' })
        state = 'prompt'
      } else if (deaf > 0) deaf--
      else submit()
    } else if (ch === '\x15') draft = ''
    else if (ch === '\x7f') draft = draft.slice(0, -1)
    else if (ch >= ' ') draft += ch
  }
  render()
}

function control(line: string): void {
  const [cmd, ...rest] = line.split(' ')
  const arg = rest.join(' ')
  if (cmd === 'draft') draft = arg
  else if (cmd === 'clear') draft = ''
  else if (cmd === 'suggest') suggestion = arg
  else if (cmd === 'dialog' || cmd === 'prompt' || cmd === 'busy') state = cmd
  else if (cmd === 'exit') process.exit(0)
  else if (cmd === 'deaf') deaf = Number(arg)
  else if (cmd === 'newsession') newSession(`fake-${process.pid}-${Date.now()}-new`)
  else if (cmd === 'alt') process.stdout.write('\x1b[?1049h')
  else if (cmd === 'noalt') process.stdout.write('\x1b[?1049l')
  else if (cmd === 'spam') {
    for (let i = 1; i <= Number(arg); i++) process.stdout.write(`spam line ${i}\r\n`)
  }
  render()
}

function pollControl(): void {
  if (!CTL) return
  try {
    if (statSync(CTL).size <= ctlRead) return
    const text = readFileSync(CTL, 'utf8')
    const fresh = text.slice(ctlRead)
    const end = fresh.lastIndexOf('\n')
    if (end === -1) return
    ctlRead += Buffer.byteLength(fresh.slice(0, end + 1))
    for (const line of fresh.slice(0, end).split('\n')) if (line) control(line)
  } catch {}
}

const MARKERS = ['CLAUDECODE', 'CLAUDE_CODE_CHILD_SESSION', 'CLAUDE_CODE_SESSION_ID', 'CLAUDE_CODE_ENTRYPOINT']
record({ started: process.argv.slice(2).join(' '), markers: MARKERS.filter((name) => process.env[name] !== undefined).join(',') })
process.stdin.setRawMode?.(true)
process.stdin.setEncoding('utf8')
process.stdin.on('data', input)
process.stdout.on('resize', render)
setInterval(pollControl, 50)
render()
