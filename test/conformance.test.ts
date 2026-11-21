// The server's contract as a bozo, the host's CLI and claude see it, with
// nothing imported from the implementation. It runs against the TS server in
// the normal suite; C2C_SERVER=<binary> runs it against another one.
import { test } from 'node:test'
import assert from 'node:assert/strict'

import { Bozo, Session, sleep, unavailable } from './conformance/harness.js'

const skip = unavailable()

// A waiting message carries its reason on its outbox entry. The TS server's
// drain mode waits up to 15s for a prompt before it names one.
function held(bozo: Bozo, text: string, reason: string): Promise<unknown> {
  return bozo.waitFor(
    (m) => m.type === 'outbox' && m.entries.some((e: any) => e.text === text && e.reason === reason),
    { ms: 25_000 },
  )
}

function scenario(name: string, opts: { yolo?: boolean }, body: (s: Session) => Promise<void>): void {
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
