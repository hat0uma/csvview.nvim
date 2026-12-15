local Store = require("csvview.store")
local bit = require("bit")
local parallel = require("csvview.parser.parallel")
local scheduler = require("csvview.scheduler")
local width_mod = require("csvview.width")

local band = bit.band
local SINGLE, ML_CONT = Store.SINGLE, Store.ML_CONT
local PLACEHOLDER, TERMINATED = Store.PLACEHOLDER, Store.TERMINATED
local BULK_BATCH_LINES = Store.CAP
local PARALLEL_SLICE_LINES = Store.CAP * 256

--- Inclusive line interval.
---@class CsvView.Metrics.Range
---@field s integer
---@field e integer
---@field orig_s? integer Where `s` started before the scan advanced it

---@class CsvView.Metrics.UpdateFlags
---@field widths_changed boolean
---@field changed CsvView.Metrics.Range[]

---@alias CsvView.Metrics.Callback fun(err: string?, flags: CsvView.Metrics.UpdateFlags)

---@class CsvView.Metrics: CsvView.Scheduler.Task
---@field _bufnr integer
---@field _opts CsvView.InternalOptions
---@field _parser CsvView.Parser Cleared by dispose(); every entry point returns early after that.
---@field _store CsvView.Store
---@field _queue CsvView.Metrics.Range[] Dirty intervals still to scan, sorted
---@field _changed CsvView.Metrics.Range[] Intervals committed since the last finish()
---@field _callbacks CsvView.Metrics.Callback[]
---@field _col_max table<integer, integer>
---@field _ncols integer
---@field _layout_version integer
---@field _parallel_slice_lines integer
---@field _job? CsvView.Scheduler.Job
---@field _disposed? boolean
---@field _bulk? boolean
---@field _skip_parallel? boolean
---@field _started_at? number
---@field _notified_slow? boolean
---@field _deleted_through? integer
---@field _open_quote_candidate? integer[]
---@field _retained_widths? table<integer, integer>
---@field _retained_before? table<integer, integer>
---@field _before_max? table<integer, integer>
---@field _before_ncols? integer
---@field _seg_gen integer
---@field _seg_lnum? integer
---@field _seg_cache_gen integer
---@field _seg_width_gen integer
---@field _seg_buf ffi.cdata*
---@field _seg_nf integer
local Metrics = {
  _parallel_slice_lines = PARALLEL_SLICE_LINES,
}
Metrics.__index = Metrics

---@param bufnr integer
---@param opts CsvView.InternalOptions
---@param parser CsvView.Parser
---@return CsvView.Metrics
function Metrics:new(bufnr, opts, parser)
  local store = Store:new(parser._delim_len)
  local obj = setmetatable({
    _bufnr = bufnr,
    _opts = opts,
    _parser = parser,
    _store = store,
    _queue = {},
    _changed = {},
    _callbacks = {},
    _col_max = {},
    _ncols = 0,
    _layout_version = 0,
    _seg_gen = 0,
    _seg_lnum = nil,
    _seg_cache_gen = -1,
    _seg_width_gen = -1,
    _seg_buf = parser._segs,
    _seg_nf = 0,
  }, self)
  return obj
end

local function range_starts_before(a, b)
  return a.s < b.s
end

-- Keep inclusive intervals sorted, clipped, and coalesced.
local function merge_ranges(ranges, nlines)
  table.sort(ranges, range_starts_before)
  local n = 0
  for _, range in ipairs(ranges) do
    local s, e = math.max(range.s, 1), math.min(range.e, nlines)
    if s <= e then
      local prev = ranges[n]
      if prev and prev.e + 1 >= s then
        prev.e = math.max(prev.e, e)
      else
        n = n + 1
        range.s, range.e = s, e
        ranges[n] = range
      end
    end
  end
  for i = n + 1, #ranges do
    ranges[i] = nil
  end
end

