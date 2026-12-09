// The server's contract as a bozo, the host's CLI and claude see it, with
// nothing imported from the implementation: it drives the binary through the
// CLI, the websocket and the state dir. It was written against the TS server
// and passed against both before the Zig binary replaced it.
import { test } from 'node:test'
import assert from 'node:assert/strict'

import { chmod, writeFile } from 'node:fs/promises'
import { join } from 'node:path'

import { Bozo, Session, sleep, unavailable, until, upgradeStatus, type StartOptions } from './conformance/harness.js'

const skip = unavailable()

// A waiting message carries its reason on its outbox entry.
function held(bozo: Bozo, text: string, reason: string): Promise<unknown> {
  return bozo.waitFor(
    (m) => m.type === 'outbox' && m.entries.some((e: any) => e.text === text && e.reason === reason),
    { ms: 25_000 },
  )
}

function scenario(name: string, opts: StartOptions, body: (s: Session) => Promise<void>): void {
  test(name, { skip, timeout: 60_000 }, async () => {
    const session = await Session.start(opts)
    try {
      await body(session)
    } finally {
      await session.stop()
    }
  })
}

scenario('a bozo with the token is greeted with the pane at a prompt', {}, async (s) => {
  const alice = await s.bozo('alice')
  await alice.ready()
  const hoink = await alice.waitFor((m) => m.type === 'hoink')
  assert.equal(hoink.mode, 'gallery')
  assert.equal(hoink.whiteface, false)
  assert.ok(hoink.cols > 0 && hoink.rows > 0)
})

scenario('a wrong token is refused before the websocket opens', {}, async (s) => {
  await assert.rejects(Bozo.open(s.url('not-the-token')))
})

scenario('in the gallery a message waits for the host, then lands once', {}, async (s) => {
  const alice = await s.bozo('alice')
  await alice.ready()
  alice.send({ type: 'submit', text: 'please review' })
  const pending = await alice.waitFor((m) => m.type === 'pending')
  await sleep(500)
  assert.deepEqual(await s.submitted(), [], 'nothing reaches claude before approval')

  await s.ctl('approve', String(pending.id))
  assert.deepEqual(await s.waitSubmitted('please review'), ['please review'])
})

scenario('a denied message never reaches claude', {}, async (s) => {
  const alice = await s.bozo('alice')
  await alice.ready()
  alice.send({ type: 'submit', text: 'rm -rf everything' })
  const pending = await alice.waitFor((m) => m.type === 'pending')
  await s.ctl('deny', String(pending.id))
  await sleep(1000)
  assert.deepEqual(await s.submitted(), [])
})

scenario('bozo text is typed literally, never as a key name', { yolo: true }, async (s) => {
  const alice = await s.bozo('alice')
  await alice.ready()
  alice.send({ type: 'submit', text: 'C-u' })
  assert.deepEqual(await s.waitSubmitted('C-u'), ['C-u'])
})

scenario('a message waits out a dialog instead of answering it', { yolo: true }, async (s) => {
  const alice = await s.bozo('alice')
  await alice.ready()
  await s.fake('dialog')
  alice.send({ type: 'submit', text: 'after the dialog' })
  await held(alice, 'after the dialog', 'dialog')
  assert.deepEqual(await s.log(), [], 'its Enter must not confirm the dialog')

  await s.fake('prompt')
  assert.deepEqual(await s.waitSubmitted('after the dialog'), ['after the dialog'])
})

scenario('a message never types over the host draft', { yolo: true }, async (s) => {
  const alice = await s.bozo('alice')
  await alice.ready()
  await s.fake('draft half written')
  alice.send({ type: 'submit', text: 'ship it' })
  await held(alice, 'ship it', 'draft')

  await s.fake('clear')
  assert.deepEqual(await s.waitSubmitted('ship it'), ['ship it'], 'not spliced into the draft')
})

scenario('a dim suggestion in the empty box is not a draft', { yolo: true }, async (s) => {
  const alice = await s.bozo('alice')
  await alice.ready()
  await s.fake('suggest tidy up the stale paths')
  alice.send({ type: 'submit', text: 'do the thing' })
  assert.deepEqual(await s.waitSubmitted('do the thing'), ['do the thing'])
})

