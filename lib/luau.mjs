import { spawn } from 'node:child_process'
import { mkdtemp, rm, writeFile } from 'node:fs/promises'
import { tmpdir } from 'node:os'
import { join } from 'node:path'


const win = process.platform === 'win32'


function clean() {
  const keep = ['PATH', 'Path', 'SystemRoot', 'TEMP', 'TMP', 'LANG']

  return Object.fromEntries(keep.filter((k) => process.env[k]).map((k) => [k, process.env[k]]))
}


function start(bin, file, { cwd, ms, max, signal }) {
  return new Promise((done, fail) => {
    const child = spawn(bin, [file], { cwd, env: clean(), windowsHide: true, stdio: ['ignore', 'pipe', 'pipe'] })

    const out = []
    const err = []
    let size = 0
    let why = null

    const stop = (reason) => {
      why ??= reason
      child.kill('SIGKILL')
    }

    const timer = setTimeout(() => stop('time'), ms)
    const abort = () => stop('abort')

    if (signal?.aborted) abort()
    signal?.addEventListener('abort', abort, { once: true })


    const grab = (list) => (buf) => {
      size += buf.length
      if (size > max) return stop('size')
      list.push(buf)
    }

    child.stdout.on('data', grab(out))
    child.stderr.on('data', grab(err))


    const end = () => {
      clearTimeout(timer)
      signal?.removeEventListener('abort', abort)
    }

    child.on('error', (e) => {
      end()
      fail(e.code === 'ENOENT' ? new Error(`luau not found: ${bin}`) : e)
    })

    child.on('close', (code) => {
      end()
      done({ code, why, out: Buffer.concat(out).toString(), err: Buffer.concat(err).toString() })
    })
  })
}


export async function luau(code, { bin = win ? 'luau.exe' : 'luau', ms, max, signal }) {
  const dir = await mkdtemp(join(tmpdir(), 'envlog-'))

  try {
    await writeFile(join(dir, 'run.luau'), code)
    return await start(bin, 'run.luau', { cwd: dir, ms, max, signal })
  } finally {
    await rm(dir, { recursive: true, force: true, maxRetries: 5 })
  }
}