local function add_callback(metrics, on_end)
  if on_end then
    local callbacks = metrics._callbacks
    callbacks[#callbacks + 1] = on_end
  end
end

local function snapshot_before(metrics)
  if not metrics._before_max then
    local snap = {}
    local col_max = metrics._col_max
    for c = 1, metrics._ncols do
      snap[c] = col_max[c]
    end
    metrics._before_max = snap
    metrics._before_ncols = metrics._ncols
    metrics._retained_before = metrics._retained_widths
  end
end

function Metrics:_wake()
  if not self._job then
    self._job = scheduler.run(self, { granularity = self._opts.parser.async_chunksize, defer = true })
  end
  self._job:wake()
end

---@param on_end? CsvView.Metrics.Callback
function Metrics:compute_buffer(on_end)
  if self._disposed then
    return
  end
  self._parser.reader:invalidate()
  width_mod.reset()
  local nlines = self._parser.reader:line_count()
  snapshot_before(self)
  self._deleted_through = nil
  self._retained_widths = nil
  self._open_quote_candidate = nil
  self._store:reset(nlines)
  self._col_max = {}
  self._ncols = 0
  self._seg_gen = self._seg_gen + 1
  self._queue = nlines > 0 and { { s = 1, e = nlines } } or {}
  self._changed = {}
  self._bulk = true
  self._skip_parallel = false
  self._started_at = vim.uv.hrtime()
  self._notified_slow = false
  add_callback(self, on_end)
  self:_wake()
end

-- Within an already dirty interval record offsets may still describe the
-- pre-splice buffer. Its boundaries cover that whole affected record.
---@param lnum integer
---@return integer first
---@return integer last
function Metrics:_record_range_before_edit(lnum)
  for _, interval in ipairs(self._queue) do
    if lnum < interval.s then
      break
    end
    if lnum <= interval.e then
      return interval.s, interval.e
    end
  end
  return self._store:record_range(lnum)
end

--- Compact the blocks that sequential scanning just finished. The last block counts as finished
--- only when its final row was scanned or the queued range is complete; otherwise the next step
--- continues in it and would fail the check again.
---@param store CsvView.Store
---@param first integer first scanned line
---@param last integer last scanned line
---@param range_done boolean the queued range has been fully scanned
local function compact_scanned_blocks(store, first, last, range_done)
  if last < first then
    return
  end
  local _, _, first_index = store:locate(first)
  local last_block, last_slot, last_index = store:locate(last)
  if not first_index or not last_block then
    return
  end
  if not range_done and last_slot < last_block.n - 1 then
    last_index = last_index - 1
  end
  for index = first_index, last_index do
    store:compact_block(index)
  end
end

local function is_boundary(store, lnum)
  local kind, _, _, _, flags = store:line(lnum)
  return not kind or (kind ~= ML_CONT and band(flags, PLACEHOLDER) == 0)
end

--- Arguments follow nvim_buf_attach's on_lines: 0-based `first`, exclusive `prev_last` and `last`.
---@param first integer
---@param prev_last integer
---@param last integer
---@param on_end? CsvView.Metrics.Callback
function Metrics:update(first, prev_last, last, on_end)
  if self._disposed then
    return
  end
  if self._store.nlines == 0 then
    return self:compute_buffer(on_end)
  end
  local store, queue = self._store, self._queue
  snapshot_before(self)
  self._parser.reader:invalidate()
  self._seg_gen = self._seg_gen + 1

  local old_n = store.nlines
  local delta = last - prev_last
  local s, e = first + 1, math.max(last, first + 1)
  if old_n > 0 then
    s = self:_record_range_before_edit(math.min(first + 1, old_n))
    local _, old_end = self:_record_range_before_edit(math.min(math.max(first + 1, prev_last), old_n))
    e = math.max(e, old_end + delta)
  end
  local comments = self._opts.parser.comment_lines
  if comments and first < comments + math.max(delta, 0) then
    e = math.max(e, comments + math.max(delta, 0))
  end

  self._deleted_through = delta < 0 and last or nil
  self._retained_widths = nil
  self._open_quote_candidate = nil
  self._bulk = false
  if delta > 0 then
    store:insert_placeholders(prev_last + 1, delta)
  elseif delta < 0 then
    store:remove(last + 1, -delta)
  end
  -- Deleting every line can report an empty replacement even though Neovim
  -- keeps one physical, empty line in the buffer.
  if store.nlines == 0 and self._parser.reader:line_count() == 1 then
    store:insert_placeholders(1, 1)
  end
  -- The collapse line or comment boundary may fall inside an old record.
  -- Include its tail so later edits never follow offsets through dirty lines.
  while store:line(e + 1) == ML_CONT do
    e = e + 1
  end

  local changed = self._changed
  local active = queue[1]
  if active and active.orig_s and active.s > active.orig_s then
    changed[#changed + 1] = { s = active.orig_s, e = active.s - 1 }
    active.orig_s = nil
  end
  -- Preserve the already-committed portions on either side of the splice.
  for i = #changed, 1, -1 do
    local range = changed[i]
    if range.s > prev_last then
      range.s, range.e = range.s + delta, range.e + delta
    elseif range.e > first then
      if range.e > prev_last then
        changed[#changed + 1] = { s = last + 1, e = range.e + delta }
      end
      range.e = first
    end
  end
  merge_ranges(changed, store.nlines)

  local pending = {}
  for _, range in ipairs(queue) do
    if range.e <= first then
      pending[#pending + 1] = range
    elseif range.s > prev_last then
      range.s, range.e = range.s + delta, range.e + delta
      pending[#pending + 1] = range
    else
      s = math.min(s, range.s)
      e = math.max(e, range.e > prev_last and range.e + delta or last)
    end
  end
  pending[#pending + 1] = { s = s, e = e }
  merge_ranges(pending, store.nlines)
  self._queue = pending
  add_callback(self, on_end)
  self:_wake()
end

---@param first integer
---@param last integer
---@param terminated boolean
---@param bptr ffi.cdata*?
function Metrics:_check_open_quote_eof(first, last, terminated, bptr)
  local deleted_through = self._deleted_through
  if not deleted_through or terminated or last <= deleted_through or last ~= self._store.nlines then
    return
  end
  if last - first ~= self._opts.parser.max_lookahead then
    return
  end
  local kind = self._store:line(last)
  if kind ~= SINGLE then
    return
  end
  self._open_quote_candidate = self._parser:scan_single_widths(last, bptr)
end

-- Neovim measures tabs and wide characters using the current window. Match the
-- attached view even during initial parsing, before attach sets 'nowrap'.
---@generic T
---@param fn fun(): T
---@return T
local function measure_nowrap(fn)
  if not vim.wo.wrap then
    return fn()
  end
  vim.api.nvim_command("noautocmd setlocal nowrap")
  local ok, result = pcall(fn)
  vim.api.nvim_command("noautocmd setlocal wrap")
  if not ok then
    error(result, 0)
  end
  return result
end

---@generic T
---@param fn fun(): T
---@return T
function Metrics:with_context(fn)
  local bufnr = self._parser.reader.bufnr
  if bufnr and bufnr ~= vim.api.nvim_get_current_buf() then
    return vim.api.nvim_buf_call(bufnr, function()
      return measure_nowrap(fn)
    end)
  end
  return measure_nowrap(fn)
end

---@param units integer
---@param budget_ns? number
---@return boolean done
function Metrics:step(units, budget_ns)
  width_mod.sync_options()

  -- Notify only if a bulk parse genuinely runs for > 1 second.
  if self._bulk and self._started_at and not self._notified_slow then
    if vim.uv.hrtime() - self._started_at >= 1e9 then
      self._notified_slow = true
      vim.notify("csvview: parsing buffer, please wait...")
    end
  end

  local queue, store, parser = self._queue, self._store, self._parser
  local total_lines = parser.reader:line_count()
  if total_lines ~= store.nlines then
    -- A missed splice invalidates both pending ranges and committed rows.
    -- Rebuild on the active job before either scanner reads memline.
    self:compute_buffer()
    return false
  end
  local bptr = parser.reader:buf_ptr()
  local remaining = math.max(1, units)
  if self._bulk and budget_ns and budget_ns > 0 then
    -- Bulk scans cover the whole buffer. Use the original size for the threshold:
    -- q.orig_s is set after any sequential step, even if no pool was started.
    if units >= 50 then
      remaining = math.max(remaining, BULK_BATCH_LINES)
    end
    local q = queue[1]
    if
      q
      and total_lines >= parallel.min_lines
      and parallel.available
      and not self._skip_parallel
      and store:is_uniform()
    then
      local offset = (q.s - 1) % Store.CAP
      local available = q.e - q.s + 1
      if offset == 0 then
        local rows = math.min(available, self._parallel_slice_lines)
        if rows < available then
          rows = rows - rows % Store.CAP
        end
        local scanned, mostly_repaired =
          parallel.scan_range(parser, store, bptr, q.s, rows, total_lines, self._opts.parser.workers, budget_ns)
        if mostly_repaired then
          self._skip_parallel = true
        end
        if scanned and scanned > 0 then
          q.orig_s = q.orig_s or q.s
          q.s = q.s + scanned
          if q.s > q.e then
            self._changed[#self._changed + 1] = { s = q.orig_s, e = q.s - 1 }
            table.remove(queue, 1)
          end
          return #queue == 0
        end
      elseif available >= parallel.min_lines then
        -- A multiline record crossed the slice boundary. Finish just this partial block.
        remaining = Store.CAP - offset
      end
    end
  end

  local on_open_quote = nil
  if self._deleted_through then
    on_open_quote = function(first, last, terminated)
      self:_check_open_quote_eof(first, last, terminated, bptr)
    end
  end

  while queue[1] and remaining > 0 do
    local q = queue[1]
    local start = q.s
    q.orig_s = q.orig_s or start
    local chunk_end = math.min(start + remaining - 1, q.e)
    local next_line = start
    while next_line <= chunk_end do
      next_line = parser:scan_record(next_line, total_lines, store, bptr, on_open_quote) + 1
    end
    compact_scanned_blocks(store, start, next_line - 1, next_line > q.e)
    q.s = next_line
    remaining = remaining - (next_line - start)

    -- A record can consume the start of several later dirty intervals.
    while queue[2] and queue[2].s <= next_line do
      q.e = math.max(q.e, queue[2].e)
      table.remove(queue, 2)
    end
    if next_line > q.e then
      if is_boundary(store, next_line) then
        self._changed[#self._changed + 1] = { s = q.orig_s, e = next_line - 1 }
        table.remove(queue, 1)
      else
        -- If the new record split an old one, cover the remaining stale
        -- continuations before yielding. A later edit can then restart at q.s.
        q.e = next_line
        while not is_boundary(store, q.e + 1) do
          q.e = q.e + 1
        end
        while queue[2] and queue[2].s <= q.e + 1 do
          q.e = math.max(q.e, queue[2].e)
          table.remove(queue, 2)
        end
      end
    end
  end
  return #queue == 0
end

function Metrics:_recompute_globals()
  local store, parser = self._store, self._parser
  local blocks = store.blocks
  local bptr = self._parser.reader:buf_ptr()

  -- Rescan any stale blocks to ensure exact per-block maxima and holder bits.
  local start_lnum = 1
  local ncols = 0
  for _, block in ipairs(blocks) do
    if block.stale then
      parser:rescan_block_max(block, start_lnum, bptr)
    end
    if block.bnc > ncols then
      ncols = block.bnc
    end
    start_lnum = start_lnum + block.n
  end

  local new_max = {}
  for c = 1, ncols do
    new_max[c] = -1
  end
  for _, block in ipairs(blocks) do
    local bnc = block.bnc
    if bnc > 0 then
      local bmax = block.bmax
      ---@cast bmax -nil `bnc > 0` means the block has allocated its maxima
      for c = 1, bnc do
        local w = bmax[c - 1]
        if w > new_max[c] then
          new_max[c] = w
        end
      end
    end
  end
  for c = 1, ncols do
    if new_max[c] < 0 then
      new_max[c] = nil
    end
  end

  self._col_max = new_max
  self._ncols = ncols

  local before_max = self._before_max
  local before_ncols = self._before_ncols or 0
  local widths_changed = ncols ~= before_ncols
  if not widths_changed and before_max then
    for c = 1, ncols do
      if new_max[c] ~= before_max[c] then
        widths_changed = true
        break
      end
    end
  end
  if widths_changed then
    self._layout_version = self._layout_version + 1
  end

  local candidate = self._open_quote_candidate
  if candidate then
    local retained
    for c, w in ipairs(candidate) do
      if w > (new_max[c] or -1) then
        retained = retained or {}
        retained[c] = w
      end
    end
    self._retained_widths = retained
  end

  return widths_changed or not vim.deep_equal(self._retained_before, self._retained_widths)
end

---@param err? string
function Metrics:finish(err)
  self._parser.reader:invalidate()
  self._seg_gen = self._seg_gen + 1
  local widths_changed = false
  if not err then
    widths_changed = self:with_context(function()
      return self:_recompute_globals()
    end)
  end
  local callbacks, changed, started_at, notified_slow =
    self._callbacks, self._changed, self._started_at, self._notified_slow
  merge_ranges(changed, self._store.nlines)
  local flags = { widths_changed = widths_changed, changed = changed }
  self._before_max, self._before_ncols, self._retained_before = nil, nil, nil
  self._queue, self._callbacks, self._changed = {}, {}, {}
  self._bulk, self._deleted_through, self._open_quote_candidate = nil, nil, nil
  self._started_at, self._notified_slow = nil, nil
  local callback_error
  for _, callback in ipairs(callbacks) do
    local ok, failure = pcall(callback, err, flags)
    if not ok then
      callback_error = callback_error or failure
    end
  end
  if not err and notified_slow and started_at then
    vim.notify(string.format("csvview: parsing buffer done in %d[ms]", (vim.uv.hrtime() - started_at) / 1e6))
  end
  if callback_error then
    error(callback_error)
  end
end

function Metrics:flush()
  if self._job then
    self._job:flush()
  end
end

function Metrics:is_dirty()
  return #self._queue > 0 or (self._job ~= nil and not self._job:is_idle())
end

--- Clear computed metrics and cancel pending work while keeping the instance reusable.
function Metrics:clear()
  if not self._parser then
    return
  end
  self._store:reset()
  if self._ncols > 0 then
    self._layout_version = self._layout_version + 1
  end
  self._col_max = {}
  self._ncols = 0
  self._retained_widths = nil
  self._open_quote_candidate = nil
  self._seg_gen = self._seg_gen + 1
  if self._job and not self._job:is_idle() then
    self._job:cancel()
  else
    self._parser.reader:invalidate()
    self._queue, self._callbacks, self._changed = {}, {}, {}
  end
end

function Metrics:dispose()
  if self._disposed then
    return
  end
  self._disposed = true
  self:clear()
  ---@diagnostic disable-next-line: assign-type-mismatch
  self._parser, self._job = nil, nil
end

--- On-demand segment parsing for a single line, with 1-entry generation-keyed cache.
---@param lnum integer
---@param kind? integer Pass with bptr when width options have already been synced.
---@param bptr? ffi.cdata*
---@return ffi.cdata* segs
---@return integer nf
function Metrics:_segments(lnum, kind, bptr)
  if kind == nil then
    -- Standalone queries do not have the renderer's bounds check.
    if lnum > self._parser.reader:line_count() then
      return self._parser._segs, 0
    end
    width_mod.sync_options()
  end
  local width_gen = width_mod.generation()
  if self._seg_lnum == lnum and self._seg_cache_gen == self._seg_gen and self._seg_width_gen == width_gen then
    return self._seg_buf, self._seg_nf
  end
  local segs ---@type ffi.cdata*
  local nf ---@type integer
  if kind == nil then
    kind = self._store:line(lnum)
    if not kind then
      return self._parser._segs, 0
    end
    segs = self:with_context(function()
      local line_segs, count = self._parser:parse_line_segments(lnum, kind, self._parser.reader:buf_ptr())
      nf = count
      return line_segs
    end)
  else
    segs, nf = self._parser:parse_line_segments(lnum, kind, bptr)
  end
  self._seg_lnum = lnum
  self._seg_cache_gen = self._seg_gen
  self._seg_width_gen = width_gen
  self._seg_buf = segs
  self._seg_nf = nf
  return segs, nf
end

---@param lnum integer
---@return integer? kind nil when `lnum` is out of range
---@return integer nf
---@return integer skipped
---@return boolean terminated
---@return integer aux
function Metrics:line_info(lnum)
  local kind, nf, skipped, aux, flags = self._store:line(lnum)
  if kind then
    return kind, nf, skipped, band(flags, TERMINATED) ~= 0, aux
  end
  ---@diagnostic disable-next-line: missing-return-value
  return nil
end

function Metrics:column_width(col)
  return self._col_max[col]
end

function Metrics:layout_version()
  return self._layout_version
end

function Metrics:retained_widths()
  return self._retained_widths
end

function Metrics:column_count()
  return self._ncols
end

function Metrics:row_count_logical()
  return self._store.nlines - self._store.ncont
end

return Metrics
