// Drives a c2c server from outside, through the CLI, the websocket and the state
// dir only. It was written against the TS server and kept green against both
// until the Zig binary replaced it. C2C_SERVER names the binary to test;
// unset, it is zig/zig-out/bin/c2c.
import { execFile, spawn, type ChildProcess } from 'node:child_process'
import { existsSync } from 'node:fs'
import { appendFile, mkdtemp, readFile, rm, writeFile, mkdir, chmod } from 'node:fs/promises'
import { connect as connectTcp, createServer, type AddressInfo } from 'node:net'
import { dirname, join } from 'node:path'
import { fileURLToPath } from 'node:url'
import { promisify } from 'node:util'

// Compiled to dist/test/conformance, three levels below the checkout.
const PROJECT_ROOT = join(dirname(fileURLToPath(import.meta.url)), '..', '..', '..')

const run = promisify(execFile)

export const SERVER = process.env.C2C_SERVER || join(PROJECT_ROOT, 'zig', 'zig-out', 'bin', 'c2c')
// The bigtop under test, which defaults to the server's.
const BIGTOP = process.env.C2C_BIGTOP || SERVER
const FAKE = join(PROJECT_ROOT, 'dist', 'test', 'conformance', 'fake-claude.js')

export const sleep = (ms: number) => new Promise((r) => setTimeout(r, ms))

