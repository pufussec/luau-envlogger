import { get } from './lib/fetch.mjs'
import { harness, whole } from './lib/harness.mjs'
import { luau } from './lib/luau.mjs'


export { get } from './lib/fetch.mjs'
export { toCode, toLog } from './lib/report.mjs'


const lists = ['services', 'urls', 'webhooks', 'httpRequests', 'loadstrings', 'remotes', 'prints', 'events', 'decompiled']

const mb = 1024 * 1024

const open = '__ENVLOG_JSON_BEGIN__'
const close = '__ENVLOG_JSON_END__'


async function once(source, opts) {
  const code = await harness(source, opts)

  const res = await luau(code, {
    bin: opts.luau,
    signal: opts.signal,
    ms: (opts.time + 12) * 1000 + Math.round(code.length / mb) * 3000,
    max: 4 * mb + code.length * 4,
  })

  if (res.why === 'abort') throw new Error('cancelled')
  if (res.why === 'time') throw new Error('the script got stuck in a loop that calls nothing')
  if (res.why === 'size') throw new Error('the script printed too much')

  const from = res.out.indexOf(open)
  const to = res.out.lastIndexOf(close)

  if (from < 0 || to < from) {
    throw new Error((res.err || res.out).trim().slice(0, 500) || `luau stopped with code ${res.code}`)
  }


  const data = JSON.parse(res.out.slice(from + open.length, to))
  for (const key of lists) if (!Array.isArray(data[key])) data[key] = []

  return data
}


async function load(urls, pages, signal) {
  const list = await Promise.all(urls.map(async (url) => {
    try {
      const res = await get(url, { signal })
      pages[url] = res.body
      return { url, status: res.status, body: res.body }
    } catch (err) {
      pages[url] = ''
      return { url, error: err.message }
    }
  }))

  if (signal?.aborted) throw new Error('cancelled')
  return list
}


export async function run(source, input = {}) {
  const place = whole(input.place ?? 1818, 'place')

  const opts = {
    luau: input.luau,
    signal: input.signal,
    place,
    game: whole(input.game ?? place, 'game'),
    time: whole(input.time ?? 8, 'time'),
    events: whole(input.events ?? 4000, 'events'),
    executor: input.executor ?? 'Wave',
    pages: { ...input.pages },
  }

  const downloads = []
  let res = await once(source, opts)

  for (let i = 0; input.fetch && i < 3; i++) {
    const urls = res.urls.filter((u) => !Object.hasOwn(opts.pages, u) && !res.webhooks.includes(u)).slice(0, 2)
    if (!urls.length) break

    downloads.push(...await load(urls, opts.pages, opts.signal))
    res = await once(source, opts)
  }

  return { ...res, downloads }
}