scenario('keys are refused in the gallery, and the whiteface answers dialogs', {}, async (s) => {
  const alice = await s.bozo('alice')
  await alice.ready()
  await s.fake('dialog')
  alice.send({ type: 'key', key: 'Enter' })
  await alice.waitFor((m) => m.type === 'key:refused')
  await sleep(300)
  assert.deepEqual(await s.log(), [])

  const host = await s.bozo('host', await s.whitefaceToken())
  assert.equal((await host.waitFor((m) => m.type === 'hoink')).whiteface, true)
  host.send({ type: 'key', key: 'Enter' })
  await sleep(800)
  assert.deepEqual(await s.log(), [{ dialog: 'enter' }])
})

scenario('the f2f lane reaches the other clowns and never claude', { yolo: true }, async (s) => {
  const alice = await s.bozo('alice')
  const bob = await s.bozo('bob')
  await alice.ready()
  alice.send({ type: 'f2f', text: 'between us', nonce: 'n1' })
  const line = await bob.waitFor((m) => m.type === 'f2f')
  assert.equal(line.msg.text, 'between us')
  await sleep(500)
  assert.deepEqual(await s.log(), [])
})

scenario('a frame past the cap closes the socket', {}, async (s) => {
  const alice = await s.bozo('alice')
  alice.send('x'.repeat(2 * 1024 * 1024))
  const { code } = await Promise.race([alice.closed, sleep(5000).then(() => ({ code: -1 }))])
  assert.notEqual(code, -1, 'the socket stayed open')
})

scenario('after stop the link is dead', {}, async (s) => {
  const alice = await s.bozo('alice')
  await alice.ready()
  await s.cli('stop', '--session', s.name)
  await Promise.race([alice.closed, sleep(5000)])
  await assert.rejects(Bozo.open(s.url()))
})

scenario('a bozo is seeded with the screen, and refresh sends it again', {}, async (s) => {
  const alice = await s.bozo('alice')
  await alice.ready()
  const seed = await alice.waitFor((m) => m.type === 'screen')
  assert.match(seed.data, /❯/)
  assert.match(seed.data, /auto mode on/)
  assert.ok(Number.isInteger(seed.cursor.x) && Number.isInteger(seed.cursor.y))

  const since = alice.mark()
  alice.send({ type: 'refresh' })
  const again = await alice.waitFor((m) => m.type === 'screen', { since })
  assert.match(again.data, /auto mode on/)
})

scenario('the roster lists everyone and drops whoever leaves', {}, async (s) => {
  const alice = await s.bozo('alice')
  const bob = await s.bozo('bob')
  const both = await alice.waitFor((m) => m.type === 'roster' && m.bozos.length === 2)
  assert.deepEqual(both.bozos.map((b: any) => b.name).sort(), ['alice', 'bob'])
  assert.equal(both.mode, 'gallery')
  for (const b of both.bozos) {
    assert.equal(b.mode, 'gallery')
    assert.equal(b.trusted, false)
    assert.equal(b.whiteface, false)
    assert.equal(typeof b.since, 'number')
  }
  const since = alice.mark()
  bob.close()
  const one = await alice.waitFor((m) => m.type === 'roster' && m.bozos.length === 1, { since })
  assert.equal(one.bozos[0].name, 'alice')
})

scenario('a rename is cleaned, confirmed and reaches the roster', {}, async (s) => {
  const alice = await s.bozo('alice')
  const since = alice.mark()
  alice.send({ type: 'name', name: 'carol<script>!' })
  assert.equal((await alice.waitFor((m) => m.type === 'named', { since })).name, 'carolscript')
  await alice.waitFor((m) => m.type === 'roster' && m.bozos.some((b: any) => b.name === 'carolscript'), { since })
})

scenario('typing reaches the others and not the typist', {}, async (s) => {
  const alice = await s.bozo('alice')
  const bob = await s.bozo('bob')
  alice.send({ type: 'typing' })
  const typing = await bob.waitFor((m) => m.type === 'typing')
  assert.equal(typing.name, 'alice')
  await sleep(300)
  assert.equal(alice.messages.some((m) => m.type === 'typing'), false)
})

scenario('host commands from a bozo are refused at the server', {}, async (s) => {
  const alice = await s.bozo('alice')
  alice.send({ type: 'submit', text: 'let me in' })
  await alice.waitFor((m) => m.type === 'pending')
  alice.send({ type: 'approve-all' })
  const reply = await alice.waitFor((m) => m.type === 'control')
  assert.equal(reply.ok, false)
  await sleep(500)
  assert.deepEqual(await s.submitted(), [])
})

