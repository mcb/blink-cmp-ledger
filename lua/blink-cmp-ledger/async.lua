-- Refresh backend for Neovim 0.13+, built on vim.async.
--
--   * One vim.async task per refresh. Parsing still runs in libuv worker
--     threads (vim.uv.new_work): vim.async tasks are coroutines on the main
--     thread and cannot run CPU work in parallel, threads can. The task just
--     awaits the worker instead of nesting callbacks.
--   * The buffer is copied in chunks with async.sleep(0) in between, so even
--     on very large journals no single step blocks typing for long.
--     (async.checkpoint() would not help: it does not yield to the event loop.)
--   * Included files are stat'ed with non-blocking vim.uv.fs_stat and parsed
--     concurrently, one child task per file. The parent task finishes only
--     once all children have, so no hand-written pending counters.
--   * Wiping a buffer closes its refresh task, which cancels the children.

local async = vim.async
assert(async, "blink-cmp-ledger.async needs vim.async (Neovim 0.13+); use blink-cmp-ledger.callbacks")

local core = require("blink-cmp-ledger.core")

--------------------------------------------------------------------------------
-- Awaitable building blocks
--------------------------------------------------------------------------------

---libuv callbacks run in a "fast" context where most of the Neovim API is
---off-limits; hop back onto the main loop before touching it again.
local function leave_fast_event()
  if vim.in_fast_event() then async.await(vim.schedule) end
end

---Parses journal text ("text") or a file path ("file") in a worker thread.
---A queued uv work request cannot be cancelled, so this is not closable: if the
---task is closed meanwhile, the result is simply dropped.
local parse_in_thread = async.wrap(3, function(mode, arg, callback)
  local work = vim.uv.new_work(core.parse_job, function(res) vim.schedule(function() callback(res) end) end)
  work:queue(mode, arg)
end)

local function parse(mode, arg, threaded)
  if threaded and vim.uv.new_work then return parse_in_thread(mode, arg) end
  async.sleep(0) -- still yield once, so a refresh never runs inside the request
  return core.parse_job(mode, arg)
end

---@return uv.fs_stat.result?
local function stat(path)
  local _, st = async.await(2, vim.uv.fs_stat, path)
  leave_fast_event()
  return st
end

---Copies the buffer text in chunks, yielding to the event loop between them.
---The line under the cursor (a half-typed name) is left out. Lines changed while
---copying may end up mixed; that only nudges counts, and the snapshot carries
---the tick from the start, so the next request refreshes again anyway.
---@return string? text nil if the buffer went away
local function read_buffer(bufnr, cursor_row, chunk_lines)
  local parts = {}
  local first = 0
  while true do
    if not vim.api.nvim_buf_is_valid(bufnr) then return nil end
    local count = vim.api.nvim_buf_line_count(bufnr)
    if first >= count then break end
    local last = math.min(first + chunk_lines, count)
    local lines = vim.api.nvim_buf_get_lines(bufnr, first, last, false)
    if cursor_row >= first and cursor_row < last then lines[cursor_row - first + 1] = "" end
    parts[#parts + 1] = table.concat(lines, "\n")
    first = last
    if first < count then async.sleep(0) end
  end
  return table.concat(parts, "\n")
end

--------------------------------------------------------------------------------
-- Refresh task
--------------------------------------------------------------------------------

---Body of a refresh task. Returns the changedtick it started from and the stats.
local function build(bufnr, cursor_row, opts)
  local tick = vim.api.nvim_buf_get_changedtick(bufnr)
  local path, dir = core.buffer_location(bufnr)

  local text = read_buffer(bufnr, cursor_row, opts.chunk_lines)
  if not text then error("closed", 0) end -- buffer wiped while copying

  local total = core.empty_stats()
  local stats, includes = core.decode(parse("text", text, opts.threaded))
  if not stats then return tick, total end
  core.merge(total, stats)

  local seen = { [path] = true }

  -- One child task per included file. Children run concurrently once this task
  -- reaches its next await (or returns), and it completes only after all of
  -- them, including nested includes started by the children themselves.
  local function load(list, from_dir, depth)
    if depth > opts.max_include_depth then return end
    for _, file in ipairs(core.resolve_includes(list, from_dir)) do
      if not seen[file] then
        seen[file] = true
        async.run(function()
          local st = stat(file)
          if not st or st.type ~= "file" then return end
          local stamp = core.file_stamp(st)

          local entry = core.file_cache[file]
          if not entry or entry.stamp ~= stamp then
            local file_stats, file_includes = core.decode(parse("file", file, opts.threaded))
            if not file_stats then return end -- unreadable: skip, don't fail the refresh
            entry = { stamp = stamp, stats = file_stats, includes = file_includes }
            core.file_cache[file] = entry
          end

          core.merge(total, entry.stats)
          load(entry.includes, vim.fs.dirname(file), depth + 1)
        end)
      end
    end
  end

  load(includes, dir, 1)
  return tick, total
end

---Starts a refresh for `bufnr` unless one is already running.
local function refresh(state, bufnr, cursor_row, opts)
  if state.task and not state.task:completed() then return end

  local task = async.run("blink-cmp-ledger refresh", build, bufnr, cursor_row, opts)
  state.task = task

  task:on_complete(function(err, tick, stats)
    if state.task == task then state.task = nil end
    if err and not tostring(err):match("closed") then -- closing is normal (buffer wiped)
      vim.notify_once("blink-cmp-ledger: refresh failed: " .. tostring(err), vim.log.levels.WARN)
    end
    core.finish_refresh(state, tick, not err and stats or nil)
  end)
end

return core.new_source({
  name = "async",
  refresh = refresh,
  on_wipe = function(state)
    if state.task then state.task:close() end
  end,
})
