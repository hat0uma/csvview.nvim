local RowMapper = require("csvview.metrics_row_mapper")
local RowRef = require("csvview.metrics_row")
local Scanner = require("csvview.scan")
local Store = require("csvview.store")
local bit = require("bit")
local buf_reader = require("csvview.buf_reader")
local parallel_scan = require("csvview.parallel_scan")
local scheduler = require("csvview.scheduler")
local width_mod = require("csvview.width")

local band = bit.band
local SINGLE, ML_CONT = Store.SINGLE, Store.ML_CONT
local PLACEHOLDER, TERMINATED = Store.PLACEHOLDER, Store.TERMINATED
local BULK_BATCH_LINES = Store.CAP
local PARALLEL_SLICE_LINES = Store.CAP * 256

local function find_max_row(metrics, col, width)
  local store = metrics._store
  local lnum = 1
  for _, block in ipairs(store.blocks) do
    local bn = block.n
    if block.bnc >= col and block.bmax and block.bmax[col - 1] >= width then
      for i = 0, bn - 1 do
        local cur = lnum + i
        local _, nf, skipped = store:line(cur)
        local local_col = col - skipped
        if local_col > 0 and local_col <= nf then
          local segs, seg_count = metrics:_segments(cur)
          if local_col <= seg_count and segs[local_col - 1].display_width == width then
            return cur
          end
        end
      end
    end
    lnum = lnum + bn
  end
end

---@class CsvView.Metrics
local Metrics = {
  _parallel_slice_lines = PARALLEL_SLICE_LINES,
}
Metrics.__index = Metrics

function Metrics:new(bufnr, opts, parser)
  local store = Store:new(parser:delimiter_length())
  local obj = setmetatable({
    _bufnr = bufnr,
    _opts = opts,
    _parser = parser,
    _store = store,
    _scanner = Scanner.new(opts, parser, bufnr),
    _queue = {},
    _changed = {},
    _callbacks = {},
    _col_max = {},
    _ncols = 0,
    _layout_version = 0,
    _col_views = {},
    _seg_gen = 0,
    _seg_lnum = nil,
    _seg_cache_gen = -1,
    _seg_width_gen = -1,
    _seg_buf = nil,
    _seg_nf = 0,
  }, self)
  obj._mapper = RowMapper:new(store, obj)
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

function Metrics:_get_bptr()
  if self._scanner._allow_memline then
    return buf_reader.get_buf_ptr(self._bufnr)
  end
  return nil
end

function Metrics:_wake()
  if not self._job then
    self._job = scheduler.run(self, { granularity = self._opts.parser.async_chunksize, defer = true })
  end
  self._job:wake()
end

function Metrics:compute_buffer(on_end)
  if self._disposed then
    return
  end
  self._parser:invalidate_cache()
  width_mod.reset()
  local nlines = self._parser:line_count()
  snapshot_before(self)
  self._deleted_through = nil
  self._retained_widths = nil
  self._open_quote_candidate = nil
  self._store:reset(nlines)
  self._col_max = {}
  self._ncols = 0
  self._col_views = {}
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

local function is_boundary(store, lnum)
  local kind, _, _, _, flags = store:line(lnum)
  return not kind or (kind ~= ML_CONT and band(flags, PLACEHOLDER) == 0)
end

function Metrics:update(first, prev_last, last, on_end)
  if self._disposed then
    return
  end
  if self._store.nlines == 0 then
    return self:compute_buffer(on_end)
  end
  local store, queue = self._store, self._queue
  snapshot_before(self)
  self._parser:invalidate_cache()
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
  if store.nlines == 0 and self._parser:line_count() == 1 then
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
  self._open_quote_candidate = self._scanner:scan_single_widths(last, bptr)
end

