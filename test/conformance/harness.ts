// Drives a c2c server from outside, through the CLI, the websocket and the state
// dir only, so the same suite runs against the TS server and the Zig binary.
// C2C_SERVER names the binary to test; unset, it is dist/src/cli.js.
import { execFile, execFileSync, spawn, type ChildProcess } from 'node:child_process'
import { appendFile, mkdtemp, readFile, rm, writeFile, mkdir, chmod } from 'node:fs/promises'
import { createServer, type AddressInfo } from 'node:net'
import { join } from 'node:path'
import { promisify } from 'node:util'

import { PROJECT_ROOT } from '../../src/root.js'

const run = promisify(execFile)

export const SERVER = process.env.C2C_SERVER || null
// The bigtop under test, which defaults to the server's: C2C_BIGTOP (a binary,
// or "ts") lets one half of a pair be checked against the other.
const BIGTOP = process.env.C2C_BIGTOP === 'ts' ? null : process.env.C2C_BIGTOP || SERVER
const CLI = join(PROJECT_ROOT, 'dist', 'src', 'cli.js')
const FAKE = join(PROJECT_ROOT, 'dist', 'test', 'conformance', 'fake-claude.js')

export const sleep = (ms: number) => new Promise((r) => setTimeout(r, ms))

// The TS server needs tmux; a server under test that does not is never skipped.
export function unavailable(): string | false {
  if (SERVER) return false
  try {
    execFileSync('tmux', ['-V'], { stdio: 'ignore' })
    return false
  } catch {
    return 'tmux is not installed, and the TS server needs it'
  }
}

function freePort(): Promise<number> {
  return new Promise((resolve, reject) => {
    const probe = createServer()
    probe.once('error', reject)
    probe.listen(0, '127.0.0.1', () => {
      const { port } = probe.address() as AddressInfo
      probe.close(() => resolve(port))
    })
  })
}

async function until<T>(what: string, ms: number, probe: () => T | undefined | Promise<T | undefined>): Promise<T> {
  const deadline = Date.now() + ms
  for (;;) {
    const found = await probe()
    if (found !== undefined) return found
    if (Date.now() > deadline) throw new Error(`timed out after ${ms}ms waiting for ${what}`)
    await sleep(50)
  }
}

let sessions = 0

export interface StartOptions {
  bigtop?: boolean
  tunnel?: boolean
  yolo?: boolean
  outbox?: 'drain' | 'through'
  claudeArgs?: string[]
}

export class Session {
  readonly name = `c2cconf${process.pid}x${sessions++}`
  readonly token = `t${process.pid}${Date.now().toString(36)}`
  // Unix socket paths are capped near 108 bytes, so the whole tree lives under a
  // short /tmp prefix rather than the (long) per-user TMPDIR.
  #root = ''
  #port = 0
  #env: NodeJS.ProcessEnv = {}
  #bozos: Bozo[] = []
  #agents: Agent[] = []
  #bigtop: ChildProcess | null = null
  #bigtopPort = 0
  readonly room = `room${process.pid}x${sessions}`

  static async start(opts: StartOptions = {}): Promise<Session> {
    const session = new Session()
    await session.#start(opts)
    return session
  }

