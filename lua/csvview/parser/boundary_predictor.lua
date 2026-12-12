--- Predict whether a worker block starts inside a quoted field.
local lexer = require("csvview.parser.lexer")
local CLS_ASCII, CLS_DELIM, CLS_QUOTE, CLS_END = lexer.CLS_ASCII, lexer.CLS_DELIM, lexer.CLS_QUOTE, lexer.CLS_END
local is_packed_comment = lexer.is_packed_comment

local M = {}

--- Probe record structure without measuring display widths.
---@param cls ffi.cdata* uint8_t[256]
---@param data ffi.cdata* const uint8_t*
---@param pos integer 0-based byte offset of line start
---@param quote_byte integer
---@param in_quote boolean
---@return integer field_count field count on this line
---@return boolean in_quote_out quote state at end of line
---@return integer next_pos byte offset of next line
function M.probe_line_struct(cls, data, pos, quote_byte, in_quote)
  local i = pos
  local field_count = 0
  if not in_quote and data[i] == 0 then
    return 0, false, i + 1
  end
  while true do
    local char_class = cls[data[i]]
    while char_class == CLS_ASCII do
      i = i + 1
      char_class = cls[data[i]]
    end
    if char_class == CLS_END then
      return field_count + 1, in_quote, i + 1
    elseif in_quote then
      if char_class == CLS_QUOTE then
        if data[i + 1] == quote_byte then
          i = i + 2
        else
          in_quote = false
          i = i + 1
        end
      else
        i = i + 1
      end
    elseif char_class == CLS_DELIM then
      field_count = field_count + 1
      i = i + 1
    elseif char_class == CLS_QUOTE then
      in_quote = true
      i = i + 1
    else
      i = i + 1
    end
  end
end

local probe_line_struct = M.probe_line_struct

--- Score how well parsing up to 3 records starting outside quotes at `(row, pos)` matches `expected_ncols`.
---@param cls ffi.cdata*
---@param data ffi.cdata*
---@param row integer
---@param pos integer
---@param nrows integer
---@param start_lnum integer
---@param comment_lines integer
---@param comment_buf ffi.cdata*?
---@param num_comments integer
---@param quote_byte integer
---@param max_lookahead integer
---@param expected_ncols integer
---@return integer score
local function score_outside(
  cls,
  data,
  row,
  pos,
  nrows,
  start_lnum,
  comment_lines,
  comment_buf,
  num_comments,
  quote_byte,
  max_lookahead,
  expected_ncols
)
  local score = 0
  local records_scored = 0
  while row < nrows and records_scored < 3 do
    if is_packed_comment(data, pos, start_lnum + row, comment_lines, comment_buf, num_comments) then
      while data[pos] ~= 0 do
        pos = pos + 1
      end
      pos = pos + 1
      row = row + 1
    else
      local field_count, in_quote, next_pos = probe_line_struct(cls, data, pos, quote_byte, false)
      pos = next_pos
      row = row + 1
      if field_count > 0 then
        if not in_quote then
          records_scored = records_scored + 1
          score = score + (field_count == expected_ncols and 2 or -1)
        else
          local total_cols = field_count
          local depth = 0
          local terminated = true
          while in_quote do
            if depth >= max_lookahead or row >= nrows then
              terminated = false
              break
            end
            local cont_fields, still_in_quote, cont_next_pos = probe_line_struct(cls, data, pos, quote_byte, true)
            pos = cont_next_pos
            row = row + 1
            depth = depth + 1
            total_cols = total_cols + (cont_fields - 1)
            in_quote = still_in_quote
          end
          records_scored = records_scored + 1
          score = score + ((terminated and total_cols == expected_ncols) and 2 or -1)
        end
      end
    end
  end
  return score
end

--- Speculate initial quote state at the start of a block (`0` = outside quote, `1` = inside quote).
--- When `speculated_in_quote == 1`, `start_row` and `start_pos` advance past the speculated open-quote prefix
--- so the caller starts scanning at the first full record boundary inside the block.
---@param cls ffi.cdata* uint8_t[256]
---@param data ffi.cdata* const uint8_t*
---@param nrows integer
---@param start_lnum integer
---@param comment_lines integer
---@param comment_buf ffi.cdata*?
---@param num_comments integer
---@param quote_byte integer
---@param max_lookahead integer
---@param expected_ncols integer
---@return integer speculated_in_quote `0` (outside quote) or `1` (inside quote)
---@return integer start_row 0-based row index to begin scanning
---@return integer start_pos 0-based byte offset of `start_row`
function M.predict_start(
  cls,
  data,
  nrows,
  start_lnum,
  comment_lines,
  comment_buf,
  num_comments,
  quote_byte,
  max_lookahead,
  expected_ncols
)
  if start_lnum == 1 or expected_ncols <= 0 then
    return 0, 0, 0
  end
  if not is_packed_comment(data, 0, start_lnum, comment_lines, comment_buf, num_comments) then
    local first_fields, first_in_quote = probe_line_struct(cls, data, 0, quote_byte, false)
    if not first_in_quote and first_fields == expected_ncols then
      return 0, 0, 0
    end
  end

  local score_outside_start = score_outside(
    cls,
    data,
    0,
    0,
    nrows,
    start_lnum,
    comment_lines,
    comment_buf,
    num_comments,
    quote_byte,
    max_lookahead,
    expected_ncols
  )
  local prefix_row, prefix_pos, in_quote = 0, 0, true
  while prefix_row < nrows and prefix_row <= max_lookahead do
    local _, still_in_quote, next_pos = probe_line_struct(cls, data, prefix_pos, quote_byte, true)
    prefix_pos = next_pos
    prefix_row = prefix_row + 1
    if not still_in_quote then
      in_quote = false
      break
    end
  end
  if in_quote then
    return 0, 0, 0
  end
  local score_inside_start = score_outside(
    cls,
    data,
    prefix_row,
    prefix_pos,
    nrows,
    start_lnum,
    comment_lines,
    comment_buf,
    num_comments,
    quote_byte,
    max_lookahead,
    expected_ncols
  )
  if score_inside_start > score_outside_start then
    return 1, prefix_row, prefix_pos
  end
  return 0, 0, 0
end

return M
