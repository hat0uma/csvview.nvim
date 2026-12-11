--- Pure LuaJIT speculative start-state oracle (csveee-style 2-state record arity scoring)
--- and shared byte-classification / comment-prefix helpers for parallel CSV workers.
--- No `vim` dependency; safe to `require` directly inside `vim.uv.new_thread` workers.

local bit = require("bit")

local bor, lshift = bit.bor, bit.lshift

---@class CsvView.ScanOracle
local M = {}

-- Byte classification table values (`uint8_t[256]`) shared between oracle and scanner.
M.CLS_ASCII = 0 -- printable ASCII (not delimiter, quote, or NUL)
M.CLS_DELIM = 1 -- single-byte field delimiter
M.CLS_QUOTE = 2 -- quote byte (higher priority than delimiter when equal)
M.CLS_WIDE = 3 -- control byte (< 0x20) or non-ASCII (>= 0x7F)
M.CLS_END = 4 -- NUL line terminator (0x00)

local CLS_ASCII = M.CLS_ASCII
local CLS_DELIM = M.CLS_DELIM
local CLS_QUOTE = M.CLS_QUOTE
local CLS_WIDE = M.CLS_WIDE
local CLS_END = M.CLS_END

--- Populate a 256-entry byte classification table for single-byte `delim` and `quote`.
--- Quote takes precedence over delimiter to match `Parser:parse_record`.
---@param cls ffi.cdata* uint8_t[256]
---@param delim integer
---@param quote integer
function M.fill_cls(cls, delim, quote)
  for b = 0, 255 do
    if b == 0 then
      cls[b] = CLS_END
    elseif b == quote then
      cls[b] = CLS_QUOTE
    elseif b == delim then
      cls[b] = CLS_DELIM
    elseif b < 0x20 or b >= 0x7F then
      cls[b] = CLS_WIDE
    else
      cls[b] = CLS_ASCII
    end
  end
end

--- Check whether the NUL-terminated line at `data[pos..]` starts with any packed comment prefix.
--- `comment_buf` encodes `ncomments` entries as `[len_lo, len_hi, bytes...]`.
---@param data ffi.cdata* const uint8_t*
---@param pos integer 0-based byte offset of line start
---@param comment_buf ffi.cdata*? const uint8_t*
---@param ncomments integer
---@return boolean
function M.match_comment_prefixes(data, pos, comment_buf, ncomments)
  ---@cast comment_buf -nil
  local offset = 0
  for _ = 1, ncomments do
    local plen = bor(comment_buf[offset], lshift(comment_buf[offset + 1], 8))
    offset = offset + 2
    local match = true
    for j = 0, plen - 1 do
      local db = data[pos + j]
      if db == 0 or db ~= comment_buf[offset + j] then
        match = false
        break
      end
    end
    if match then
      return true
    end
    offset = offset + plen
  end
  return false
end

--- Structure-only line scan (no display-width calculation) for the speculative start-state oracle.
---@param cls ffi.cdata* uint8_t[256]
---@param data ffi.cdata* const uint8_t*
---@param pos integer 0-based byte offset of line start
---@param quote integer
---@param in_quote boolean
---@return integer nf field count on this line
---@return boolean in_quote_out quote state at end of line
---@return integer next_pos byte offset of next line
function M.probe_line_struct(cls, data, pos, quote, in_quote)
  local i = pos
  local nf = 0
  if not in_quote and data[i] == 0 then
    return 0, false, i + 1
  end
  while true do
    local k = cls[data[i]]
    while k == CLS_ASCII do
      i = i + 1
      k = cls[data[i]]
    end
    if k == CLS_END then
      return nf + 1, in_quote, i + 1
    elseif in_quote then
      if k == CLS_QUOTE then
        if data[i + 1] == quote then
          i = i + 2
        else
          in_quote = false
          i = i + 1
        end
      else
        i = i + 1
      end
    elseif k == CLS_DELIM then
      nf = nf + 1
      i = i + 1
    elseif k == CLS_QUOTE then
      in_quote = true
      i = i + 1
    else
      i = i + 1
    end
  end