export function unavailable(): string | false {
  return existsSync(SERVER) ? false : `no server at ${SERVER}: mise run build first`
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

export async function until<T>(what: string, ms: number, probe: () => T | undefined | Promise<T | undefined>): Promise<T> {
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
  // The bigtop serves only this session's room, from a rooms file, and the
  // host brings the room key.
  reserved?: boolean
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
  #hostArgs: string[] = []
  readonly room = `room${process.pid}x${sessions}`
  readonly roomKey = `key${process.pid}${Date.now().toString(36)}`

  static async start(opts: StartOptions = {}): Promise<Session> {
    const session = new Session()
    await session.#start(opts)
    return session
  }

  async #start({ yolo = false, outbox, claudeArgs = [], bigtop = false, reserved = false, tunnel = false }: StartOptions): Promise<void> {
    if (reserved) bigtop = true
    this.#root = await mkdtemp('/tmp/c2c-')
    const home = join(this.#root, 'home')
    const bin = join(this.#root, 'bin')
    // claude runs in a dotted directory, as in a worktree, which is where a
    // transcript lookup that only replaced slashes went wrong.
    const cwd = join(this.#root, 'work.tree')
    await Promise.all([mkdir(home), mkdir(bin), mkdir(cwd)])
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

    this.#env = {
      ...process.env,
      HOME: home,
      PATH: `${bin}:${process.env.PATH}`,
      FAKE_CLAUDE_LOG: this.#log,
      FAKE_CLAUDE_CTL: this.#ctl,
      C2C_CLOUDFLARED: join(bin, 'cloudflared'),
      // As if c2c were run from inside a Claude Code session, which leaves these.
      CLAUDECODE: '1',
      CLAUDE_CODE_CHILD_SESSION: '1',
      CLAUDE_CODE_SESSION_ID: 'parent-session',
      CLAUDE_CODE_ENTRYPOINT: 'cli',
    }
    this.#port = await freePort()
    const via: string[] = []
    if (bigtop) {
      this.#bigtopPort = await freePort()
      const rooms: string[] = []
      if (reserved) {
        await writeFile(this.roomsFile, JSON.stringify({ [this.room]: this.roomKey }), { mode: 0o600 })
        rooms.push('--rooms', this.roomsFile)
        via.push('--room-key', this.roomKey)
      }
      this.#bigtop = spawn(BIGTOP, ['bigtop', '--port', String(this.#bigtopPort), '--bind', '127.0.0.1', ...rooms], { stdio: 'ignore', env: this.#env })
      await until('the bigtop to listen', 10_000, async () => ((await fetch(this.bigtopHttp('/healthz')).catch(() => null))?.ok ? true : undefined))
      via.push('--bigtop', `ws://127.0.0.1:${this.#bigtopPort}`, '--room', this.room)
    }
    this.#hostArgs = ['host', '--no-attach', '--session', this.name, '--port', String(this.#port),
      '--token', this.token, '--cwd', cwd, ...(yolo ? ['--yolo'] : []),
      ...(outbox ? ['--outbox', outbox] : []), ...(tunnel ? ['--tunnel'] : []), ...via, ...(claudeArgs.length ? ['--', ...claudeArgs] : [])]
    await this.host()
  }

  // Hosts the session again with the same arguments, after a stop, or with
  // claude's arguments swapped for `claudeArgs`.
  async host(claudeArgs?: string[]): Promise<void> {
    const cut = this.#hostArgs.indexOf('--')
    const own = cut === -1 ? this.#hostArgs : this.#hostArgs.slice(0, cut)
    await this.cli(...(claudeArgs === undefined ? this.#hostArgs : [...own, ...(claudeArgs.length ? ['--', ...claudeArgs] : [])]))
    if (this.#bigtop) {
      await until('the room to have its host', 15_000, async () => {
        const status = await this.ctl('status').catch(() => '')
        return /bigtop {3}connected/.test(status) ? true : undefined
      })
    }
  }

  get roomsFile(): string {
    return join(this.#root, 'rooms.json')
  }

  get bigtopPort(): number {
    return this.#bigtopPort
  }

  get #log(): string {
    return join(this.#root, 'claude.log')
  }

  get #ctl(): string {
    return join(this.#root, 'claude.ctl')
  }

  async cli(...args: string[]): Promise<string> {
    const { stdout } = await run(SERVER, args, { env: this.#env, timeout: 30_000 })
    return stdout
  }

  ctl(...args: string[]): Promise<string> {
    return this.cli('ctl', ...args, '--session', this.name)
  }

  // The CLI's exit code and stderr, for a command expected to fail or to be
  // stopped by the timeout.
  async cliFails(args: string[], timeout = 30_000): Promise<{ code: number; stderr: string }> {
    try {
      const { stderr } = await run(SERVER, args, { env: this.#env, timeout })
      return { code: 0, stderr }
    } catch (err: any) {
      return { code: err.code ?? -1, stderr: String(err.stderr ?? '') }
    }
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

  // The parent-session markers each claude found in its environment.
  async markers(): Promise<string[]> {
    return (await this.#entries()).flatMap((e) => (e.started === undefined ? [] : [e.markers ?? '']))
  }

  async meta(): Promise<any> {
    return JSON.parse(await readFile(join(this.#env.HOME!, '.c2c-conv', this.name, 'ringmaster.json'), 'utf8'))
  }

  async snapshot(): Promise<any> {
    return JSON.parse(await readFile(join(this.#env.HOME!, '.c2c-conv', this.name, 'snapshot.json'), 'utf8'))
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

  // An agent joined over MCP, driven over its stdio. With a url, it dials that
  // link instead of the session's own.
  zavatta(name = 'zavatta', url?: string): Agent {
    const where = url ? ['--url', url] : ['--session', this.name]
    const child = spawn(SERVER, ['zavatta', ...where, '--name', name], { env: this.#env, stdio: ['pipe', 'pipe', 'pipe'] })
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

  // A socket that has not hoinked: what a bigtop says before anyone answers.
  static async watch(url: string): Promise<Bozo> {
    return new Bozo(await Bozo.open(url))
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

// The status line a websocket upgrade is answered with.
export function upgradeStatus(url: string): Promise<string> {
  const target = new URL(url)
  return new Promise((resolve, reject) => {
    const socket = connectTcp(Number(target.port), target.hostname, () => {
      socket.write(`GET ${target.pathname}${target.search} HTTP/1.1\r\nHost: ${target.host}\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n`)
    })
    let got = ''
    socket.on('data', (chunk) => {
      got += chunk.toString('latin1')
      const end = got.indexOf('\r\n')
      if (end !== -1) {
        socket.destroy()
        resolve(got.slice(0, end))
      }
    })
    socket.on('error', reject)
  })
}

export class Agent {
  readonly notifications: any[] = []
  stderr = ''
  #child: ChildProcess
  #next = 1
  #waiting = new Map<number, (msg: any) => void>()
  #buffer = ''

  constructor(child: ChildProcess) {
    this.#child = child
    child.stderr?.setEncoding('utf8')
    child.stderr?.on('data', (chunk: string) => {
      this.stderr += chunk
    })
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
