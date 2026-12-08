-- Shared core of blink-cmp-ledger: journal parser, cursor-context detection,
-- matching, completion items, and the blink.cmp source object.
--
-- The two backends (callbacks.lua for Neovim 0.12, async.lua for 0.13+ with
-- vim.async) differ only in how they run a refresh. Both hand their result to
-- core.finish_refresh(); everything else lives here.

local core = {}

core.KIND = { Text = 1, Field = 5, Unit = 11 }
do
  local ok, types = pcall(require, "blink.cmp.types")
  if ok and types.CompletionItemKind then
    core.KIND.Text = types.CompletionItemKind.Text
    core.KIND.Field = types.CompletionItemKind.Field
    core.KIND.Unit = types.CompletionItemKind.Unit
  end
end

core.defaults = {
  filetypes = { "ledger", "hledger" },
  max_include_depth = 8,
  threaded = true, -- parse in libuv worker threads; false parses on the main thread
  chunk_lines = 20000, -- async backend: buffer lines copied per event-loop turn
}

--------------------------------------------------------------------------------
-- Parser (runs inside a worker thread)
--------------------------------------------------------------------------------

-- A worker thread is a separate Lua state: this function is serialized with
-- string.dump, so it must be completely self-contained (no upvalues, no `vim`)
-- and can only exchange strings. Everything it needs is defined inside it.
--
-- mode "text": `arg` is the journal text. mode "file": `arg` is a path to read.
-- Returns "OK\n" followed by records, one per line:
--   A\t<count>\t<account>   P\t<count>\t<payee>   C\t<count>\t<commodity>
--   I\t0\t<raw include argument>
-- or "ERR\n" when the file cannot be read.
function core.parse_job(mode, arg)
  local function trim(s) return (s:gsub("^%s+", ""):gsub("%s+$", "")) end
  local function bump(tbl, key) tbl[key] = (tbl[key] or 0) + 1 end
  local function strip_comment(s) return (s:gsub("%s*;.*$", "")) end

  -- Collects commodity symbols from an amount string, e.g. `$100`, `100 EUR`,
  -- `-5 "AAPL 2026"`. Only alphabetic symbols and common currency signs count.
  local function add_commodities(text, out)
    for quoted in text:gmatch('"([^"]+)"') do bump(out, quoted) end
    text = text:gsub('"[^"]*"', " ")
    for sym in text:gmatch("[$€£¥]") do bump(out, sym) end
    for word in text:gmatch("%f[%a]%a[%a_]*") do bump(out, word) end
  end

  -- `YYYY-MM-DD[=DATE] [*|!] [(code)] payee [| note] [; comment]` -> payee
  local function parse_header(line)
    local rest = line:match("^%d[%d%-/%.=]*%s+(.*)$")
    if not rest then return nil end
    rest = rest:gsub("^[*!]%s*", ""):gsub("^%b()%s*", "")
    rest = strip_comment(rest)
    rest = rest:gsub("%s*|.*$", "") -- hledger: description = payee | note
    rest = trim(rest)
    if rest == "" then return nil end
    return rest
  end

  -- Account name of a posting line (without indent, status, brackets) and the
  -- amount part that follows it.
  local function parse_posting(line)
    local rest = line:match("^%s+(.*)$")
    if not rest or rest == "" or rest:match("^[;#]") then return nil end
    rest = rest:gsub("^[*!]%s+", "")
    local account, amount = rest:match("^(.-)\t+(.*)$")
    if not account then account, amount = rest:match("^(.-)%s%s+(.*)$") end
    if not account then account, amount = strip_comment(rest), "" end
    account = trim(account)
    account = account:gsub("^%((.*)%)$", "%1"):gsub("^%[(.*)%]$", "%1") -- virtual postings
    if account == "" then return nil end
    return account, amount
  end

  local text = arg
  if mode == "file" then
    local f = io.open(arg, "rb")
    if not f then return "ERR\n" end
    text = f:read("*a")
    f:close()
  end

  local accounts, payees, commodities, includes = {}, {}, {}, {}

  for line in (text .. "\n"):gmatch("([^\n]*)\n") do
    line = line:gsub("\r$", "")
    local first = line:sub(1, 1)
    if first == ";" or first == "#" or first == "*" or first == "%" or first == "|" or first == "" then
      -- comment or blank line
    elseif first == " " or first == "\t" then
      local account, amount = parse_posting(line)
      if account then
        bump(accounts, account)
        add_commodities(strip_comment(amount), commodities)
      end
    elseif first:match("%d") then
      local payee = parse_header(line)
      if payee then bump(payees, payee) end
    else
      local directive, rest = line:match("^(%a[%a%-]*)%s+(.*)$")
      if directive == "account" then
        local name = trim(strip_comment(rest):gsub("%s%s.*$", ""))
        if name ~= "" then accounts[name] = accounts[name] or 0 end
      elseif directive == "payee" then
        local name = trim(strip_comment(rest))
        if name ~= "" then payees[name] = payees[name] or 0 end
      elseif directive == "commodity" then
        add_commodities(strip_comment(rest), commodities)
      elseif directive == "include" then
        includes[#includes + 1] = trim(strip_comment(rest))
      end
    end
  end

  local out = { "OK\n" }
  local function emit(kind, tbl)
    for name, count in pairs(tbl) do
      out[#out + 1] = kind .. "\t" .. count .. "\t" .. name:gsub("[\t\r\n]", " ") .. "\n"
    end
  end
  emit("A", accounts)
  emit("P", payees)
  emit("C", commodities)
  for _, inc in ipairs(includes) do out[#out + 1] = "I\t0\t" .. inc:gsub("[\t\r\n]", " ") .. "\n" end
  return table.concat(out)
end

---@return { accounts: table<string,integer>, payees: table<string,integer>, commodities: table<string,integer> }? stats
---@return string[]? includes
function core.decode(res)
  if res:sub(1, 2) ~= "OK" then return nil end
  local stats = core.empty_stats()
  local includes = {}
  for kind, count, name in res:gmatch("(%a)\t(%d+)\t([^\n]*)\n") do
    if kind == "A" then
      stats.accounts[name] = tonumber(count)
    elseif kind == "P" then
      stats.payees[name] = tonumber(count)
    elseif kind == "C" then
      stats.commodities[name] = tonumber(count)
    elseif kind == "I" then
      includes[#includes + 1] = name
    end
  end
  return stats, includes
end

--------------------------------------------------------------------------------
-- Stats, includes and the included-file cache
--------------------------------------------------------------------------------

function core.empty_stats() return { accounts = {}, payees = {}, commodities = {} } end

function core.merge(into, from)
  for _, kind in ipairs({ "accounts", "payees", "commodities" }) do
    for name, count in pairs(from[kind]) do into[kind][name] = (into[kind][name] or 0) + count end
  end
end

---Expands `include` arguments relative to `dir` into existing file paths.
function core.resolve_includes(includes, dir)
  local paths = {}
  for _, inc in ipairs(includes) do
    -- ~ and $VAR by hand: vim.fn.expand() would also expand wildcards and join
    -- several matches with newlines, which breaks the glob below.
    inc = inc:gsub("^~", (vim.uv.os_homedir() or "~"))
    inc = inc:gsub("%${?([%w_]+)}?", function(name) return vim.env[name] end)
    if not inc:match("^/") then inc = dir .. "/" .. inc end
    for _, path in ipairs(vim.fn.glob(inc, true, true)) do
      table.insert(paths, vim.fs.normalize(path))
    end
  end
  return paths
end

---Cache of parsed included files: path -> { stamp, stats, includes }.
---Entries are reused while the file's mtime and size are unchanged.
core.file_cache = {}

---@param stat uv.fs_stat.result
function core.file_stamp(stat) return stat.mtime.sec .. ":" .. stat.mtime.nsec .. ":" .. stat.size end

---Buffer identity for a refresh: path and the directory includes resolve against.
function core.buffer_location(bufnr)
  local path = vim.fs.normalize(vim.api.nvim_buf_get_name(bufnr))
  local dir = path ~= "" and vim.fs.dirname(path) or vim.fn.getcwd()
  return path, dir
end

--------------------------------------------------------------------------------
-- Context detection
--------------------------------------------------------------------------------

---Decides what to complete at the end of `before` (the line up to the cursor).
---@param before string
---@return { kind: "account"|"payee"|"commodity", start: integer, typed: string }? start is a 0-indexed byte column
function core.classify(before)
  local first = before:sub(1, 1)

  -- posting line
  if first == " " or first == "\t" then
    local indent = before:match("^%s+")
    local rest = before:sub(#indent + 1)
    if rest:match("^[;#]") then return nil end

    local start = #indent
    local status = rest:match("^[*!]%s+")
    if status then
      start = start + #status
      rest = rest:sub(#status + 1)
    end

    -- Account names end at a tab or two spaces; afterwards comes the amount.
    local sep = rest:find("\t", 1, true) or rest:find("%s%s")
    if sep then
      local amount = rest:sub(sep)
      if amount:find(";", 1, true) then return nil end
      local token = amount:match("[^%s]*$")
      if not token:match('^["%a$€£¥][%a_$€£¥"]*$') and token ~= "" then return nil end
      return { kind = "commodity", start = #before - #token, typed = token }
    end

    -- virtual account brackets are not part of the name
    local bracket = rest:match("^[%(%[]")
    if bracket then
      start = start + 1
      rest = rest:sub(2)
    end
    return { kind = "account", start = start, typed = rest }
  end

  -- transaction header: date, optional status and code, then payee
  if first:match("%d") then
    local date, space = before:match("^(%d[%d%-/%.=]*)(%s+)")
    if not date then return nil end
    local start = #date + #space
    local rest = before:sub(start + 1)
    local status = rest:match("^[*!]%s*")
    if status then
      start = start + #status
      rest = rest:sub(#status + 1)
    end
    local code = rest:match("^%b()%s*")
    if code then
      start = start + #code
      rest = rest:sub(#code + 1)
    end
    if rest:find("[;|]") then return nil end
    return { kind = "payee", start = start, typed = rest }
  end

  -- directives
  local directive, space, rest = before:match("^(%a+)(%s+)(.*)$")
  if directive == "account" then return { kind = "account", start = #directive + #space, typed = rest } end
  if directive == "payee" then return { kind = "payee", start = #directive + #space, typed = rest } end
  if directive == "commodity" then return { kind = "commodity", start = #directive + #space, typed = rest } end

  return nil
end

--------------------------------------------------------------------------------
-- Matching and items
--------------------------------------------------------------------------------

local function split_levels(s) return vim.split(s, ":", { plain = true }) end

---Tier 1: every typed level is a prefix of the matching account level
---(`As:Ba:Ch` -> `Assets:Bank:Checking`). Tier 2: plain substring. 0 = no match.
local function account_tier(account, typed_lower, typed_levels)
  if typed_lower == "" then return 1 end
  local lower = account:lower()
  local levels = split_levels(lower)
  if #typed_levels <= #levels then
    local ok = true
    for i, t in ipairs(typed_levels) do
      if levels[i]:sub(1, #t) ~= t then
        ok = false
        break
      end
    end
    if ok then return 1 end
  end
  if lower:find(typed_lower, 1, true) then return 2 end
  return 0
end

local function text_tier(candidate, typed_lower)
  if typed_lower == "" then return 1 end
  local lower = candidate:lower()
  if lower:sub(1, #typed_lower) == typed_lower then return 1 end
  if lower:find(typed_lower, 1, true) then return 2 end
  return 0
end

---@return table[] items blink.cmp completion items
function core.build_items(found, stats, row, col)
  local typed_lower = found.typed:lower()
  local typed_levels = split_levels(typed_lower)

  local pool, kind, tier_fn
  if found.kind == "account" then
    pool, kind = stats.accounts, core.KIND.Field
    tier_fn = function(name) return account_tier(name, typed_lower, typed_levels) end
  elseif found.kind == "payee" then
    pool, kind = stats.payees, core.KIND.Text
    tier_fn = function(name) return text_tier(name, typed_lower) end
  else
    pool, kind = stats.commodities, core.KIND.Unit
    tier_fn = function(name) return text_tier(name, typed_lower) end
  end

  local range = {
    start = { line = row, character = found.start },
    ["end"] = { line = row, character = col },
  }

  local items = {}
  for name, count in pairs(pool) do
    local tier = tier_fn(name)
    if tier > 0 and name ~= found.typed then
      items[#items + 1] = {
        label = name,
        kind = kind,
        filterText = name,
        insertText = name,
        textEdit = { newText = name, range = range },
        -- better match tier first, then most used, then alphabetical
        sortText = string.format("%d%06d%s", tier, 999999 - math.min(count, 999999), name:lower()),
        labelDetails = count > 0 and { description = count .. "×" } or nil,
      }
    end
  end
  return items
end

--------------------------------------------------------------------------------
-- Refresh bookkeeping and the blink.cmp source
--------------------------------------------------------------------------------

---Called by a backend when a refresh ends. `stats` is nil when it failed or was
---cancelled; the previous snapshot is then kept. Answers requests that were
---waiting for the first snapshot (empty if there still is none, so blink never
---hangs).
function core.finish_refresh(state, tick, stats)
  if stats then state.snapshot = { tick = tick, stats = stats } end
  local waiters = state.waiters
  state.waiters = {}
  local result = state.snapshot and state.snapshot.stats or core.empty_stats()
  for _, waiter in ipairs(waiters) do
    if not waiter.cancelled then waiter.fn(result) end
  end
end

---Builds the blink.cmp source class for a backend.
---@param backend { name: string, refresh: fun(state: table, bufnr: integer, cursor_row: integer, opts: table), on_wipe?: fun(state: table) }
function core.new_source(backend)
  local Source = {}
  Source.__index = Source

  local buffers = {} -- bufnr -> { snapshot?, waiters, plus backend fields }
  local augroup

  function Source.new(opts)
    local self = setmetatable({}, Source)
    self.opts = vim.tbl_deep_extend("force", core.defaults, opts or {})

    if not augroup then
      augroup = vim.api.nvim_create_augroup("blink_cmp_ledger_" .. backend.name, { clear = true })
      vim.api.nvim_create_autocmd("BufWipeout", {
        group = augroup,
        callback = function(args)
          local state = buffers[args.buf]
          buffers[args.buf] = nil
          if state and backend.on_wipe then backend.on_wipe(state) end
        end,
      })
    end

    return self
  end

  function Source:enabled() return vim.tbl_contains(self.opts.filetypes, vim.bo.filetype) end

  -- ":" separates account levels, so typing it should re-open the menu
  function Source:get_trigger_characters() return { ":" } end

  function Source:get_completions(context, callback)
    local row, col = context.pos.row, context.pos.col
    local found = core.classify(context.line:sub(1, col))

    local function respond(items)
      -- the filter depends on text beyond blink's keyword, so ask again on every keystroke
      callback({ is_incomplete_forward = true, is_incomplete_backward = true, items = items })
    end

    if not found then return respond({}) end

    local bufnr = context.bufnr
    local state = buffers[bufnr]
    if not state then
      state = { waiters = {} }
      buffers[bufnr] = state
    end

    -- Start a background refresh if the buffer changed since the last snapshot.
    if not state.snapshot or state.snapshot.tick ~= vim.api.nvim_buf_get_changedtick(bufnr) then
      backend.refresh(state, bufnr, row, self.opts)
    end

    -- Serve the last snapshot right away; it may lag the newest edit by one
    -- refresh, which is not noticeable for names.
    if state.snapshot then return respond(core.build_items(found, state.snapshot.stats, row, col)) end

    -- First request in this buffer: answer once the first refresh completes.
    local waiter = { fn = function(stats) respond(core.build_items(found, stats, row, col)) end }
    table.insert(state.waiters, waiter)
    return function() waiter.cancelled = true end
  end

  ---Drops cached parse results, e.g. after editing an included file outside of nvim.
  function Source:reload()
    core.file_cache = {}
    for _, state in pairs(buffers) do state.snapshot = nil end
  end

  return Source
end

return core