end

local match_comment_prefixes = M.match_comment_prefixes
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
---@param ncomments integer
---@param quote integer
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
  ncomments,
  quote,
  max_lookahead,
  expected_ncols
)
  local score = 0
  local recs = 0
  while row < nrows and recs < 3 do
    if
      (comment_lines > 0 and start_lnum + row <= comment_lines)
      or (ncomments > 0 and data[pos] ~= 0 and match_comment_prefixes(data, pos, comment_buf, ncomments))
    then
      while data[pos] ~= 0 do
        pos = pos + 1
      end
      pos = pos + 1
      row = row + 1
    else
      local nf, inq, npos = probe_line_struct(cls, data, pos, quote, false)
      pos = npos
      row = row + 1
      if nf > 0 then
        if not inq then
          recs = recs + 1
          score = score + (nf == expected_ncols and 2 or -1)
        else
          local tot_cols = nf
          local depth = 0
          local term = true
          while inq do
            if depth >= max_lookahead or row >= nrows then
              term = false
              break
            end
            local nf_k, still_inq, np = probe_line_struct(cls, data, pos, quote, true)
            pos = np
            row = row + 1
            depth = depth + 1
            tot_cols = tot_cols + (nf_k - 1)
            inq = still_inq
          end
          recs = recs + 1
          score = score + ((term and tot_cols == expected_ncols) and 2 or -1)
        end
      end
    end
  end
  return score
end

--- Speculate initial quote state at the start of a block (`0` = outside quote, `1` = inside quote).
--- When `spec_inq == 1`, `start_row` and `start_pos` advance past the speculated open-quote prefix
--- so the caller starts scanning at the first full record boundary inside the block.
---@param cls ffi.cdata* uint8_t[256]
---@param data ffi.cdata* const uint8_t*
---@param nrows integer
---@param start_lnum integer
---@param comment_lines integer
---@param comment_buf ffi.cdata*?
---@param ncomments integer
---@param quote integer
---@param max_lookahead integer
---@param expected_ncols integer
---@return integer spec_inq `0` (outside quote) or `1` (inside quote)
---@return integer start_row 0-based row index to begin scanning
---@return integer start_pos 0-based byte offset of `start_row`
function M.speculate_start(
  cls,
  data,
  nrows,
  start_lnum,
  comment_lines,
  comment_buf,
  ncomments,
  quote,
  max_lookahead,
  expected_ncols
)
  if start_lnum == 1 or expected_ncols <= 0 then
    return 0, 0, 0
  end
  local is_cmt0 = (comment_lines > 0 and start_lnum <= comment_lines)
    or (ncomments > 0 and data[0] ~= 0 and match_comment_prefixes(data, 0, comment_buf, ncomments))
  if not is_cmt0 then
    local nf0, inq0 = probe_line_struct(cls, data, 0, quote, false)
    if not inq0 and nf0 == expected_ncols then
      return 0, 0, 0
    end
  end

  local s0 = score_outside(
    cls,
    data,
    0,
    0,
    nrows,
    start_lnum,
    comment_lines,
    comment_buf,
    ncomments,
    quote,
    max_lookahead,
    expected_ncols
  )
  local r, p, inq = 0, 0, true
  while r < nrows and r <= max_lookahead do
    local _, still_inq, np = probe_line_struct(cls, data, p, quote, true)
    p = np
    r = r + 1
    if not still_inq then
      inq = false
      break
    end
  end
  if inq then
    return 0, 0, 0
  end
  local s1 = score_outside(
    cls,
    data,
    r,
    p,
    nrows,
    start_lnum,
    comment_lines,
    comment_buf,
    ncomments,
    quote,
    max_lookahead,
    expected_ncols
  )
  if s1 > s0 then
    return 1, r, p
  end
  return 0, 0, 0
end

return M
