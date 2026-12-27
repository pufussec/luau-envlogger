import assert from 'node:assert/strict'
import { readFile } from 'node:fs/promises'
import test from 'node:test'

import { run, toCode, toLog } from '../index.mjs'
import { get, isClosed } from '../lib/fetch.mjs'
import { long } from '../lib/harness.mjs'


const luau = await readFile(new URL('../.luau/path.txt', import.meta.url), 'utf8').then((s) => s.trim(), () => undefined)

const go = (code, opts) => run(code, { luau, ...opts })


test('the example is fully recorded', async () => {
  const res = await go(await readFile(new URL('../examples/loader.lua', import.meta.url), 'utf8'))

  assert.equal(res.error, undefined)
  assert.deepEqual(res.webhooks, ['https://discord.com/api/webhooks/1/example'])
  assert.deepEqual(res.loadstrings, ["print('second stage')"])
  assert.ok(res.services.includes('CoreGui'))

  assert.match(toLog(res), /-- webhook: https:\/\/discord\.com/)
  assert.match(toCode(res), /Instance\.new\("ScreenGui"/)
  assert.match(toCode(res), /request\(\{.*webhooks\/1\/example/)
})


test('text is put back exactly as it was', async () => {
  for (const s of ['a]', 'a]]', '\nfirst line', 'x]=]', '"\\', 'olá']) {
    const res = await go(`print(#${long(s)} == ${Buffer.byteLength(s)})`)
    assert.deepEqual(res.prints, ['true'], JSON.stringify(s))
  }

  const end = await go('local t = {1} local a = t[t[1]]')
  assert.equal(end.error, undefined)
})


test('errors and loops end with an answer', async () => {
  assert.match((await go('error("no")')).error, /no/)
  assert.match((await go('local = 1')).error, /Compile error/)

  const loop = await go('while true do task.wait() end')
  assert.match(loop.events.at(-1), /TRAP/)

  await assert.rejects(go('while true do end', { time: 1 }), /stuck/)
})


test('it can be cancelled', async () => {
  const stop = new AbortController()
  setTimeout(() => stop.abort(), 300)

  await assert.rejects(go('while true do end', { signal: stop.signal }), /cancelled/)
})


test('pages given by hand are served to the script', async () => {
  const res = await go('loadstring(game:HttpGet("https://example.com/a"))()', {
    pages: { 'https://example.com/a': 'print("from the page")' },
  })

  assert.deepEqual(res.prints, ['"from the page"'])
})


test('nothing is downloaded unless asked', async () => {
  const code = 'game:HttpGet("http://127.0.0.1:1/a")'
  const off = await go(code)

  assert.deepEqual(off.downloads, [])
  assert.deepEqual(off.urls, ['http://127.0.0.1:1/a'])

  const on = await go(code, { fetch: true })
  assert.deepEqual(on.downloads, [{ url: 'http://127.0.0.1:1/a', error: 'private address' }])
})


test('the place and the game can be chosen', async () => {
  const res = await go('print(game.PlaceId, game.GameId)', { place: 123, game: 456 })
  assert.deepEqual(res.prints, ['123, 456'])

  await assert.rejects(go('', { place: '1 }' }), /positive integer/)
})


test('private addresses are refused', async () => {
  for (const ip of ['127.0.0.1', '10.1.1.1', '169.254.169.254', '192.168.0.1', '::1', '::ffff:127.0.0.1', 'fd00::1', 'x']) {
    assert.ok(isClosed(ip), ip)
  }

  assert.ok(!isClosed('1.1.1.1'))
  assert.ok(!isClosed('2606:4700::1111'))

  await assert.rejects(get('http://127.0.0.1/'), /private/)
  await assert.rejects(get('http://2130706433/'), /private/)
  await assert.rejects(get('http://[::1]/'), /private/)
  await assert.rejects(get('http://localhost/'), /private/)
  await assert.rejects(get('file:///etc/passwd'), /only http/)
})
