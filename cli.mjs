#!/usr/bin/env node
import { readFile, writeFile } from 'node:fs/promises'
import { parseArgs } from 'node:util'

import { run, toCode, toLog } from './index.mjs'


const help = `luau-envlogger <file> [options]

  -c, --code         write what ran as Luau code, not as a log
  -o, --out <file>   save it to a file
      --fetch        really download what the script asks for with HttpGet
      --place <id>   the place the script thinks it is in
      --game <id>    the universe of that place
      --time <s>     how long the script can run, 8 by default
      --luau <path>  the luau program, when it is not in the PATH
      --json         everything that was recorded, as json`


async function main() {
  const { values: v, positionals: [file] } = parseArgs({
    allowPositionals: true,
    options: {
      code: { type: 'boolean', short: 'c' },
      out: { type: 'string', short: 'o' },
      fetch: { type: 'boolean' },
      place: { type: 'string' },
      game: { type: 'string' },
      time: { type: 'string' },
      luau: { type: 'string' },
      json: { type: 'boolean' },
      help: { type: 'boolean', short: 'h' },
    },
  })

  if (v.help || !file) {
    console.log(help)
    process.exitCode = v.help ? 0 : 2
    return
  }


  const res = await run(await readFile(file, 'utf8'), v)
  const text = v.json ? JSON.stringify(res, null, 2) + '\n' : v.code ? toCode(res) : toLog(res)

  if (v.out) await writeFile(v.out, text)
  else process.stdout.write(text)
}


main().catch((err) => {
  console.error(`luau-envlogger: ${err.message}`)
  process.exitCode = 2
})
