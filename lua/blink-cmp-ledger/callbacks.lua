-- Refresh backend for Neovim 0.12 (no vim.async): plain callbacks.
--
-- Parsing runs in libuv worker threads (vim.uv.new_work): one job for the
-- buffer text, then one per changed or new included file. A counter tracks
-- the outstanding jobs; the snapshot is published when it reaches zero.

local core = require("blink-cmp-ledger.core")

---Runs core.parse_job in a worker thread and calls `cb(result)` on the main loop.
---Falls back to a deferred in-process run if threads are unavailable or disabled.
local function run_job(mode, arg, cb, threaded)
  if threaded and vim.uv.new_work then
    local ok = pcall(function()
      local work = vim.uv.new_work(core.parse_job, function(res) vim.schedule(function() cb(res) end) end)
      work:queue(mode, arg)
    end)
    if ok then return end
  end
  vim.schedule(function() cb(core.parse_job(mode, arg)) end)
end

---Starts a background rebuild of the stats for `bufnr`, unless one is running.
local function refresh(state, bufnr, cursor_row, opts)
  if state.running then return end
  state.running = true

  local tick = vim.api.nvim_buf_get_changedtick(bufnr)
  local path, dir = core.buffer_location(bufnr)

  -- The line being typed holds a half-written name; leave it out so it never
  -- shows up as a candidate for itself.
  local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
  if lines[cursor_row + 1] then lines[cursor_row + 1] = "" end
  local text = table.concat(lines, "\n")

  local total = core.empty_stats()
  local seen = { [path] = true }
  local pending = 1 -- the buffer job

  local function done_one()
    pending = pending - 1
    if pending == 0 then
      state.running = false
      core.finish_refresh(state, tick, total)
    end
  end

  local load
  load = function(includes, from_dir, depth)
    if depth > opts.max_include_depth then return end
    for _, file in ipairs(core.resolve_includes(includes, from_dir)) do
      if not seen[file] then
        seen[file] = true
        local stat = vim.uv.fs_stat(file)
        if stat and stat.type == "file" then
          local stamp = core.file_stamp(stat)
          local entry = core.file_cache[file]
          if entry and entry.stamp == stamp then
            core.merge(total, entry.stats)
            load(entry.includes, vim.fs.dirname(file), depth + 1)
          else
            pending = pending + 1
            run_job("file", file, function(res)
              local stats, file_includes = core.decode(res)
              if stats then
                core.file_cache[file] = { stamp = stamp, stats = stats, includes = file_includes }
                core.merge(total, stats)
                load(file_includes, vim.fs.dirname(file), depth + 1)
              end
              done_one()
            end, opts.threaded)
          end
        end
      end
    end
  end

  run_job("text", text, function(res)
    local stats, includes = core.decode(res)
    if stats then
      core.merge(total, stats)
      load(includes, dir, 1)
    end
    done_one()
  end, opts.threaded)
end

return core.new_source({ name = "callbacks", refresh = refresh })
