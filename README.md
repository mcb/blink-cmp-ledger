# blink-cmp-ledger

A [blink.cmp](https://github.com/saghen/blink.cmp) source for plain-text
accounting journals, for both [ledger](https://ledger-cli.org) and
[hledger](https://hledger.org).

It completes, depending on where the cursor is:

- **accounts** on posting lines and after `account `. Each typed level matches
  the start of a level (`As:Ba:Ch` → `Assets:Bank:Checking`), with a substring
  fallback (`Chec`). Typing `:` reopens the menu.
- **payees** on transaction lines, after the date, status and `(code)`, and
  after `payee `. hledger's `payee | note` form is understood.
- **commodities** after the amount and after `commodity `.

Candidates come from the current buffer and every file it pulls in with
`include` (relative paths, `~`, `$VAR` and globs). The most used names rank
first, with a count shown next to them.

No `ledger` or `hledger` binary is needed: parsing is done in Lua.

## Requirements

- Neovim 0.12 or newer
- blink.cmp v2

## Installation

With `vim.pack`:

```lua
vim.pack.add({ "https://github.com/<you>/blink-cmp-ledger" })
```

Then register the source for the `ledger` filetype:

```lua
require("blink.cmp").setup({
  sources = {
    per_filetype = { ledger = { "ledger", "path", "snippets" } },
    providers = {
      ledger = { name = "Ledger", module = "blink-cmp-ledger" },
    },
  },
})
```

Neovim maps `*.ledger` and `*.journal` to the `ledger` filetype. This plugin
adds `*.hledger`.

## Options

Pass them as `opts` in the provider config:

| Option | Default | Meaning |
|---|---|---|
| `filetypes` | `{ "ledger", "hledger" }` | Filetypes the source is enabled for |
| `max_include_depth` | `8` | How deep nested `include`s are followed |
| `threaded` | `true` | Parse in worker threads; `false` parses on the main thread |
| `chunk_lines` | `20000` | Neovim 0.13+: buffer lines copied per event-loop turn |

## How it stays fast

Parsing runs in libuv worker threads (`vim.uv.new_work`), so large journals
don't block typing. Completion is answered from the last finished result right
away and refreshed in the background when the buffer changes; only the first
request in a buffer waits. Included files are cached and re-parsed only when
their modification time or size changes.

There are two refresh backends, picked automatically by `module =
"blink-cmp-ledger"`:

- `blink-cmp-ledger.async` on Neovim 0.13+, built on `vim.async`. It also
  copies the buffer in chunks between event-loop turns, stats included files
  without blocking, and parses them concurrently.
- `blink-cmp-ledger.callbacks` on Neovim 0.12, using plain callbacks.

Set `module` to one of them to force a backend.

## Tests

```bash
nvim --headless --clean -l tests/run.lua
```

This runs every backend the current Neovim supports.

## License

MIT, see [LICENSE](LICENSE).
