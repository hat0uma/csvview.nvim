--- Boundary reconciliation and slow-row folding for speculative parallel CSV scanning.
---
--- Pairs with `csvview.parser.boundary_predictor` (entry speculation) and `csvview.parser.worker` (parallel body):
--- validates each block's speculated starting quote state in file order, stitches cross-block
--- multiline records, repairs mis-speculated or forced-repair blocks via the exact `Parser`,
--- and folds display widths for rows deferred by workers (`slow_rows`).

local Store = require("csvview.store")

local CAP = Store.CAP
local ML_CONT = Store.ML_CONT

---@class CsvView.BoundaryReconciler.State
---@field spec_inq table<integer, integer> 0-based block_idx -> speculated start quote state (0 or 1)
---@field end_inq table<integer, integer> 0-based block_idx -> ending quote state (0 or 1)
---@field prefix_rows table<integer, integer> 0-based block_idx -> leading lines belonging to an open quote
---@field suffix_start table<integer, integer> 0-based block_idx -> first row index of trailing cross-block record
---@field force_repair table<integer, boolean> 0-based block_idx -> true if block must be scanned on main thread
---@field slow_rows table<integer, integer[]> 0-based block_idx -> 0-based row slots requiring main-thread width scan

local M = {}

--- Create an empty reconciliation state table for one parallel slice.
---@return CsvView.BoundaryReconciler.State
function M.new_state()
  return {
    spec_inq = {},
    end_inq = {},
    prefix_rows = {},
    suffix_start = {},
    force_repair = {},
    slow_rows = {},
  }
end

--- Compute exact display widths on the main thread for rows flagged in `slow_rows` and fold into `store`.
---@param parser CsvView.Parser
---@param store CsvView.Store
---@param store_block_idx integer 1-based block index in `store`
---@param block_start integer 1-based first line number of the block
---@param rows integer[]? 0-based row indices within the block
---@param buf_ptr ffi.cdata*?
local function fold_slow_rows(parser, store, store_block_idx, block_start, rows, buf_ptr)
  if not rows then
    return
  end
  for idx = 1, #rows do
    local slot = rows[idx]
    local lnum = block_start + slot
    local kind, _, col_offset = store:line(lnum)
    if kind then
      local widths, field_count = parser:scan_line_widths(lnum, kind == ML_CONT, buf_ptr)
      if widths ~= nil and field_count > 0 then
        store:fold_block_widths(store_block_idx, slot, col_offset, widths, 0, field_count)
      end
    end
  end
end

--- Scan `[from_lnum, to_lnum]` sequentially via `Parser:scan_record` and return the final committed line number.
---@param parser CsvView.Parser
---@param store CsvView.Store
---@param buf_ptr ffi.cdata*?
---@param from_lnum integer
---@param to_lnum integer
---@param total_lines integer
---@return integer last_lnum
local function repair_lines(parser, store, buf_ptr, from_lnum, to_lnum, total_lines)
  local cur_lnum = from_lnum
  while cur_lnum <= to_lnum do
    cur_lnum = parser:scan_record(cur_lnum, total_lines, store, buf_ptr) + 1
  end
  return cur_lnum - 1
end

--- Reconcile speculative block boundaries in file order, stitching cross-block multiline records,
--- recovering from mis-speculations or `max_lookahead` truncations, and resolving `slow_rows`.
---@param parser CsvView.Parser
---@param store CsvView.Store
---@param buf_ptr ffi.cdata*?
---@param first_block_idx integer 1-based Store block index of `block_idx = 0`
---@param start_lnum integer 1-based starting line of the slice
---@param nrows integer number of rows in the slice
---@param num_blocks integer number of Store blocks covered by the slice
---@param total_lines integer total line count of the buffer
---@param state CsvView.BoundaryReconciler.State
---@return integer scanned_lines
---@return boolean mostly_missed
function M.reconcile(parser, store, buf_ptr, first_block_idx, start_lnum, nrows, num_blocks, total_lines, state)
  local slice_end = start_lnum + nrows - 1
  local repaired_end = start_lnum - 1
  local prev_open_start = nil ---@type integer?
  local misses = 0

  for block_idx = 0, num_blocks - 1 do
    local store_block_idx = first_block_idx + block_idx
    local block_start = start_lnum + block_idx * CAP
    local block_end = math.min(slice_end, block_start + CAP - 1)
    local need_open = prev_open_start ~= nil
    local guessed_open = state.spec_inq[block_idx] == 1
    local next_open = state.end_inq[block_idx] == 1 and (block_start + state.suffix_start[block_idx]) or nil

    if state.force_repair[block_idx] then
      misses = misses + 1
      local from = prev_open_start or math.max(block_start, repaired_end + 1)
      repaired_end = repair_lines(parser, store, buf_ptr, from, block_end, total_lines)
      prev_open_start = nil
    elseif repaired_end >= block_start then
      -- An earlier repaired multiline record spilled into this block.
      if guessed_open and block_start + state.prefix_rows[block_idx] - 1 == repaired_end then
        fold_slow_rows(parser, store, store_block_idx, block_start, state.slow_rows[block_idx], buf_ptr)
        prev_open_start = next_open
      else
        misses = misses + 1
        repaired_end = repair_lines(parser, store, buf_ptr, repaired_end + 1, block_end, total_lines)
        store:mark_block_stale(store_block_idx)
        prev_open_start = nil
      end
    elseif need_open ~= guessed_open then
      misses = misses + 1
      store:reset_block(store_block_idx)
      repaired_end = repair_lines(parser, store, buf_ptr, prev_open_start or block_start, block_end, total_lines)
      prev_open_start = nil
    elseif prev_open_start ~= nil then
      -- Speculation hit on an open multiline boundary: stitch only the single boundary record.
      local rec_end = parser:scan_record(prev_open_start, total_lines, store, buf_ptr)
      local expected_end = block_start + state.prefix_rows[block_idx] - 1
      if rec_end ~= expected_end then
        misses = misses + 1
        repaired_end = repair_lines(parser, store, buf_ptr, rec_end + 1, block_end, total_lines)
        store:mark_block_stale(store_block_idx)
        prev_open_start = nil
      else
        fold_slow_rows(parser, store, store_block_idx, block_start, state.slow_rows[block_idx], buf_ptr)
        prev_open_start = next_open
      end
    else
      -- Speculation hit on a clean boundary: zero lines to re-parse.
      fold_slow_rows(parser, store, store_block_idx, block_start, state.slow_rows[block_idx], buf_ptr)
      prev_open_start = next_open
    end
  end

  if prev_open_start ~= nil then
    local rec_end = parser:scan_record(prev_open_start, total_lines, store, buf_ptr)
    if rec_end > repaired_end then
      repaired_end = rec_end
    end
  end

  local mostly_missed = num_blocks >= 8 and misses * 4 > num_blocks * 3
  return math.max(nrows, repaired_end - start_lnum + 1), mostly_missed
end

return M