function Metrics:step(units, budget_ns)
  width_mod.sync_options()
  local queue, store, scanner = self._queue, self._store, self._scanner
  local bptr = self:_get_bptr()
  local total_lines = store.nlines

  -- Notify only if a bulk parse genuinely runs for > 1 second.
  if self._bulk and self._started_at and not self._notified_slow then
    if vim.uv.hrtime() - self._started_at >= 1e9 then
      self._notified_slow = true
      vim.notify("csvview: parsing buffer, please wait...")
    end
  end

  local remaining = math.max(1, units)
  if self._bulk and budget_ns and budget_ns > 0 then
    -- Chunked Pure LuaJIT uv.new_thread parallel pipeline: works for arbitrary file sizes
    -- (including millions of lines) while staying within the scheduler frame budget.
    local realigning = false
    local q = queue[1]
    if parallel_scan.available and not self._skip_parallel and q and store._uniform then
      local avail = q.e - q.s + 1
      if (q.s - 1) % Store.CAP == 0 then
        local is_tail = q.s + avail - 1 == total_lines
        if avail >= parallel_scan.min_lines or (q.orig_s and (is_tail or avail >= Store.CAP)) then
          local slice_rows = math.min(avail, self._parallel_slice_lines)
          if q.s + slice_rows - 1 < total_lines then
            slice_rows = math.floor(slice_rows / Store.CAP) * Store.CAP
          end
          if slice_rows > 0 then
            local scanned, mostly_repaired = parallel_scan.scan_range(
              scanner,
              store,
              bptr,
              q.s,
              slice_rows,
              total_lines,
              self._opts.parser.workers,
              budget_ns
            )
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
          end
        end
      elseif avail >= parallel_scan.min_lines then
        -- Finish just the remainder of this partial block so the next step realigns on Store.CAP.
        local to_boundary = Store.CAP - ((q.s - 1) % Store.CAP)
        remaining = math.max(1, to_boundary)
        realigning = true
      end
    end
    if not realigning and units >= 50 then
      remaining = math.max(remaining, BULK_BATCH_LINES)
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
      next_line = scanner:scan_record(next_line, total_lines, store, bptr, on_open_quote) + 1
    end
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
  local store, scanner = self._store, self._scanner
  local blocks = store.blocks
  local bptr = self:_get_bptr()

  -- Rescan any stale blocks to ensure exact per-block maxima and holder bits.
  local start_lnum = 1
  local ncols = 0
  for _, block in ipairs(blocks) do
    if block.stale then
      scanner:rescan_block_max(block, start_lnum, bptr)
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

  local views = self._col_views
  for c, facade in pairs(views) do
    local w = new_max[c]
    if w == nil or c > ncols then
      views[c] = nil
    else
      facade.max_width = w
    end
  end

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

function Metrics:finish(err)
  self._parser:invalidate_cache()
  self._seg_gen = self._seg_gen + 1
  local widths_changed = false
  if not err then
    widths_changed = self:_recompute_globals()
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
  self._col_views = {}
  self._retained_widths = nil
  self._open_quote_candidate = nil
  self._seg_gen = self._seg_gen + 1
  if self._job and not self._job:is_idle() then
    self._job:cancel()
  else
    self._parser:invalidate_cache()
    self._queue, self._callbacks, self._changed = {}, {}, {}
  end
end

function Metrics:dispose()
  if self._disposed then
    return
  end
  self._disposed = true
  self:clear()
  self._parser, self._job, self._scanner = nil, nil, nil
end

--- On-demand segment parsing for a single line, with 1-entry generation-keyed cache.
---@param lnum integer
---@return ffi.cdata* segs
---@return integer nf
function Metrics:_segments(lnum)
  width_mod.sync_options()
  local width_gen = width_mod.generation()
  if self._seg_lnum == lnum and self._seg_cache_gen == self._seg_gen and self._seg_width_gen == width_gen then
    return self._seg_buf, self._seg_nf
  end
  local kind = self._store:line(lnum)
  if not kind then
    return self._scanner._segs, 0
  end
  local bptr = self:_get_bptr()
  local segs, nf = self._scanner:parse_line_segments(lnum, kind, bptr)
  self._seg_lnum = lnum
  self._seg_cache_gen = self._seg_gen
  self._seg_width_gen = width_gen
  self._seg_buf = segs
  self._seg_nf = nf
  return segs, nf
end

