const block = (code, last) => (last ? code : `do\n${code}\nend`)

const line = (text) => text.replace(/\s+/g, ' ')


function chunks(list, wrap) {
  return list.flatMap((code, i) => {
    const last = i === list.length - 1
    return ['', `-- loadstring #${i + 1}, ${code.length} characters`, wrap ? block(code, last) : code]
  })
}


export function toLog(res) {
  const out = []

  if (res.error) out.push(`-- stopped: ${line(res.error)}`)
  for (const url of res.webhooks) out.push(`-- webhook: ${line(url)}`)
  for (const url of res.urls) if (!res.webhooks.includes(url)) out.push(`-- url: ${line(url)}`)
  if (out.length) out.push('')

  const body = res.events.length ? res.events : ['-- nothing was recorded']

  return [...out, ...body, ...chunks(res.loadstrings, false)].join('\n').trim() + '\n'
}


export function toCode(res) {
  const out = res.error ? [`-- stopped: ${line(res.error)}`] : []
  const body = res.decompiled.length ? res.decompiled : ['-- nothing was called']

  return [...out, ...body, ...chunks(res.loadstrings, true)].join('\n').trim() + '\n'
}