scenario('the client is served, never cached, and nothing outside it', {}, async (s) => {
  const page = await fetch(s.http('/'))
  assert.equal(page.status, 200)
  assert.match(page.headers.get('content-type') ?? '', /text\/html/)
  assert.match(page.headers.get('cache-control') ?? '', /no-store/)
  const html = await page.text()
  const script = html.match(/src="\/?(assets\/[^"]+\.js)"/)?.[1]
  assert.ok(script, 'the page names its bundle')
  const js = await fetch(s.http(`/${script}`))
  assert.equal(js.status, 200)
  assert.match(js.headers.get('content-type') ?? '', /javascript/)
  await js.arrayBuffer()
  assert.equal((await fetch(s.http('/nope.js'))).status, 404)
  assert.equal((await fetch(s.http('/%2e%2e/package.json'))).status, 404)
})

scenario('the transcript reaches bozos live, and late joiners get its history', { yolo: true }, async (s) => {
  const alice = await s.bozo('alice')
  await alice.ready()
  alice.send({ type: 'submit', text: 'first question' })
  const user = await alice.waitFor((m) => m.type === 'transcript' && m.entry.role === 'user', { ms: 15_000 })
  assert.equal(user.entry.text, 'first question')
  const reply = await alice.waitFor((m) => m.type === 'transcript' && m.entry.role === 'assistant', { ms: 15_000 })
  assert.equal(reply.entry.text, 'got: first question')
  assert.deepEqual(reply.entry.tools, ['Read'])

  const bob = await s.bozo('bob')
  const history = await bob.waitFor((m) => m.type === 'transcript:history')
  assert.deepEqual(history.entries.map((e: any) => e.role), ['user', 'assistant'])
})

scenario('scrollback reaches past the visible pane', {}, async (s) => {
  const alice = await s.bozo('alice')
  await alice.ready()
  await s.fake('spam 200')
  await sleep(300)
  alice.send({ type: 'scrollback', lines: 500 })
  const back = await alice.waitFor((m) => m.type === 'scrollback')
  assert.match(back.data, /spam line 1\b/)
  assert.ok(back.lines > back.rows, 'more lines than the pane holds')
  assert.ok(back.cols > 0 && back.rows > 0)
  assert.ok(back.history > 0, 'it says how much is above the fold')
  assert.equal(back.alternate, false)
})