--- Fast-path segment parsing when caller already synced width options and resolved `kind` & `bptr`.
---@param lnum integer
---@param kind integer
---@param bptr ffi.cdata*?
---@return ffi.cdata* segs
---@return integer nf
function Metrics:_segments_fast(lnum, kind, bptr)
  local width_gen = width_mod.generation()
  if self._seg_lnum == lnum and self._seg_cache_gen == self._seg_gen and self._seg_width_gen == width_gen then
    return self._seg_buf, self._seg_nf
  end
  local segs, nf = self._scanner:parse_line_segments(lnum, kind, bptr)
  self._seg_lnum = lnum
  self._seg_cache_gen = self._seg_gen
  self._seg_width_gen = width_gen
  self._seg_buf = segs
  self._seg_nf = nf
  return segs, nf
end

---@class CsvView.Metrics.RowGetOpts
---@field lnum integer?
---@field row_idx integer?

---@param opts CsvView.Metrics.RowGetOpts
---@return CsvView.Metrics.Row?
function Metrics:row(opts)
  assert(opts, "opts is required")
  assert(opts.lnum or opts.row_idx, "opts.lnum or opts.row_idx is required")
  assert(not (opts.lnum and opts.row_idx), "opts.lnum and opts.row_idx are mutually exclusive")
  if opts.lnum then
    if self._store:locate(opts.lnum) then
      return RowRef:new(self._store, opts.lnum, self)
    end
  else
    return self._mapper:get_row_by_row_idx(opts.row_idx)
  end
end

function Metrics:row_count()
  return self._store.nlines
end

function Metrics:line_info(lnum)
  local kind, nf, skipped, aux, flags = self._store:line(lnum)
  if kind then
    return kind, nf, skipped, band(flags, TERMINATED) ~= 0, aux
  end
end

function Metrics:field_bounds(lnum, i)
  if i < 1 or i % 1 ~= 0 then
    return nil
  end
  local kind, nf = self._store:line(lnum)
  if not kind or i > nf then
    return nil
  end
  local segs, count = self:_segments(lnum)
  if i > count then
    return nil
  end
  local seg = segs[i - 1]
  return seg.offset, seg.end_offset, seg.display_width, seg.is_number ~= 0
end

function Metrics:column_width(col)
  return self._col_max[col]
end

function Metrics:layout_version()
  return self._layout_version
end

---@class CsvView.Metrics.Column
---@field max_width integer
---@field max_row integer
---@field dirty boolean

local column_mt = {
  __index = function(column, key)
    if key == "max_row" then
      return find_max_row(column.metrics, column.index, column.max_width)
    end
  end,
}

---@return CsvView.Metrics.Column?
function Metrics:column(col)
  local width = self:column_width(col)
  if width == nil then
    return nil
  end
  local views = self._col_views
  local facade = views[col]
  if not facade then
    facade = setmetatable({ max_width = width, dirty = false, metrics = self, index = col }, column_mt)
    views[col] = facade
  end
  return facade
end

function Metrics:retained_widths()
  return self._retained_widths
end

function Metrics:get_logical_row_range(lnum)
  return self._mapper:get_logical_row_range(lnum)
end

function Metrics:get_logical_row_idx(lnum)
  return self._mapper:physical_to_logical(lnum)
end

function Metrics:get_physical_line_number(row_idx)
  return self._mapper:logical_to_physical(row_idx)
end

function Metrics:get_logical_row_fields(opts)
  local lnum = opts.lnum or self:get_physical_line_number(opts.row_idx)
  if not lnum then
    error(string.format("Invalid lnum or row_idx: lnum=%s, row_idx=%s", opts.lnum, opts.row_idx))
  end
  return self._mapper:get_logical_row_fields(lnum)
end

function Metrics:get_logical_field_by_offet(lnum, offset)
  return self._mapper:get_logical_field_by_offset(lnum, offset)
end

Metrics.get_logical_field_by_offset = Metrics.get_logical_field_by_offet

function Metrics:column_count()
  return self._ncols
end

function Metrics:row_count_logical()
  return self._store.nlines - self._store.ncont
end

return Metrics
