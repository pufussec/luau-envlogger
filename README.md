# luau-envlogger

Someone sends you a script and it is one line of unreadable text. Before you run it in your own game or client, you want to know what it does.

This runs the script in a fake Roblox client instead. `game`, the services, instances, `request`, `writefile`, `loadstring` and the usual executor functions are all there, but none of them do anything real. They write down how they were called.

You get that back in two ways:

- **env log**: a list of what happened, in order, with the urls, webhooks and hidden scripts
- **runtime decompiler**: the same run written as Luau code you can read

## Try it

You need Node 20.3 or newer and the `luau` program from the [Luau releases](https://github.com/luau-lang/luau/releases) in your PATH.

```
git clone https://github.com/pufussec/luau-envlogger
cd luau-envlogger

node cli.mjs examples/loader.lua
node cli.mjs examples/loader.lua --code
```

The example hides a webhook by joining pieces of text. The log shows the whole address, because by the time it is used it has to be whole.

| option | what it does |
| --- | --- |
| `-c`, `--code` | write Luau code, not a log |
| `-o`, `--out` | save to a file |
| `--fetch` | really download what the script asks for with `HttpGet`, up to 3 stages |
| `--place`, `--game` | the ids the script sees, for scripts that only run in one game |
| `--time` | seconds the script can run, 8 by default |
| `--luau` | path of the luau program |
| `--json` | everything that was recorded |

Without `--fetch` nothing touches the network. With it, the server on the other side sees your IP address, so think before you use it on something hostile. Webhooks are never called.

## From code

```js
import { run, toCode, toLog } from 'luau-envlogger'

const res = await run(source, { time: 5 })

console.log(res.webhooks)
console.log(toCode(res))
```

`run` also takes `pages`, an object of url to body, to answer a request yourself, and `signal` to cancel.

## What it cannot do

- It only sees what ran. A branch that was not taken, or a button nobody clicked, is not in the result.
- It does not give back the original source. Names, comments and the logic between calls are gone.
- A script can notice that the client is fake and stop or act innocent. Good protections do. An empty log does not mean a script is safe.
- It is not a security sandbox. Luau has no file or network functions of its own, but a script can still use a lot of memory. For files from strangers, run it in a container without network.

## Credits

The list of Roblox classes and the math types in `runtime` come from [2zvh/luraph](https://github.com/2zvh/luraph), MIT, with its license next to them.

If you are on the other side and want your own scripts to be hard to read like this, that is what we do at [Pufus](https://pufus.win).

MIT