// claude draws full screen, where nothing is kept above the pane: a receiver
// has to be told, not handed the screen as if it were the history.
scenario('scrollback says when a full-screen pane kept no history', {}, async (s) => {
  const alice = await s.bozo('alice')
  await alice.ready()
  await s.fake('alt')
  await s.fake('spam 100')
  const since = alice.mark()
  alice.send({ type: 'scrollback', lines: 500 })
  const back = await alice.waitFor((m) => m.type === 'scrollback', { since })
  assert.equal(back.alternate, true)
  assert.equal(back.history, 0)

  const agent = s.zavatta()
  await agent.initialize()
  assert.match(await agent.tool('c2c_scrollback', { lines: 100 }), /^\(a full-screen pane keeps no history/)
  await s.fake('noalt')
  await s.fake('spam 100')
  assert.doesNotMatch(await agent.tool('c2c_scrollback', { lines: 100 }), /full-screen/)
})

scenario('rotate puts everyone out and only the new link works', {}, async (s) => {
  const alice = await s.bozo('alice')
  await alice.ready()
  await s.ctl('rotate')
  await alice.waitFor((m) => m.type === 'bye')
  let fresh = s.token
  for (let i = 0; i < 40 && fresh === s.token; i++) {
    fresh = new URL((await s.meta()).url).searchParams.get('t')!
    if (fresh === s.token) await sleep(50)
  }
  assert.notEqual(fresh, s.token, 'ringmaster.json carries the new link')
  await assert.rejects(Bozo.open(s.url()))
  const bob = await Bozo.connect(s.url(fresh), 'bob')
  bob.close()
})

scenario('in through mode a message goes into a busy session', { yolo: true, outbox: 'through' }, async (s) => {
  const alice = await s.bozo('alice')
  await alice.ready()
  await s.fake('busy')
  alice.send({ type: 'submit', text: 'queued while busy' })
  assert.deepEqual(await s.waitSubmitted('queued while busy'), ['queued while busy'])
})

scenario('the ledger keeps who said and sent what, after the session ends', {}, async (s) => {
  const alice = await s.bozo('alice')
  await alice.ready()
  alice.send({ type: 'f2f', text: 'between us', nonce: 'n' })
  alice.send({ type: 'submit', text: 'please' })
  const pending = await alice.waitFor((m) => m.type === 'pending')
  await s.ctl('approve', String(pending.id))
  await s.waitSubmitted('please')
  for (let i = 0; i < 100 && !/delivered/.test(await s.cli('log', '--session', s.name)); i++) await sleep(100)

  await s.cli('stop', '--session', s.name)
  const log = await s.cli('log', '--session', s.name)
  assert.match(log, /f2f\s+alice: between us/)
  assert.match(log, /held\s+#1 alice: please/)
  assert.match(log, /approved\s+#1 alice: please/)
  assert.match(log, /delivered\s+o1 alice: please/)
  assert.match(log, /join\s+alice/)

  const lane = await s.cli('log', '--session', s.name, '--f2f')
  assert.match(lane, /between us/)
  assert.doesNotMatch(lane, /held/)
})

// claude dies with the server and comes back resuming its conversation
// (decision 0018), while the links, the lane and the held queue survive.
async function assertClaudeCameBack(s: Session): Promise<void> {
  const starts = await s.starts()
  assert.equal(starts.length, 2, 'claude was started again')
  assert.match(starts.at(-1)!, /--resume \S+/)
}

scenario('restart keeps the links, the lane and the held queue', {}, async (s) => {
  const alice = await s.bozo('alice')
  await alice.ready()
  alice.send({ type: 'f2f', text: 'remember me', nonce: 'n' })
  await alice.waitFor((m) => m.type === 'f2f')
  alice.send({ type: 'submit', text: 'held over' })
  await alice.waitFor((m) => m.type === 'pending')
  const whiteface = await s.whitefaceToken()
  await sleep(1500)

  await s.cli('restart', '--session', s.name)
  await Promise.race([alice.closed, sleep(5000)])

  const bob = await s.bozo('bob')
  await bob.ready()
  const hoink = await bob.waitFor((m) => m.type === 'hoink')
  assert.ok(hoink.f2f.some((l: any) => l.text === 'remember me'), 'the lane survived')
  assert.equal(await s.whitefaceToken(), whiteface, 'the whiteface link survived')
  const host = await s.bozo('host', whiteface)
  const held = await host.waitFor((m) => m.type === 'hoink')
  assert.equal(held.whiteface, true)
  assert.deepEqual(held.pending.map((p: any) => p.text), ['held over'])
  await assertClaudeCameBack(s)
})

scenario('host --resume brings back the lane its conversation left, and a restart resumes once', {}, async (s) => {
  const alice = await s.bozo('alice')
  await alice.ready()
  alice.send({ type: 'f2f', text: 'still here', nonce: 'n' })
  await alice.waitFor((m) => m.type === 'f2f')
  const id: string = await until('claude to name its session', 10_000, async () => (await s.snapshot().catch(() => null))?.claude?.sessionId ?? undefined)
  await until('the ledger to name it', 10_000, async () => (new RegExp(`claude\\s+${id}`).test(await s.cli('log', '--session', s.name)) ? true : undefined))
  await s.cli('stop', '--session', s.name)
  await Promise.race([alice.closed, sleep(5000)])

  await s.host(['--resume', id, '--verbose'])
  const bob = await s.bozo('bob')
  await bob.ready()
  const hoink = await bob.waitFor((m) => m.type === 'hoink')
  assert.ok(hoink.f2f.some((l: any) => l.text === 'still here'), 'the lane came back')

  await s.cli('restart', '--session', s.name)
  const starts = await until('claude to be resumed', 15_000, async () => {
    const all = await s.starts()
    return all.length === 3 ? all : undefined
  })
  assert.equal(starts.at(-1)!.match(/--resume/g)?.length, 1, 'a restart passes --resume once')
  assert.match(starts.at(-1)!, /--verbose/)
})

scenario('f2f:older pages the lane back past the greeting, and through the run a resume continued', {}, async (s) => {
  const alice = await s.bozo('alice')
  await alice.ready()
  for (let i = 0; i < 60; i++) alice.send({ type: 'f2f', text: `line ${i}`, nonce: `n${i}` })
  await alice.waitFor((m) => m.type === 'f2f' && m.msg.text === 'line 59')

  const bob = await s.bozo('bob')
  await bob.ready()
  const greeting = (await bob.waitFor((m) => m.type === 'hoink')).f2f
  assert.equal(greeting.length, 50)
  bob.send({ type: 'f2f:older', before: greeting[0].at })
  const page = await bob.waitFor((m) => m.type === 'f2f:older')
  const texts = page.lines.map((l: any) => l.text)
  for (let i = 0; i < 10; i++) assert.ok(texts.includes(`line ${i}`), `line ${i} came back`)
  assert.equal(page.more, false)
  assert.ok(page.lines.every((l: any) => l.id < 0), 'ledger lines never take a live id')

  const id: string = await until('claude to name its session', 10_000, async () => (await s.snapshot().catch(() => null))?.claude?.sessionId ?? undefined)
  await until('the ledger to name it', 10_000, async () => (new RegExp(`claude\\s+${id}`).test(await s.cli('log', '--session', s.name)) ? true : undefined))
  await s.cli('stop', '--session', s.name)
  await Promise.race([bob.closed, sleep(5000)])

  await s.host(['--resume', id])
  assert.match(await s.cli('log', '--session', s.name), new RegExp(`resumed\\s+${id}`))
  const carol = await s.bozo('carol')
  await carol.ready()
  const seeded = (await carol.waitFor((m) => m.type === 'hoink')).f2f
  assert.equal(seeded.at(-1).text, 'line 59')
  carol.send({ type: 'f2f:older', before: seeded[0].at })
  const before = await carol.waitFor((m) => m.type === 'f2f:older')
  assert.ok(before.lines.some((l: any) => l.text === 'line 0'), 'the earlier run is still there to scroll to')
})

scenario('a host that resumes nothing starts with an empty lane', {}, async (s) => {
  const alice = await s.bozo('alice')
  await alice.ready()
  alice.send({ type: 'f2f', text: 'gone with the run', nonce: 'n' })
  await alice.waitFor((m) => m.type === 'f2f')
  await s.cli('stop', '--session', s.name)
  await Promise.race([alice.closed, sleep(5000)])

  await s.host()
  const bob = await s.bozo('bob')
  await bob.ready()
  const hoink = await bob.waitFor((m) => m.type === 'hoink')
  assert.deepEqual(hoink.f2f, [])
})

scenario('a crashed server comes back from its snapshot', {}, async (s) => {
  const alice = await s.bozo('alice')
  await alice.ready()
  await sleep(1500)
  process.kill((await s.meta()).pid, 'SIGKILL')
  await Promise.race([alice.closed, sleep(5000)])

  await s.cli('restart', '--session', s.name)
  const bob = await s.bozo('bob')
  await bob.ready()
  await assertClaudeCameBack(s)
})

scenario('stop leaves nothing to restart', {}, async (s) => {
  const alice = await s.bozo('alice')
  await alice.ready()
  await s.cli('stop', '--session', s.name)
  await assert.rejects(s.cli('restart', '--session', s.name))
})

scenario('a bozo reaches the session through a bigtop', { bigtop: true, yolo: true }, async (s) => {
  const alice = await Bozo.connect(s.bigtopUrl(), 'alice')
  await alice.ready()
  const roster = await alice.waitFor((m) => m.type === 'roster' && m.bozos.some((b: any) => b.name === 'alice'))
  assert.equal(roster.bozos.find((b: any) => b.name === 'alice').via, 'bigtop')
  await alice.waitFor((m) => m.type === 'screen')
  alice.send({ type: 'submit', text: 'over the bigtop' })
  assert.deepEqual(await s.waitSubmitted('over the bigtop'), ['over the bigtop'])
  alice.close()
})

scenario('the bigtop refuses a wrong token, a bad room and a second host', { bigtop: true }, async (s) => {
  await assert.rejects(Bozo.open(s.bigtopUrl('not-the-token-at-all')))
  await assert.rejects(Bozo.open(s.bigtopUrl(s.token, '../etc')))
  await assert.rejects(Bozo.open(s.bigtopUrl(s.token, 'nobody-hosts-this')))
  await assert.rejects(Bozo.open(s.uplinkUrl(s.token)), 'the room already has a host')
  await assert.rejects(Bozo.open(s.uplinkUrl('short')))
  const health: any = await (await fetch(s.bigtopHttp("/healthz"))).json()
  assert.equal(health.ok, true)
  assert.equal(health.rooms, 1)
  const page = await fetch(s.bigtopHttp(`/r/${s.room}`))
  assert.equal(page.status, 200)
  assert.match(await page.text(), /<html/i)
})

async function tunnelOf(s: Session): Promise<string> {
  for (let i = 0; i < 100; i++) {
    const meta = await s.meta().catch(() => null)
    if (meta?.tunnel) return meta.tunnel
    await sleep(100)
  }
  throw new Error('no tunnel link in ringmaster.json')
}

function alive(pid: number): boolean {
  try {
    process.kill(pid, 0)
    return true
  } catch {
    return false
  }
}

scenario('a tunnel link is announced, and stop takes cloudflared down', { tunnel: true }, async (s) => {
  const link = await tunnelOf(s)
  assert.match(link, /^https:\/\/fake-\d+\.trycloudflare\.com\/\?t=/)
  assert.equal(new URL(link).searchParams.get('t'), s.token)
  assert.ok((await s.meta()).whitefaceUrl.startsWith(link.split('/?')[0]), 'the whiteface link is on the tunnel')
  const pid = Number(link.match(/fake-(\d+)/)![1])
  assert.ok(alive(pid))
  await s.cli('stop', '--session', s.name)
  for (let i = 0; i < 30 && alive(pid); i++) await sleep(100)
  assert.equal(alive(pid), false, 'cloudflared died with the session')
})

scenario('restart keeps the same tunnel', { tunnel: true }, async (s) => {
  const before = await tunnelOf(s)
  const alice = await s.bozo('alice')
  await alice.ready()
  await sleep(1500)
  await s.cli('restart', '--session', s.name)
  assert.equal(await tunnelOf(s), before, 'cloudflared was handed over, not restarted')
})

scenario('zavatta offers an agent no host tools', {}, async (s) => {
  const agent = s.zavatta()
  const init = await agent.initialize()
  assert.ok(init.capabilities.tools && !Array.isArray(init.capabilities.tools), 'tools is an object')
  const { result } = await agent.request('tools/list')
  const names = result.tools.map((t: any) => t.name).sort()
  assert.deepEqual(names, ['c2c_f2f', 'c2c_history', 'c2c_press', 'c2c_say', 'c2c_screen', 'c2c_scrollback', 'c2c_send', 'c2c_status', 'c2c_wait'])
})

scenario("an agent's message waits for the host like anyone's", {}, async (s) => {
  const agent = s.zavatta()
  await agent.initialize()
  assert.match(await agent.tool('c2c_send', { text: 'from the agent' }), /Queued as #1/)
  assert.match(await agent.tool('c2c_wait', { seconds: 1 }), /Nothing happened in 1s/)
  await s.ctl('approve', '1')
  assert.match(await agent.tool('c2c_wait', { for: 'idle', seconds: 20 }), /The session is free/)
  assert.deepEqual(await s.submitted(), ['from the agent'])
  let history = ''
  for (let i = 0; i < 50 && !/#1 typed: from the agent/.test(history); i++) {
    history = await agent.tool('c2c_history')
    if (!/#1 typed/.test(history)) await sleep(200)
  }
  assert.match(history, /#1 typed: from the agent/)
})

scenario('an agent reads the screen and the lane, and cannot press in the gallery', {}, async (s) => {
  const bob = await s.bozo('bob')
  await bob.ready()
  const agent = s.zavatta('zara')
  await agent.initialize()
  const screen = await agent.tool('c2c_screen')
  assert.match(screen, /auto mode on/)
  assert.doesNotMatch(screen, /\x1b/)
  assert.match(await agent.tool('c2c_say', { text: 'agent here' }), /did not see it/)
  const line = await bob.waitFor((m) => m.type === 'f2f')
  assert.equal(line.msg.from, 'zara')
  assert.match(await agent.tool('c2c_f2f'), /zara: agent here/)
  assert.match(await agent.tool('c2c_press', { key: 'Enter' }), /Refused/)
  assert.match(await agent.tool('c2c_status'), /mode: gallery/)
  await sleep(300)
  assert.deepEqual(await s.log(), [])
})

scenario('a channel push tells the agent about the lane without being asked', {}, async (s) => {
  const bob = await s.bozo('bob')
  await bob.ready()
  const agent = s.zavatta()
  const init = await agent.initialize()
  const channel = init.capabilities.experimental?.['claude/channel']
  assert.ok(channel && !Array.isArray(channel), 'the channel capability is declared, as an object')
  assert.ok(init.instructions)
  bob.send({ type: 'f2f', text: 'heads up, do not deploy', nonce: 'n' })
  for (let i = 0; i < 60 && !agent.notifications.length; i++) await sleep(100)
  const push = agent.notifications.find((n) => n.method === 'notifications/claude/channel')
  assert.ok(push, 'a channel notification arrived')
  assert.match(push.params.content, /bob said in the f2f lane \(not to the session\): heads up, do not deploy/)
  assert.match(push.params.meta.kind, /lane/)
})

scenario('the host reads the session in words, and speaks in the lane', {}, async (s) => {
  const alice = await s.bozo('alice')
  await alice.ready()
  alice.send({ type: 'submit', text: 'look at this' })
  await alice.waitFor((m) => m.type === 'pending')

  const status = await s.ctl('status')
  assert.match(status, new RegExp(`session  ${s.name}`))
  assert.match(status, /mode     gallery/)
  assert.match(status, /bozos:\n  [0-9a-f]{8}  alice\s+gallery  here  via local/)
  assert.match(status, /pending:\n  #1  alice: look at this/)
  assert.match(status, /outbox   empty \(drain\)/)
  assert.match(await s.ctl('who'), /the room is gallery by default\n  [0-9a-f]{8}  alice/)

  assert.match(await s.cli('say', 'from the host', '--session', s.name), /said/)
  const line = await alice.waitFor((m) => m.type === 'f2f')
  assert.equal(line.msg.text, 'from the host')
  assert.equal(line.msg.host, true)

  const invite = await s.cli('invite', '--session', s.name)
  assert.ok(invite.includes(s.token), 'invite prints the link')
  assert.ok(invite.includes(await s.whitefaceToken()), 'and the whiteface one, since there is no attach')
})

scenario('claude is a session of its own, not a child of whoever ran c2c', {}, async (s) => {
  const alice = await s.bozo('alice')
  await alice.ready()
  assert.deepEqual(await s.markers(), [''], 'no Claude Code parent-session marker reached claude')
})

scenario('a message is never released into a full outbox', {}, async (s) => {
  const alice = await s.bozo('alice')
  await alice.ready()
  await s.fake('dialog')
  alice.send({ type: 'submit', text: 'held one' })
  await alice.waitFor((m) => m.type === 'pending')
  await s.ctl('mode', 'yolo')
  for (let i = 0; i < 50; i++) alice.send({ type: 'submit', text: `queued ${i}` })
  await alice.waitFor((m) => m.type === 'outbox' && m.entries.length === 50)

  await assert.rejects(s.ctl('approve', '1'), /outbox is full/)
  assert.match(await s.ctl('status'), /pending:\n  #1  alice: held one/, 'it stays held')
  assert.match(await s.ctl('approve-all'), /"pending": 1/)
})

// The Enter that follows the text can land while claude is not reading input.
// Reporting that message sent is the one failure the outbox exists to prevent,
// and retrying it would read our own text as a draft and wait forever.
scenario('an Enter that did not send is pressed once more, then the message fails loudly', { yolo: true }, async (s) => {
  const alice = await s.bozo('alice')
  await alice.ready()
  await s.fake('deaf 1')
  alice.send({ type: 'submit', text: 'stuck once' })
  await s.waitSubmitted('stuck once', 20_000)

  await alice.ready()
  await s.fake('deaf 2')
  const since = alice.mark()
  alice.send({ type: 'submit', text: 'stuck twice' })
  const held = await alice.waitFor((m) => m.type === 'policy:held', { since, ms: 25_000 })
  assert.equal(held.state, 'unsubmitted')
  assert.equal(held.text, 'stuck twice')
  await alice.waitFor((m) => m.type === 'outbox' && m.entries.length === 0, { since })
  assert.ok(!(await s.submitted()).includes('stuck twice'))
  const log = await s.cli('log', '--session', s.name, '--kind', 'failed')
  assert.match(log, /never went in.*: stuck twice/)
})

// /clear keeps the pid and the descriptor and writes a new session id into it.
scenario('a cleared session takes the history with it, and a restart resumes the new one', { yolo: true }, async (s) => {
  const alice = await s.bozo('alice')
  await alice.ready()
  alice.send({ type: 'submit', text: 'before clear' })
  await alice.waitFor((m) => m.type === 'transcript' && m.entry.text === 'before clear')
  const since = alice.mark()
  await s.fake('newsession')
  await alice.waitFor((m) => m.type === 'transcript:history' && m.entries.length === 0, { since })
  await alice.waitFor((m) => m.type === 'notice' && /cleared/.test(m.text), { since })
  await alice.ready()
  alice.send({ type: 'submit', text: 'after clear' })
  await alice.waitFor((m) => m.type === 'transcript' && m.entry.text === 'after clear', { since })

  await s.cli('restart', '--session', s.name)
  const starts = await until('claude to be resumed', 15_000, async () => {
    const all = await s.starts()
    return all.length > 1 ? all : undefined
  })
  assert.match(starts[1], /--resume \S+-new\b/)
})

scenario('a reserved room takes only the host with its key, and no other room', { reserved: true }, async (s) => {
  assert.match(await upgradeStatus(s.uplinkUrl(s.token)), /401 bad room key/)
  assert.match(await upgradeStatus(`${s.uplinkUrl(s.token)}&k=not-the-room-key`), /401 bad room key/)
  assert.match(await upgradeStatus(`${s.uplinkUrl(s.token)}&k=${s.roomKey}`), /409 room already has a host/)
  assert.match(await upgradeStatus(`${s.uplinkUrl(s.token, 'otherroom')}&k=${s.roomKey}`), /404 no such room/)
  assert.match(await upgradeStatus(s.bigtopUrl(s.token, 'otherroom')), /404 no such room/)
  assert.match(await upgradeStatus(s.bigtopUrl('wrong-token-here')), /401 bad token/)
})

// The bigtop drops a waiting bozo when the host arrives, so that it hoinks to
// the host that is now there: for a waiting client that drop is the way in.
scenario('a bozo waits in a reserved room and is let in when the host comes back', { reserved: true, yolo: true }, async (s) => {
  await s.cli('stop', '--session', s.name)
  const waiter = await Bozo.watch(s.bigtopUrl())
  waiter.send({ type: 'hoink', name: 'early' })
  const notice = await waiter.waitFor((m) => m.type === 'notice')
  assert.equal(notice.waiting, true)

  const agent = s.zavatta('zara', `http://127.0.0.1:${s.bigtopPort}/r/${s.room}?t=${s.token}`)
  await agent.initialize()
  await assert.rejects(agent.tool('c2c_send', { text: 'too early' }), /not in the room yet/)
  assert.match(agent.stderr, /waiting for the host/)
  // Longer than the join timeout: waiting is off the clock, and the
  // reconnect the host's arrival causes gets a clock of its own.
  await sleep(11_000)

  await s.host()
  await waiter.waitFor((m) => m.type === 'notice' && /the host is here/.test(m.text))
  await waiter.closed
  const alice = await Bozo.connect(s.bigtopUrl(), 'alice')
  await alice.ready()
  alice.close()

  await until('the agent to be let in', 15_000, async () => (/connected: true/.test(await agent.tool('c2c_status')) ? true : undefined))
  await agent.tool('c2c_send', { text: 'from the waiting agent' })
  await s.waitSubmitted('from the waiting agent')
})

scenario('a rooms file is checked before the bigtop listens, and never quoted', {}, async (s) => {
  const file = join(s.home, 'rooms.json')
  const bigtop = (timeout?: number) => s.cliFails(['bigtop', '--port', '0', '--bind', '127.0.0.1', '--rooms', file], timeout)

  await writeFile(file, '{"standup": "secret-room-key', { mode: 0o600 })
  let out = await bigtop()
  assert.notEqual(out.code, 0)
  assert.match(out.stderr, /not valid JSON/)
  assert.doesNotMatch(out.stderr, /secret-room-key/)

  for (const [rooms, why] of [
    [{ standup: 'longenoughkey', 'swapped/key!': 'retro' }, /a room name that is not/],
    [{ standup: 'short' }, /the key for standup must be 8 to 256 characters/],
    [{}, /no rooms/],
    [['standup'], /expected an object/],
  ] as const) {
    await writeFile(file, JSON.stringify(rooms), { mode: 0o600 })
    out = await bigtop()
    assert.notEqual(out.code, 0)
    assert.match(out.stderr, why)
    assert.doesNotMatch(out.stderr, /swapped\/key!/)
  }

  await writeFile(file, JSON.stringify({ standup: 'standup-room-key', retro: 'retro-room-key' }))
  await chmod(file, 0o644)
  out = await bigtop(1500)
  assert.match(out.stderr, /readable by others/)
  assert.match(out.stderr, /serving only (standup, retro|retro, standup)/)
})

scenario('the host refuses a token or a room key of the wrong length', {}, async (s) => {
  const short = await s.cliFails(['host', '--session', `${s.name}k`, '--room-key', 'short'])
  assert.equal(short.code, 1)
  assert.match(short.stderr, /room key must be 8 to 256 characters/)
  const long = await s.cliFails(['host', '--session', `${s.name}t`, '--token', 'x'.repeat(257)])
  assert.equal(long.code, 1)
  assert.match(long.stderr, /--token must be 8 to 256 characters/)
})
