import { readFile } from 'node:fs/promises'


const read = (name) => readFile(new URL(`../runtime/${name}`, import.meta.url), 'utf8')

const parts = Promise.all([read('api.luau'), read('datatypes.luau'), read('mock.luau')])


export function long(text) {
  let eq = ''
  while (`${text}]`.includes(`]${eq}]`)) eq += '='

  return `[${eq}[\n${text}]${eq}]`
}


export function whole(value, name) {
  const n = Number(value)
  if (!Number.isSafeInteger(n) || n < 1) throw new Error(`${name} must be a positive integer`)

  return n
}


export async function harness(source, { place, game, time, events, executor, pages }) {
  const [api, types, mock] = await parts

  const list = Object.entries(pages).map(([url, body]) => `[ ${long(url)} ] = ${long(body)}`)

  return [
    '--!nocheck',
    `local __ROBLOX_API = (function()\n${api}\nend)()`,
    `local __DATATYPES = (function()\n${types}\nend)()`,
    `local __TARGET_SOURCE = ${long(source)}`,
    `local __PREFETCHED = {\n${list.join(',\n')}\n}`,
    `local __CFG = { place_id = ${place}, game_id = ${game}, time_budget = ${time}, max_events = ${events}, executor = ${long(executor)} }`,
    mock,
  ].join('\n')
}
