import { lookup } from 'node:dns'
import http from 'node:http'
import https from 'node:https'
import { BlockList, isIP } from 'node:net'


const closed = new BlockList()

const nets = [
  ['0.0.0.0', 8], ['10.0.0.0', 8], ['100.64.0.0', 10], ['127.0.0.0', 8], ['169.254.0.0', 16],
  ['172.16.0.0', 12], ['192.0.0.0', 24], ['192.168.0.0', 16], ['198.18.0.0', 15], ['224.0.0.0', 3],
]

const nets6 = [['::', 96], ['64:ff9b::', 96], ['fc00::', 7], ['fe80::', 10], ['ff00::', 8], ['2002::', 16]]

for (const [ip, bits] of nets) closed.addSubnet(ip, bits, 'ipv4')
for (const [ip, bits] of nets6) closed.addSubnet(ip, bits, 'ipv6')


export function isClosed(ip) {
  const kind = isIP(ip)
  if (!kind) return true

  return closed.check(ip, kind === 6 ? 'ipv6' : 'ipv4')
}


function resolve(host, opts, done) {
  lookup(host, { ...opts, all: true }, (err, list) => {
    if (err) return done(err)
    if (!list.length || list.some((a) => isClosed(a.address))) return done(new Error('private address'))

    if (opts.all) return done(null, list)
    done(null, list[0].address, list[0].family)
  })
}


function once(url, { agent, max, ms, signal }) {
  return new Promise((done, fail) => {
    const host = url.hostname.replace(/^\[|\]$/g, '')

    if (!/^https?:$/.test(url.protocol)) return fail(new Error('only http and https'))
    if (isIP(host) && isClosed(host)) return fail(new Error('private address'))

    const lib = url.protocol === 'https:' ? https : http
    const stop = AbortSignal.any([AbortSignal.timeout(ms), ...(signal ? [signal] : [])])

    const req = lib.get(url, { lookup: resolve, signal: stop, headers: { 'user-agent': agent, accept: '*/*' } }, (res) => {
      const list = []
      let size = 0

      res.on('data', (buf) => {
        size += buf.length
        if (size > max) return req.destroy(new Error('too big'))
        list.push(buf)
      })

      res.on('error', fail)
      res.on('end', () => done({ status: res.statusCode, next: res.headers.location, body: Buffer.concat(list).toString() }))
    })

    req.on('error', fail)
  })
}


export async function get(link, { agent = 'Roblox/WinInet', max = 10 * 1024 * 1024, ms = 15000, signal } = {}) {
  let url = new URL(link)

  for (let i = 0; i < 6; i++) {
    const res = await once(url, { agent, max, ms, signal })
    if (res.status < 300 || res.status > 399 || !res.next) return { url: url.href, status: res.status, body: res.body }

    url = new URL(res.next, url)
  }

  throw new Error('too many redirects')
}
