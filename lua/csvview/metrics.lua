local ffi = require("ffi")
local band = require("bit").band
local ColumnStats = require("csvview.metrics_column")
local RowMapper = require("csvview.metrics_row_mapper")
local RowRef = require("csvview.metrics_row")
local Store = require("csvview.store")
local scheduler = require("csvview.scheduler")
local strings = require("csvview.strings")
local byte = string.byte

local COMMENT, SINGLE, ML_START, ML_CONT = Store.COMMENT, Store.SINGLE, Store.ML_START, Store.ML_CONT
local PLACEHOLDER, TERMINATED = Store.PLACEHOLDER, Store.TERMINATED
local fields_t = ffi.typeof([[
  struct {
    uint32_t offset;
    uint32_t end_offset;
    uint32_t display_width;
    uint8_t is_number;
  }[?]
]])
local FIELD_CAPACITY = 256

---@class CsvView.MetricsBuilder: CsvView.Parser.Handler
local Builder = {}
Builder.__index = Builder

function Builder:new(metrics)
  return setmetatable({
    metrics = metrics,
    fields = fields_t(FIELD_CAPACITY),
    counts = {},
    capacity = FIELD_CAPACITY,
  }, self)
end

-- Update the buckets before replacing the underlying segments. Unchanged
-- widths don't leave and re-enter the histogram on an ordinary content edit.
local function update_columns(metrics, lnum, skipped, fields, offset, nf)
  local store, stats = metrics._store, metrics._columns
  local block, i = store:locate(lnum)
  local line = block.lines[i]
  local old_nf = line.nf
  local old_base, old_skipped = line.fbase, line.skipped
  local wide = band(line.flags, Store.HAS_WIDE) ~= 0
  local shared = old_skipped == skipped and math.min(old_nf, nf) or 0
  for j = 0, shared - 1 do
    local old = Store.width(block, old_base + j, wide)
    local new = fields[offset + j].display_width
    if old ~= new then
      stats:add(skipped + j + 1, new)
      stats:remove(skipped + j + 1, old)
    end
  end
  for j = shared, nf - 1 do
    stats:add(skipped + j + 1, fields[offset + j].display_width)
  end
  for j = shared, old_nf - 1 do
    stats:remove(old_skipped + j + 1, Store.width(block, old_base + j, wide))
  end
end

function Builder:on_comment(lnum)
  local metrics = self.metrics
  update_columns(metrics, lnum, 0, nil, 0, 0)
  metrics._store:commit_line(lnum, COMMENT, 0, 0, false, nil, 0, 0)
end

function Builder:on_record_start(lnum)
  self.first = lnum
  self.used = 0
end

function Builder:on_field(_, lnum, line, offset, end_offset)
  local width = end_offset - offset
  local numeric_candidate = width > 0 and byte(line, offset + 1) <= 0x39
  for i = offset + 1, end_offset do
    local b = byte(line, i)
    if b < 0x20 or b >= 0x7f then
      width = strings.display_width(line, offset, end_offset)
      numeric_candidate = true
      break
    end
  end
  local numeric = numeric_candidate and strings.is_number(line, offset, end_offset)
  local used = self.used
  if used == self.capacity then
    self.capacity = self.capacity * 2
    local grown = fields_t(self.capacity)
    ffi.copy(grown, self.fields, ffi.sizeof(self.fields))
    self.fields = grown
  end
  local field = self.fields[used]
  field.offset, field.end_offset, field.display_width = offset, end_offset, width
  field.is_number = numeric and 1 or 0
  self.used = used + 1
  local row = lnum - self.first
  self.counts[row] = (self.counts[row] or 0) + 1
end

local function find_max_row(store, col, width)
  local lnum = 1
  for _, block in ipairs(store.blocks) do
    for i = 0, block.n - 1 do
      local line = block.lines[i]
      local local_col = col - line.skipped
      if local_col > 0 and local_col <= line.nf then
        local wide = band(line.flags, Store.HAS_WIDE) ~= 0
        if Store.width(block, line.fbase + local_col - 1, wide) == width then
          return lnum
        end
      end
      lnum = lnum + 1
    end
  end
end

-- Preserve the legacy rendering padding when a deletion makes an open quote
-- absorb the last record at the lookahead limit.
local function retain_open_quote_widths(metrics, first, last, terminated)
  local deleted_through = metrics._deleted_through
  if not deleted_through or terminated or last <= deleted_through or last ~= metrics._store.nlines then
    return
  end
  if last - first ~= metrics._opts.parser.max_lookahead then
    return
  end
  local store, stats = metrics._store, metrics._columns
  local kind = store:line(last)
  if kind ~= SINGLE then
    return
  end
  local block, base, nf, wide = store:fields(last)
  for col = 1, nf do
    local width = Store.width(block, base + col - 1, wide)
    if width == stats.max[col] and stats:width_count(col, width) == 1 then
      metrics._retained_widths = metrics._retained_widths or {}
      metrics._retained_widths[col] = width
    end
  end
end

