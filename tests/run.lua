-- Headless tests for blink-cmp-ledger. Runs every backend this Neovim supports
-- (callbacks always, async when vim.async exists).
--
--   nvim --headless --clean -l tests/run.lua

local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")
vim.opt.runtimepath:prepend(root)

local failures, passed = 0, 0
local function check(name, got, want)
  local ok = vim.deep_equal(got, want)
  if ok then
    passed = passed + 1
  else
    failures = failures + 1
    print(("FAIL %s\n  want %s\n  got  %s"):format(name, vim.inspect(want), vim.inspect(got)))
  end
end

--------------------------------------------------------------------------------
-- Fixtures
--------------------------------------------------------------------------------

local dir = vim.fn.tempname()
vim.fn.mkdir(dir .. "/sub", "p")
vim.fn.writefile({
  "; hledger style",
  "include sub/*.journal",
  "commodity 1.000,00 EUR",
  "payee Spar Markt",
  "",
  "2026-12-01 * (42) Rewe | weekly shop  ; note",
  "    Expenses:Food:Groceries      12.50 EUR",
  "    Assets:Bank:Checking",
  "12-02 Netflix",
  "    (Budget:Fun)    $15",
  '    Expenses:Subscriptions       "AAPL 2026" 3 @ $10',
  "", -- the fake cursor sits here, so no fixture line gets blanked
}, dir .. "/main.journal")
vim.fn.writefile({
  "account Assets:Cash on hand",
  "2026/12/03 ! Bakery",
  "  Expenses:Food:Bread    3 EUR",
  "  Assets:Cash on hand",
}, dir .. "/sub/more.journal")
vim.fn.writefile({
  "2026/12/05 * Landlord",
  "    Expenses:Rent         $1000.00",
  "    Assets:Bank:Savings",
  "",
}, dir .. "/t.ledger")

--------------------------------------------------------------------------------
-- Parser unit checks
--------------------------------------------------------------------------------

local core = require("blink-cmp-ledger.core")
do
  local stats, includes = core.decode(core.parse_job("text", "2026-01-01 * X | note\n    A:B  1 EUR\n    A:B  2 EUR\n    C:D\n"))
  check("parse: accounts", stats.accounts, { ["A:B"] = 2, ["C:D"] = 1 })
  check("parse: payee strips note", stats.payees, { X = 1 })
  check("parse: commodities", stats.commodities, { EUR = 2 })
  check("parse: no includes", includes, {})
  check("parse: unreadable file", core.decode(core.parse_job("file", dir .. "/missing")), nil)
end

--------------------------------------------------------------------------------
-- Source scenarios, per backend
--------------------------------------------------------------------------------

local function labels(response)
  local out = {}
  for _, item in ipairs(response.items) do out[#out + 1] = item.label end
  table.sort(out)
  return out
end

local function run_backend(module)
  local src = require(module).new({})

  local function ask(line)
    local bufnr = vim.api.nvim_get_current_buf()
    local row = vim.api.nvim_buf_line_count(bufnr) - 1
    local got
    src:get_completions({ bufnr = bufnr, line = line, pos = { row = row, col = #line } }, function(r) got = r end)
    vim.wait(3000, function() return got ~= nil end, 2)
    return got and labels(got) or "TIMEOUT"
  end

  local function open(file)
    vim.cmd.edit(vim.fn.fnameescape(dir .. "/" .. file))
    vim.bo.filetype = "ledger"
  end

  local tag = module .. ": "
  open("main.journal")
  check(tag .. "level prefixes", ask("    As:Ba:Ch"), { "Assets:Bank:Checking" })
  check(tag .. "substring", ask("    Chec"), { "Assets:Bank:Checking" })
  check(tag .. "all accounts incl. include", ask("    "), {
    "Assets:Bank:Checking", "Assets:Cash on hand", "Budget:Fun",
    "Expenses:Food:Bread", "Expenses:Food:Groceries", "Expenses:Subscriptions",
  })
  check(tag .. "name with space", ask("    Assets:Cash o"), { "Assets:Cash on hand" })
  check(tag .. "virtual posting", ask("    (Budget:F"), { "Budget:Fun" })
  check(tag .. "status marker", ask("    * Exp:F"), { "Expenses:Food:Bread", "Expenses:Food:Groceries" })
  check(tag .. "payee", ask("2026-12-08 * Rew"), { "Rewe" })
  check(tag .. "all payees", ask("2026-12-08 "), { "Bakery", "Netflix", "Rewe", "Spar Markt" })
  check(tag .. "hledger short date", ask("12-08 Net"), { "Netflix" })
  check(tag .. "after | nothing", ask("2026-12-08 Rewe | no"), {})
  check(tag .. "date nothing", ask("2026-12-08"), {})
  check(tag .. "commodity", ask("    Expenses:Food    12.50 EU"), { "EUR" })
  check(tag .. "digits nothing", ask("    Expenses:Food    12.50"), {})
  check(tag .. "comment nothing", ask("    ; Exp"), {})
  check(tag .. "account directive", ask("account As"), { "Assets:Bank:Checking", "Assets:Cash on hand" })
  check(tag .. "commodity directive", ask("commodity "), { "$", "AAPL 2026", "EUR" })
  check(tag .. "payee directive", ask("payee Sp"), { "Spar Markt" })

  open("t.ledger")
  check(tag .. "ledger file", ask("    Ass"), { "Assets:Bank:Savings" })

  -- an included file created later shows up once a refresh has run
  open("main.journal")
  local new_file = dir .. "/sub/new-" .. module:gsub("%W", "") .. ".journal"
  vim.fn.writefile({ "account Assets:Brokerage" }, new_file)
  vim.api.nvim_buf_set_lines(0, 0, 1, false, { "; edited" })
  ask("    Assets:Bro") -- starts the refresh
  local seen = vim.wait(3000, function() return vim.deep_equal(ask("    Assets:Bro"), { "Assets:Brokerage" }) end, 20)
  check(tag .. "new included file picked up", seen, true)
  vim.fn.delete(new_file)

  -- wiping a buffer mid-refresh must not raise
  vim.api.nvim_buf_set_lines(0, 0, 1, false, { "; edited again" })
  ask("    A")
  local ok = pcall(vim.cmd, "bwipeout!")
  vim.wait(200)
  check(tag .. "wipe during refresh", ok, true)
end

local backends = { "blink-cmp-ledger.callbacks" }
if vim.async then table.insert(backends, "blink-cmp-ledger.async") end
for _, module in ipairs(backends) do run_backend(module) end
check("init picks backend", require("blink-cmp-ledger") == require(backends[#backends]), true)

vim.fn.delete(dir, "rf")
print(("%d passed, %d failed (backends: %s)"):format(passed, failures, table.concat(backends, ", ")))
os.exit(failures == 0 and 0 or 1)
