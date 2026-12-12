--- Queries over the current metrics snapshot. Callers decide when to flush.
--- Lines are 1-based. Byte columns are 0-based, with exclusive range ends.
local Store = require("csvview.store")

local M = {}

function M.record_range(metrics, lnum)
  local store = metrics._store
  local kind, _, _, aux = store:line(lnum)
  if kind == Store.ML_CONT then
    local first = lnum - aux
    local start_kind, _, _, last_offset = store:line(first)
    if start_kind == Store.ML_START and first + last_offset >= lnum and first + last_offset <= store.nlines then
      return first, first + last_offset
    end
  elseif kind == Store.ML_START then
    if lnum + aux <= store.nlines then
      return lnum, lnum + aux
    end
  elseif kind then
    return lnum, lnum
  end
end

function M.record_field_count(metrics, lnum)
  local _, last = M.record_range(metrics, lnum)
  if not last then
    return 0
  end
  local _, count, skipped = metrics._store:line(last)
  return skipped + count
end

local function segment_bounds(metrics, lnum, index)
  local segs, seg_count = metrics:_segments(lnum)
  if index < 1 or index > seg_count then
    return nil, nil
  end
  local seg = segs[index - 1]
  return seg.offset, seg.end_offset
end

local function logical_field_range(metrics, store, lnum, col, skipped, count, first, last)
  local sr, er = lnum, lnum
  -- A continued field is the first segment on the next line and the last
  -- segment on the previous one. Both bounds are monotone in physical order.
  if col <= skipped + 1 then
    local low, high = first, lnum
    while low < high do
      local mid = math.floor((low + high) / 2)
      local _, nf, offset = store:line(mid)
      if offset + nf < col then
        low = mid + 1
      else
        high = mid
      end
    end
    sr = low
  end
  if col >= skipped + count then
    local low, high = lnum, last
    while low < high do
      local mid = math.floor((low + high + 1) / 2)
      local _, _, offset = store:line(mid)
      if offset >= col then
        high = mid - 1
      else
        low = mid
      end
    end
    er = low
  end
  local _, _, start_offset = store:line(sr)
  local _, _, end_offset = store:line(er)
  local sc, ec = segment_bounds(metrics, sr, col - start_offset)
  if er ~= sr then
    _, ec = segment_bounds(metrics, er, col - end_offset)
  end
  if not sc or not ec then
    return
  end
  return sr, sc, er, ec
end

function M.field_range(metrics, lnum, col_idx)
  if col_idx < 1 or col_idx % 1 ~= 0 then
    return
  end
  local first, last = M.record_range(metrics, lnum)
  if not first then
    return
  end
  local store = metrics._store
  local low, high = first, last
  while low <= high do
    local mid = math.floor((low + high) / 2)
    local _, count, skipped = store:line(mid)
    if col_idx <= skipped then
      high = mid - 1
    elseif col_idx > skipped + count then
      low = mid + 1
    elseif first == last then
      local sc, ec = segment_bounds(metrics, mid, col_idx)
      if not sc or not ec then
        return
      end
      return mid, sc, mid, ec
    else
      return logical_field_range(metrics, store, mid, col_idx, skipped, count, first, last)
    end
  end
end

function M.field_at(metrics, lnum, byte_col)
  local store = metrics._store
  local kind, count, skipped = store:line(lnum)
  if not kind or count == 0 then
    return
  end
  local segs, seg_count = metrics:_segments(lnum)
  local limit = math.min(count, seg_count)
  if limit == 0 then
    return
  end
  local low, high = 1, limit
  -- A delimiter belongs to its preceding field, including a multi-byte one.
  local boundary = byte_col - store.delim_len
  while low < high do
    local mid = math.floor((low + high) / 2)
    if segs[mid - 1].end_offset <= boundary then
      low = mid + 1
    else
      high = mid
    end
  end
  local col_idx = skipped + low
  if kind == Store.SINGLE then
    local seg = segs[low - 1]
    return col_idx, lnum, seg.offset, lnum, seg.end_offset
  end
  local first, last = M.record_range(metrics, lnum)
  if first then
    return col_idx, logical_field_range(metrics, store, lnum, col_idx, skipped, count, first, last)
  end
end

function M.field_outer_range(metrics, lnum, col_idx)
  local sr, sc, er, ec = M.field_range(metrics, lnum, col_idx)
  if not sr then
    return
  end
  local count = M.record_field_count(metrics, lnum)
  if col_idx < count then
    ec = ec + metrics._store.delim_len
  elseif col_idx > 1 then
    sc = sc - metrics._store.delim_len
  end
  return sr, sc, er, ec
end

function M.row_idx(metrics, lnum)
  if lnum >= 1 and lnum % 1 == 0 then
    return metrics._store:physical_to_logical(lnum)
  end
end

function M.lnum(metrics, row_idx)
  return metrics._store:logical_to_physical(row_idx)
end

local function next_record(state, row_idx)
  row_idx = row_idx + state.dir
  local lnum = M.lnum(state.metrics, row_idx)
  if lnum then
    return row_idx, M.record_range(state.metrics, lnum)
  end
end

function M.iter_records(metrics, start_row_idx, dir)
  return next_record, { metrics = metrics, dir = dir }, start_row_idx - dir
end

return M
