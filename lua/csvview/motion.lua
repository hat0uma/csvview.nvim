--- CSV motions over explicit coordinates and already-computed metrics.
local Store = require("csvview.store")
local query = require("csvview.query")

local M = {}

local function wrap_column(metrics, row_idx, col_idx, delta)
  local direction = delta > 0 and 1 or -1
  local rest = math.abs(delta)
  while true do
    local lnum = query.lnum(metrics, row_idx)
    if not lnum then
      return row_idx, col_idx
    end
    local count = query.record_field_count(metrics, lnum)
    if rest > 0 then
      local next_col = col_idx + direction
      if next_col < 1 or next_col > count then
        local step = next_col < 1 and -1 or 1
        local next_row = row_idx + step
        local next_lnum = query.lnum(metrics, next_row)
        if not next_lnum then
          return row_idx, step == 1 and count or col_idx
        end
        row_idx = next_row
        local next_count = query.record_field_count(metrics, next_lnum)
        if next_count > 0 then
          col_idx = step == 1 and 1 or next_count
          rest = rest - 1
        end
      else
        col_idx = next_col
        rest = rest - 1
      end
    elseif count == 0 or col_idx == 0 then
      return row_idx, 0
    elseif col_idx ~= count then
      return row_idx, col_idx
    else
      -- A trailing empty field has no following delimiter to land on.
      local sr, sc, er, ec = query.field_range(metrics, lnum, col_idx)
      if sr ~= er or sc ~= ec then
        return row_idx, col_idx
      end
      rest = 1
    end
  end
end

function M.move(metrics, row_idx, col_idx, drow, dcol, col_wrap)
  local direction = drow > 0 and 1 or -1
  for _ = 1, math.abs(drow) do
    local destination
    for next_row, first in query.iter_records(metrics, row_idx + direction, direction) do
      if query.record_field_count(metrics, first) >= col_idx then
        destination = next_row
        break
      end
    end
    if not destination then
      break
    end
    row_idx = destination
  end

  if col_wrap then
    return wrap_column(metrics, row_idx, col_idx, dcol)
  end
  return row_idx, col_idx + dcol
end

function M.anchor(metrics, row_idx, col_idx, anchor_kind, _opts)
  local lnum = query.lnum(metrics, row_idx)
  if not lnum then
    return
  end
  local count = query.record_field_count(metrics, lnum)
  if count == 0 then
    return lnum, 0
  end

  local sr, sc, er, ec = query.field_range(metrics, lnum, math.min(math.max(col_idx, 1), count))
  if anchor_kind == "start" then
    return sr, sc
  end
  local empty = sr == er and sc == ec
  return er, math.max(0, ec - (empty and 0 or 1))
end

---@class CsvView.Cursor
---@field kind "field" | "comment" | "empty_line" Cursor kind
---@field pos [integer,integer?] 1-based [row, col] csv coordinates
---@field anchor? CsvView.CursorAnchor
---@field text? string

---@alias CsvView.CursorAnchor "start" | "end" | "delimiter" | "inside"

local function cursor_info(metrics, bufnr, lnum, byte_col)
  local row_idx = query.row_idx(metrics, lnum)
  local kind, count = metrics:line_info(lnum)
  if not kind or not row_idx then
    return
  end
  if kind == Store.COMMENT then
    return { kind = "comment", pos = { row_idx } }
  end
  if count == 0 then
    return { kind = "empty_line", pos = { row_idx } }
  end

  local col_idx, sr, sc, er, ec = query.field_at(metrics, lnum, byte_col)
  if not col_idx then
    return
  end
  local lines = vim.api.nvim_buf_get_text(bufnr, sr - 1, sc, er - 1, ec, {})
  local anchor = "inside"
  if lnum == er and byte_col >= ec then
    anchor = "delimiter"
  elseif lnum == sr and byte_col == sc then
    anchor = "start"
  elseif lnum == er then
    local last_line = lines[#lines]
    local offset = sr == er and byte_col - sc or byte_col
    if vim.fn.charidx(last_line, offset) == vim.fn.charidx(last_line, #last_line) - 1 then
      anchor = "end"
    end
  end
  return { kind = "field", pos = { row_idx, col_idx }, anchor = anchor, text = table.concat(lines, "\n") }
end

---@return CsvView.Cursor
function M.cursor_info(metrics, bufnr, lnum, byte_col)
  local cursor = cursor_info(metrics, bufnr, lnum, byte_col)
  if not cursor then
    error("Cursor is out of bounds.")
  end
  return cursor
end

local function field_motion(metrics, cursor, delta, anchor, opts)
  local row, col = M.move(metrics, cursor.pos[1], cursor.pos[2] or 1, 0, delta, not opts or opts.col_wrap ~= false)
  return M.anchor(metrics, row, col, anchor, opts)
end

function M.next_field_start(metrics, _, lnum, byte_col, opts)
  local row = query.row_idx(metrics, lnum)
  if not row then
    return
  end
  local col = query.field_at(metrics, lnum, byte_col) or 1
  row, col = M.move(metrics, row, col, 0, 1, not opts or opts.col_wrap ~= false)
  return M.anchor(metrics, row, col, "start", opts)
end

function M.prev_field_start(metrics, bufnr, lnum, byte_col, opts)
  local cursor = cursor_info(metrics, bufnr, lnum, byte_col)
  if not cursor then
    return
  end
  local delta = 0
  if cursor.kind ~= "field" or cursor.anchor == "start" or (cursor.anchor == "delimiter" and #cursor.text == 0) then
    delta = -1
  end
  return field_motion(metrics, cursor, delta, "start", opts)
end

function M.next_field_end(metrics, bufnr, lnum, byte_col, opts)
  local cursor = cursor_info(metrics, bufnr, lnum, byte_col)
  if not cursor then
    return
  end
  local delta = 0
  if
    cursor.kind ~= "field"
    or cursor.anchor == "end"
    or cursor.anchor == "delimiter"
    or (cursor.anchor == "start" and vim.fn.charidx(cursor.text, #cursor.text) == 1)
  then
    delta = 1
  end
  return field_motion(metrics, cursor, delta, "end", opts)
end

function M.prev_field_end(metrics, bufnr, lnum, byte_col, opts)
  local cursor = cursor_info(metrics, bufnr, lnum, byte_col)
  if not cursor then
    return
  end
  local delta = cursor.anchor == "delimiter" and #cursor.text > 0 and 0 or -1
  return field_motion(metrics, cursor, delta, "end", opts)
end

return M
