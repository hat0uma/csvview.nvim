local RowRef = require("csvview.metrics_row")
local Store = require("csvview.store")

---@class CsvView.RowMapper
local RowMapper = {}
RowMapper.__index = RowMapper

function RowMapper:new(store, metrics)
  return setmetatable({ _store = store, _metrics = metrics }, self)
end

function RowMapper:physical_to_logical(lnum)
  local store = self._store
  lnum = math.max(0, math.floor(lnum))
  if lnum > store.nlines then
    return nil
  end
  if store.ncont == 0 or lnum == 0 then
    return lnum
  end
  local block, slot, index = store:locate(lnum)
  local _, cp = store:prefixes()
  local logical = lnum - cp[index]
  if block.ncont > 0 then
    for i = 0, slot do
      if block.lines[i].kind == Store.ML_CONT then
        logical = logical - 1
      end
    end
  end
  return logical
end

function RowMapper:logical_to_physical(row_idx, skip_comments)
  local store = self._store
  local comments = skip_comments and store.ncomment or 0
  if row_idx < 1 or row_idx > store.nlines - store.ncont - comments or row_idx % 1 ~= 0 then
    return nil
  end
  if store.ncont == 0 and comments == 0 then
    return row_idx
  end
  local lp, cp, mp = store:prefixes()
  local blocks = store.blocks
  local low, high = 1, #blocks
  while low < high do
    local mid = math.floor((low + high + 1) / 2)
    local preceding = lp[mid] - 1 - cp[mid] - (skip_comments and mp[mid] or 0)
    if preceding < row_idx then
      low = mid
    else
      high = mid - 1
    end
  end
  local within = row_idx - (lp[low] - 1 - cp[low] - (skip_comments and mp[low] or 0))
  local block = blocks[low]
  if block.ncont == 0 and (not skip_comments or block.ncomment == 0) then
    return lp[low] + within - 1
  end
  for i = 0, block.n - 1 do
    local kind = block.lines[i].kind
    if kind ~= Store.ML_CONT and (not skip_comments or kind ~= Store.COMMENT) then
      within = within - 1
      if within == 0 then
        return lp[low] + i
      end
    end
  end
end

function RowMapper:get_row_by_row_idx(row_idx)
  local lnum = self:logical_to_physical(row_idx, true)
  if lnum then
    return RowRef:new(self._store, lnum, self._metrics)
  end
end

function RowMapper:get_logical_row_range(lnum)
  return self._store:record_range(lnum)
end

---@alias CsvView.Metrics.LogicalFieldRange { start_row: integer, start_col: integer, end_row: integer, end_col: integer }

function RowMapper:get_logical_row_fields(lnum)
  local store = self._store
  local kind, nf = store:line(lnum)
  if not kind then
    error(string.format("Row not found for lnum=%d", lnum))
  end
  local ranges = {}
  if nf == 0 then
    return ranges
  end
  local first, last = store:record_range(lnum)
  local metrics = self._metrics
  for line = first, last do
    local _, count, skipped = store:line(line)
    if not count then
      error(string.format("Logical row not found for lnum=%d", line))
    end
    if metrics then
      local segs, seg_count = metrics:_segments(line)
      local limit = math.min(count, seg_count)
      for i = 1, limit do
        local col = skipped + i
        local seg = segs[i - 1]
        local range = ranges[col]
        if range then
          range.end_row, range.end_col = line, seg.end_offset
        else
          ranges[col] = { start_row = line, start_col = seg.offset, end_row = line, end_col = seg.end_offset }
        end
      end
    else
      local block, base = store:fields(line)
      if not block then
        error(string.format("Logical row not found for lnum=%d", line))
      end
      local offset = 0
      for i = 1, count do
        local col = skipped + i
        local finish = block.fend[base + i - 1]
        local range = ranges[col]
        if range then
          range.end_row, range.end_col = line, finish
        else
          ranges[col] = { start_row = line, start_col = offset, end_row = line, end_col = finish }
        end
        offset = finish + store.delim_len
      end
    end
  end
  return ranges
end

function RowMapper:get_logical_field_by_offset(lnum, offset)
  local ranges = self:get_logical_row_fields(lnum)
  if #ranges == 0 then
    error(string.format("No fields found for lnum=%d", lnum))
  end
  for i = 2, #ranges do
    local next_field = ranges[i]
    if lnum < next_field.start_row or (lnum == next_field.start_row and offset < next_field.start_col) then
      return i - 1, ranges[i - 1]
    end
  end
  return #ranges, ranges[#ranges]
end

return RowMapper