  async #start({ yolo = false, outbox, claudeArgs = [], bigtop = false, tunnel = false }: StartOptions): Promise<void> {
    this.#root = await mkdtemp('/tmp/c2c-')
    const home = join(this.#root, 'home')
    const bin = join(this.#root, 'bin')
    const tmux = join(this.#root, 'tmux')
    await Promise.all([mkdir(home), mkdir(bin), mkdir(tmux)])
    await writeFile(join(bin, 'claude'), `#!/bin/sh\nexec "${process.execPath}" "${FAKE}" "$@"\n`)
    await chmod(join(bin, 'claude'), 0o755)
    // A cloudflared that announces a quick tunnel named after its own pid, and
    // keeps its arguments visible the way the real one does.
    await writeFile(join(bin, 'cloudflared'), [
      '#!/bin/sh',
      'echo "INF Requesting new quick Tunnel on trycloudflare.com..." >&2',
      'sleep 0.3',
      'echo "INF |  https://fake-$$.trycloudflare.com  |" >&2',
      "trap 'exit 0' TERM",
      'while :; do sleep 0.2; done',
      '',
    ].join('\n'))
    await chmod(join(bin, 'cloudflared'), 0o755)
    await writeFile(this.#ctl, '')

    // A tmux server of its own: a session created on an already-running server
    // inherits that server's PATH and would start the real claude.
    this.#env = {
      ...process.env,
      HOME: home,
      PATH: `${bin}:${process.env.PATH}`,
      TMUX_TMPDIR: tmux,
      TMUX: '',
      FAKE_CLAUDE_LOG: this.#log,
      FAKE_CLAUDE_CTL: this.#ctl,
      C2C_CLOUDFLARED: join(bin, 'cloudflared'),
    }
    this.#port = await freePort()
    const via: string[] = []
    if (bigtop) {
      this.#bigtopPort = await freePort()
      const [cmd, argv] = BIGTOP ? [BIGTOP, ['bigtop']] : [process.execPath, [join(PROJECT_ROOT, 'dist', 'bigtop', 'server.js')]]
      this.#bigtop = spawn(cmd, [...argv, '--port', String(this.#bigtopPort), '--bind', '127.0.0.1'], { stdio: 'ignore', env: this.#env })
      await until('the bigtop to listen', 10_000, async () => ((await fetch(this.bigtopHttp('/healthz')).catch(() => null))?.ok ? true : undefined))
      via.push('--bigtop', `ws://127.0.0.1:${this.#bigtopPort}`, '--room', this.room)
    }
    await this.cli('host', '--no-attach', '--session', this.name, '--port', String(this.#port),
      '--token', this.token, '--cwd', this.#root, ...(yolo ? ['--yolo'] : []),
      ...(outbox ? ['--outbox', outbox] : []), ...(tunnel ? ['--tunnel'] : []), ...via, ...(claudeArgs.length ? ['--', ...claudeArgs] : []))
    if (bigtop) {
      await until('the room to be claimed', 15_000, async () => {
        const health: any = await (await fetch(this.bigtopHttp("/healthz"))).json()
        return health.rooms > 0 ? true : undefined
      })
    }
  }

  get #log(): string {
    return join(this.#root, 'claude.log')
  }

  get #ctl(): string {
    return join(this.#root, 'claude.ctl')
  }

  async cli(...args: string[]): Promise<string> {
    const [cmd, argv] = SERVER ? [SERVER, args] : [process.execPath, [CLI, ...args]]
    const { stdout } = await run(cmd, argv, { env: this.#env, timeout: 30_000 })
    return stdout
  }

  ctl(...args: string[]): Promise<string> {
    return this.cli('ctl', ...args, '--session', this.name)
  }

  bigtopHttp(path: string): string {
    return `http://127.0.0.1:${this.#bigtopPort}${path}`
  }

  // A bozo's way in through the bigtop rather than the local port.
  bigtopUrl(token = this.token, room = this.room): string {
    return `ws://127.0.0.1:${this.#bigtopPort}/bozo?room=${encodeURIComponent(room)}&t=${encodeURIComponent(token)}`
  }

  uplinkUrl(token: string, room = this.room): string {
    return `ws://127.0.0.1:${this.#bigtopPort}/uplink?room=${encodeURIComponent(room)}&t=${encodeURIComponent(token)}`
  }

  http(path: string): string {
    return `http://127.0.0.1:${this.#port}${path}`
  }

  url(token = this.token): string {
    return `ws://127.0.0.1:${this.#port}/?t=${encodeURIComponent(token)}`
  }

  async whitefaceToken(): Promise<string> {
    const meta = JSON.parse(await readFile(join(this.#env.HOME!, '.c2c-conv', this.name, 'ringmaster.json'), 'utf8'))
    return new URL(meta.whitefaceUrl).searchParams.get('w')!
  }

  async bozo(name: string, whiteface?: string): Promise<Bozo> {
    const bozo = await Bozo.connect(this.url(), name, whiteface)
    this.#bozos.push(bozo)
    return bozo
  }

  // Tells the fake claude to change what it draws.
  async fake(command: string): Promise<void> {
    await appendFile(this.#ctl, command + '\n')
    await sleep(150)
  }

  async #entries(): Promise<Record<string, string>[]> {
    try {
      return (await readFile(this.#log, 'utf8')).split('\n').filter(Boolean).map((l) => JSON.parse(l))
    } catch {
      return []
    }
  }

  // What claude was sent: submitted lines and dialog answers.
  async log(): Promise<Record<string, string>[]> {
    return (await this.#entries()).filter((e) => e.started === undefined)
  }

  // The argument list of every claude the server started, in order.
  async starts(): Promise<string[]> {
    return (await this.#entries()).flatMap((e) => (e.started === undefined ? [] : [e.started]))
  }

  async meta(): Promise<any> {
    return JSON.parse(await readFile(join(this.#env.HOME!, '.c2c-conv', this.name, 'ringmaster.json'), 'utf8'))
  }

  get home(): string {
    return this.#env.HOME!
  }

  async submitted(): Promise<string[]> {
    return (await this.#entries()).flatMap((e) => (e.submitted === undefined ? [] : [e.submitted]))
  }

  waitSubmitted(text: string, ms = 10_000): Promise<string[]> {
    return until(`claude to receive ${JSON.stringify(text)}`, ms, async () => {
      const all = await this.submitted()
      return all.includes(text) ? all : undefined
    })
  }

  // An agent joined over MCP, driven over its stdio.
  zavatta(name = 'zavatta'): Agent {
    const [cmd, argv] = SERVER ? [SERVER, ['zavatta']] : [process.execPath, [CLI, 'zavatta']]
    const child = spawn(cmd, [...argv, '--session', this.name, '--name', name], { env: this.#env, stdio: ['pipe', 'pipe', 'ignore'] })
    const agent = new Agent(child)
    this.#agents.push(agent)
    return agent
  }

  async stop(): Promise<void> {
    for (const agent of this.#agents) agent.close()
    for (const bozo of this.#bozos) bozo.close()
    try {
      await this.cli('stop', '--session', this.name)
    } catch {}
    this.#bigtop?.kill()
    if (!SERVER) {
      try {
        await run('tmux', ['-L', 'c2c', 'kill-server'], { env: this.#env })
      } catch {}
    }
    await rm(this.#root, { recursive: true, force: true })
  }
}

export class Bozo {
  readonly messages: any[] = []
  readonly closed: Promise<{ code: number }>
  #socket: WebSocket

  private constructor(socket: WebSocket) {
    this.#socket = socket
    socket.binaryType = 'arraybuffer'
    socket.addEventListener('message', (event) => {
      if (typeof event.data === 'string') this.messages.push(JSON.parse(event.data))
    })
    this.closed = new Promise((resolve) => socket.addEventListener('close', (e) => resolve({ code: e.code })))
  }

  static open(url: string): Promise<WebSocket> {
    return new Promise((resolve, reject) => {
      const socket = new WebSocket(url)
      socket.addEventListener('open', () => resolve(socket), { once: true })
      socket.addEventListener('error', () => reject(new Error('websocket refused')), { once: true })
    })
  }

  static async connect(url: string, name: string, whiteface?: string): Promise<Bozo> {
    const bozo = new Bozo(await Bozo.open(url))
    bozo.send({ type: 'hoink', name, ...(whiteface ? { whiteface } : {}) })
    await bozo.waitFor((m) => m.type === 'hoink')
    return bozo
  }

  send(message: unknown): void {
    this.#socket.send(typeof message === 'string' ? message : JSON.stringify(message))
  }

  mark(): number {
    return this.messages.length
  }

  waitFor(match: (m: any) => boolean, { since = 0, ms = 10_000 }: { since?: number; ms?: number } = {}): Promise<any> {
    return until('a matching message', ms, () => this.messages.slice(since).find(match))
  }

  // The pane at a prompt, from the hoink or any state change after it.
  async ready(ms = 15_000): Promise<void> {
    await this.waitFor((m) => (m.type === 'hoink' || m.type === 'state') && m.state === 'prompt', { ms })
  }

  close(): void {
    this.#socket.close()
  }
}

export class Agent {
  readonly notifications: any[] = []
  #child: ChildProcess
  #next = 1
  #waiting = new Map<number, (msg: any) => void>()
  #buffer = ''

  constructor(child: ChildProcess) {
    this.#child = child
    child.stdout!.setEncoding('utf8')
    child.stdout!.on('data', (chunk: string) => {
      this.#buffer += chunk
      let nl: number
      while ((nl = this.#buffer.indexOf('\n')) !== -1) {
        const line = this.#buffer.slice(0, nl)
        this.#buffer = this.#buffer.slice(nl + 1)
        if (!line.trim()) continue
        const msg = JSON.parse(line)
        if (msg.id !== undefined && this.#waiting.has(msg.id)) {
          this.#waiting.get(msg.id)!(msg)
          this.#waiting.delete(msg.id)
        } else if (msg.method) this.notifications.push(msg)
      }
    })
  }

  request(method: string, params: unknown = {}, ms = 20_000): Promise<any> {
    const id = this.#next++
    return new Promise((resolve, reject) => {
      const timer = setTimeout(() => reject(new Error(`no answer to ${method}`)), ms)
      this.#waiting.set(id, (msg) => {
        clearTimeout(timer)
        resolve(msg)
      })
      this.#child.stdin!.write(JSON.stringify({ jsonrpc: '2.0', id, method, params }) + '\n')
    })
  }

  async initialize(): Promise<any> {
    const reply = await this.request('initialize', { protocolVersion: '2025-06-18', capabilities: {}, clientInfo: { name: 'conformance', version: '1' } })
    this.#child.stdin!.write(JSON.stringify({ jsonrpc: '2.0', method: 'notifications/initialized' }) + '\n')
    return reply.result
  }

  // A tool's text, or the error it failed with.
  async tool(name: string, args: Record<string, unknown> = {}): Promise<string> {
    const reply = await this.request('tools/call', { name, arguments: args })
    if (reply.error) throw new Error(reply.error.message)
    return reply.result.content[0].text
  }

  close(): void {
    this.#child.kill()
  }
}