function Builder:on_record_end(first, last, terminated)
  local metrics, fields, counts = self.metrics, self.fields, self.counts
  retain_open_quote_widths(metrics, first, last, terminated)
  local offset, skipped = 0, 0
  for lnum = first, last do
    local relative = lnum - first
    local nf = counts[relative] or 0
    local kind, aux = SINGLE, 0
    if first ~= last then
      if relative == 0 then
        kind, aux = ML_START, last - first
      else
        kind, aux = ML_CONT, relative
      end
    end
    update_columns(metrics, lnum, skipped, fields, offset, nf)
    metrics._store:commit_line(lnum, kind, aux, skipped, terminated, fields, offset, nf)
    counts[relative] = nil
    offset = offset + nf
    skipped = skipped + math.max(nf - 1, 0)
  end
end

---@class CsvView.Metrics
local Metrics = {}
Metrics.__index = Metrics

function Metrics:new(bufnr, opts, parser)
  local store = Store:new(parser:delimiter_length())
  local obj = setmetatable({
    _bufnr = bufnr,
    _opts = opts,
    _parser = parser,
    _store = store,
    _columns = ColumnStats:new(),
    _mapper = RowMapper:new(store),
    _queue = {},
    _changed = {},
    _callbacks = {},
  }, self)
  obj._builder = Builder:new(obj)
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
  local nlines = self._parser:line_count()
  if not self._version_before then
    self._version_before, self._retained_before = self:layout_version(), self._retained_widths
  end
  self._deleted_through, self._retained_widths = nil, nil
  self._store:reset(nlines)
  self._columns:reset()
  self._builder.counts = {}
  self._queue = nlines > 0 and { { s = 1, e = nlines } } or {}
  self._changed = {}
  self._bulk = true
  add_callback(self, on_end)
  if (nlines - 1) / self._opts.parser.async_chunksize > 1000 and not self._started_at then
    self._started_at = vim.uv.hrtime()
    vim.notify("csvview: parsing buffer, please wait...")
  end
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
  if not self._version_before then
    self._version_before, self._retained_before = self:layout_version(), self._retained_widths
  end
  self._parser:invalidate_cache()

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
  if delta > 0 then
    store:insert_placeholders(prev_last + 1, delta)
  elseif delta < 0 then
    for lnum = last + 1, prev_last do
      update_columns(self, lnum, 0, nil, 0, 0)
    end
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

function Metrics:step(units)
  local queue, store = self._queue, self._store
  local parser, builder = self._parser, self._builder
  local remaining = math.max(1, units)
  while queue[1] and remaining > 0 do
    local q = queue[1]
    local start = q.s
    q.orig_s = q.orig_s or start
    local chunk_end = math.min(start + remaining - 1, q.e)
    local next_line = start
    while next_line <= chunk_end do
      next_line = parser:parse_record(next_line, builder) + 1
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

function Metrics:finish(err)
  self._parser:invalidate_cache()
  if self._bulk and not err then
    self._store:shrink_to_fit()
  end
  if self._builder and self._builder.capacity > FIELD_CAPACITY then
    self._builder.fields = fields_t(FIELD_CAPACITY)
    self._builder.capacity = FIELD_CAPACITY
  end
  local callbacks, changed, started_at = self._callbacks, self._changed, self._started_at
  merge_ranges(changed, self._store.nlines)
  local widths_changed = self._version_before ~= self:layout_version()
    or not vim.deep_equal(self._retained_before, self._retained_widths)
  local flags = { widths_changed = widths_changed, changed = changed }
  self._retained_before = nil
  self._queue, self._callbacks, self._changed = {}, {}, {}
  self._version_before, self._bulk, self._deleted_through, self._started_at = nil, nil, nil, nil
  local callback_error
  for _, callback in ipairs(callbacks) do
    local ok, failure = pcall(callback, err, flags)
    if not ok then
      callback_error = callback_error or failure
    end
  end
  if not err and started_at then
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
  self._columns:reset()
  self._retained_widths = nil
  self._builder.counts = {}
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
  self._parser, self._job, self._builder = nil, nil, nil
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
      return RowRef:new(self._store, opts.lnum)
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
  return self._store:field(lnum, i)
end

function Metrics:column_width(col)
  return self._columns.max[col]
end

function Metrics:layout_version()
  return self._columns.version
end

---@class CsvView.Metrics.Column
---@field max_width integer
---@field max_row integer
---@field dirty boolean

local column_mt = {
  __index = function(column, key)
    if key == "max_row" then
      return find_max_row(column.store, column.index, column.max_width)
    end
  end,
}

---@return CsvView.Metrics.Column?
function Metrics:column(col)
  local width = self:column_width(col)
  if width == nil then
    return nil
  end
  local stats = self._columns
  local facade = stats.views[col]
  if not facade then
    facade = setmetatable({ max_width = width, dirty = false, store = self._store, index = col }, column_mt)
    stats.views[col] = facade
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
  return self._columns.ncols
end

function Metrics:row_count_logical()
  return self._store.nlines - self._store.ncont
end

return Metrics
