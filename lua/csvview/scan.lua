local Store = require("csvview.store")
local buf_reader = require("csvview.buf_reader")
local ffi = require("ffi")
local util = require("csvview.util")
local width_mod = require("csvview.width")

local COMMENT, SINGLE, ML_START, ML_CONT = Store.COMMENT, Store.SINGLE, Store.ML_START, Store.ML_CONT
local field_width_ptr = width_mod.field_width_ptr
local ensure_bmax = Store.ensure_bmax
local holder_set = Store.holder_set
local reset_block_bmax = Store.reset_block_bmax
local cast = ffi.cast
local u8ptr_t = ffi.typeof("const uint8_t *")

local M = {}

local seg_t = ffi.typeof([[
  struct {
    uint32_t offset;
    uint32_t end_offset;
    uint32_t display_width;
    uint8_t is_number;
  }[?]
]])

local B_0, B_9 = 48, 57
local B_plus, B_minus = 43, 45
local B_dot, B_comma = 46, 44
local B_e, B_E = 101, 69
local B_space, B_tab = 32, 9

--- Check if bytes p[offset .. endpos-1] represent a number (exact match with strings.is_number).
---@param p ffi.cdata* const uint8_t*
---@param offset integer 0-based inclusive
---@param endpos integer 0-based exclusive
---@return boolean
local function is_number_ptr(p, offset, endpos)
  local i = offset
  while i < endpos do
    local b = p[i]
    if b ~= B_space and b ~= B_tab then
      break
    end
    i = i + 1
  end
  if i >= endpos then
    return false
  end

  local b = p[i]
  if b == B_plus or b == B_minus then
    i = i + 1
    if i >= endpos then
      return false
    end
    b = p[i]
  end

  local has_digits = false
  while i < endpos do
    if b >= B_0 and b <= B_9 then
      has_digits = true
      i = i + 1
    elseif b == B_comma then
      i = i + 1
    else
      break
    end
    if i < endpos then
      b = p[i]
    end
  end

  if i < endpos and b == B_dot then
    i = i + 1
    while i < endpos do
      b = p[i]
      if b >= B_0 and b <= B_9 then
        has_digits = true
        i = i + 1
      else
        break
      end
    end
  end

  if not has_digits then
    return false
  end

  if i < endpos and (b == B_e or b == B_E) then
    i = i + 1
    if i >= endpos then
      return false
    end
    b = p[i]
    if b == B_plus or b == B_minus then
      i = i + 1
      if i >= endpos then
        return false
      end
      b = p[i]
    end
    local has_exp_digits = false
    while i < endpos do
      if b >= B_0 and b <= B_9 then
        has_exp_digits = true
        i = i + 1
        if i < endpos then
          b = p[i]
        end
      else
        break
      end
    end
    if not has_exp_digits then
      return false
    end
  end

  while i < endpos do
    if b ~= B_space and b ~= B_tab then
      return false
    end
    i = i + 1
    if i < endpos then
      b = p[i]
    end
  end

  return true
end

M.is_number_ptr = is_number_ptr

---@class CsvView.Scanner
---@field _bufnr integer
---@field _parser CsvView.Parser
---@field _source table
---@field _is_buffer_source boolean
---@field _allow_memline boolean
---@field _quote_byte integer
---@field _delim_first integer
---@field _delim_len integer
---@field _delim_ffi ffi.cdata*
---@field _cls ffi.cdata*
---@field _custom_is_comment? fun(lnum: integer, line: string): boolean
---@field _comment_lines? integer
---@field _comment_prefixes string[]
---@field _comment_ptrs ffi.cdata*[]
---@field _comment_lens integer[]
---@field _comment_firsts integer[]
---@field _ncomments integer
---@field _has_empty_comment boolean
---@field _max_lookahead integer
---@field _expected_ncols? integer
---@field _seg_cap integer
---@field _segs ffi.cdata*
---@field _ml_widths ffi.cdata*
---@field _ml_widths_cap integer
---@field _ml_counts integer[]
local Scanner = {}
Scanner.__index = Scanner

--- Build a reusable scanner configured for a parser's dialect and options.
---@param opts CsvView.InternalOptions
---@param parser CsvView.Parser
---@param bufnr integer
---@return CsvView.Scanner
function M.new(opts, parser, bufnr)
  local quote_byte = parser._quote_char
  local delim_bytes = parser._delim_bytes
  local delim_len = #delim_bytes
  local delim_first = delim_bytes[1]

  -- Class table: 0 = printable ASCII, 1 = delim_first, 2 = quote_byte, 3 = control/non-ASCII.
  -- Quote check has higher priority than delimiter check (matches Parser:parse_record).
  local cls = ffi.new("uint8_t[256]")
  for b = 0, 255 do
    if b == quote_byte then
      cls[b] = 2
    elseif b == delim_first then
      cls[b] = 1
    elseif b < 0x20 or b >= 0x7F then
      cls[b] = 3
    else
      cls[b] = 0
    end
  end

  local delim_ffi = ffi.new("uint8_t[?]", delim_len)
  for i = 1, delim_len do
    delim_ffi[i - 1] = delim_bytes[i]
  end

  local standard_comment = parser._is_comment_line == util.create_is_comment(opts)
  local raw_comments = standard_comment and (opts.parser.comments or {}) or {}
  local comment_prefixes = {}
  local comment_ptrs = {}
  local comment_lens = {}
  local comment_firsts = {}
  local has_empty_comment = false
  for i = 1, #raw_comments do
    local pfx = raw_comments[i]
    comment_prefixes[i] = pfx
    comment_lens[i] = #pfx
    if #pfx == 0 then
      has_empty_comment = true
      comment_firsts[i] = -1
    else
      comment_firsts[i] = pfx:byte(1)
      comment_ptrs[i] = cast(u8ptr_t, pfx)
    end
  end

  local delim_has_nul = parser._delim_str:find("\0", 1, true) ~= nil
  local is_buffer_source = getmetatable(parser._source) == require("csvview.parser").BufferSource

  return setmetatable({
    _bufnr = bufnr,
    _parser = parser,
    _source = parser._source,
    _is_buffer_source = is_buffer_source,
    _allow_memline = is_buffer_source and not delim_has_nul,
    _quote_byte = quote_byte,
    _delim_first = delim_first,
    _delim_len = delim_len,
    _delim_ffi = delim_ffi,
    _cls = cls,
    _custom_is_comment = not standard_comment and parser._is_comment_line or nil,
    _comment_lines = standard_comment and opts.parser.comment_lines or nil,
    _comment_prefixes = comment_prefixes,
    _comment_ptrs = comment_ptrs,
    _comment_lens = comment_lens,
    _comment_firsts = comment_firsts,
    _ncomments = #comment_prefixes,
    _has_empty_comment = has_empty_comment,
    _max_lookahead = opts.parser.max_lookahead,
    _seg_cap = 64,
    _segs = seg_t(64),
    _ml_widths = ffi.new("uint32_t[?]", 256),
    _ml_widths_cap = 256,
    _ml_counts = {},
  }, Scanner)
end

function Scanner:_ensure_segs(need)
  if need > self._seg_cap then
    local cap = self._seg_cap
    while need > cap do
      cap = cap * 2
    end
    local grown = seg_t(cap)
    ffi.copy(grown, self._segs, ffi.sizeof(self._segs))
    self._segs = grown
    self._seg_cap = cap
  end
  return self._segs
end

function Scanner:_ensure_ml_widths(need)
  if need > self._ml_widths_cap then
    local cap = self._ml_widths_cap
    while need > cap do
      cap = cap * 2
    end
    local grown = ffi.new("uint32_t[?]", cap)
    ffi.copy(grown, self._ml_widths, self._ml_widths_cap * 4)
    self._ml_widths = grown
    self._ml_widths_cap = cap
  end
  return self._ml_widths
end

function Scanner:is_comment_ptr(lnum, p, n)
  local custom = self._custom_is_comment
  if custom then
    return custom(lnum, ffi.string(p, n))
  end
  local cl = self._comment_lines
  if cl and lnum <= cl then
    return true
  end
  local nc = self._ncomments
  if nc == 0 then
    return false
  end
  if self._has_empty_comment then
    return true
  end
  if n == 0 then
    return false
  end
  local b0 = p[0]
  local firsts = self._comment_firsts
  local lens = self._comment_lens
  local ptrs = self._comment_ptrs
  for k = 1, nc do
    if b0 == firsts[k] then
      local plen = lens[k]
      if n >= plen then
        local match = true
        local cp = ptrs[k]
        for j = 1, plen - 1 do
          if p[j] ~= cp[j] then
            match = false
            break
          end
        end
        if match then
          return true
        end
      end
    end
  end
  return false
end

--- Fetch line as (const uint8_t* ptr, len, from_memline) or (nil, 0, false) on EOF.
---@param lnum integer
---@param bptr ffi.cdata*?
function Scanner:_get_line_ptr(lnum, bptr)
  if bptr ~= nil then
    local p, n = buf_reader.get_line(bptr, lnum)
    return p, n, true
  end
  local line = self._source:get_line(lnum)
  if not line then
    return nil, 0, false
  end
  return cast(u8ptr_t, line), #line, false
end

local function match_delim(p, n, pos, delim_ffi, delim_len)
  if pos + delim_len > n then
    return false
  end
  for k = 1, delim_len - 1 do
    if p[pos + k] ~= delim_ffi[k] then
      return false
    end
  end
  return true
end

local function fold_widths(block, slot, skipped, widths, offset, nf)
  if nf <= 0 then
    return
  end
  local max_col = skipped + nf
  if max_col > block.bmax_cap then
    ensure_bmax(block, max_col)
  end
  if max_col > block.bnc then
    block.bnc = max_col
  end
  local bmax = block.bmax
  local is_holder = false
  for j = 0, nf - 1 do
    local col0 = skipped + j
    local w = widths[offset + j]
    local cur = bmax[col0]
    if w >= cur then
      if w > cur then
        bmax[col0] = w
      end
      is_holder = true
    end
  end
  if is_holder then
    holder_set(block, slot)
  end
end

--- Scan a single physical line into `self._ml_widths` starting at `w_offset`.
function Scanner:_scan_line_collect(p, n, from_memline, in_quote, w_offset)
  local cls = self._cls
  local Q = self._quote_byte
  local delim_len = self._delim_len
  local delim_ffi = self._delim_ffi

  local nf = 0
  local s = 0
  local i = 0
  local hi = false
  local inq = in_quote
  local widths = self._ml_widths
  local cap = self._ml_widths_cap

  while i < n do
    local k = cls[p[i]]
    if k ~= 0 then
      if inq then
        if k == 2 then
          if i + 1 < n and p[i + 1] == Q then
            i = i + 1
          else
            inq = false
          end
        elseif k == 3 then
          hi = true
        end
      elseif k == 1 then
        if delim_len == 1 or match_delim(p, n, i, delim_ffi, delim_len) then
          local idx = w_offset + nf
          if idx >= cap then
            widths = self:_ensure_ml_widths(idx + 1)
            cap = self._ml_widths_cap
          end
          widths[idx] = hi and field_width_ptr(p, s, i, from_memline) or (i - s)
          nf = nf + 1
          i = i + delim_len - 1
          s = i + 1
          hi = false
        end
      elseif k == 2 then
        inq = true
      else
        hi = true
      end
    end
    i = i + 1
  end

  local idx = w_offset + nf
  if idx >= cap then
    widths = self:_ensure_ml_widths(idx + 1)
  end
  widths[idx] = hi and field_width_ptr(p, s, n, from_memline) or (n - s)
  nf = nf + 1
  return nf, inq
end

--- Scan one record starting at `lnum`, committing structure + folding widths into `store`.
---@param lnum integer
---@param total_lines integer
---@param store CsvView.Store
---@param bptr ffi.cdata*?
---@param on_open_quote_eof? fun(first: integer, last: integer, terminated: boolean)
---@return integer end_lnum
function Scanner:scan_record(lnum, total_lines, store, bptr, on_open_quote_eof)
  local p, n, from_ml = self:_get_line_ptr(lnum, bptr)
  if p == nil then
    return lnum
  end

  if self:is_comment_ptr(lnum, p, n) then
    store:commit_structure(lnum, COMMENT, 0, 0, false, 0)
    return lnum
  end

  if n == 0 then
    store:commit_structure(lnum, SINGLE, 0, 0, true, 0)
    return lnum
  end

  local nf0, open_quote = self:_scan_line_collect(p, n, from_ml, false, 0)
  if not open_quote then
    local block, slot = store:commit_structure(lnum, SINGLE, 0, 0, true, nf0)
    fold_widths(block, slot, 0, self._ml_widths, 0, nf0)
    return lnum
  end

  -- Multiline record
  local counts = self._ml_counts
  counts[0] = nf0
  local used = nf0
  local current_lnum = lnum
  local limit = math.min(lnum + self._max_lookahead, total_lines)
  local terminated = true

  while true do
    if current_lnum >= limit then
      terminated = false
      break
    end
    current_lnum = current_lnum + 1
    local np, nn, nml = self:_get_line_ptr(current_lnum, bptr)
    if np == nil then
      terminated = false
      break
    end
    local nf_k, still_open = self:_scan_line_collect(np, nn, nml, true, used)
    counts[current_lnum - lnum] = nf_k
    used = used + nf_k
    if not still_open then
      break
    end
  end

  if on_open_quote_eof and not terminated then
    on_open_quote_eof(lnum, current_lnum, terminated)
  end

  local widths = self._ml_widths
  local offset, skipped = 0, 0
  for cur = lnum, current_lnum do
    local rel = cur - lnum
    local nf = counts[rel] or 0
    counts[rel] = nil
    local kind, aux = SINGLE, 0
    if lnum ~= current_lnum then
      if rel == 0 then
        kind, aux = ML_START, current_lnum - lnum
      else
        kind, aux = ML_CONT, rel
      end
    end
    local block, slot = store:commit_structure(cur, kind, aux, skipped, terminated, nf)
    fold_widths(block, slot, skipped, widths, offset, nf)
    offset = offset + nf
    skipped = skipped + math.max(nf - 1, 0)
  end

  return current_lnum
end

--- Rescan a single stale block to recompute exact `bmax`, `bnc`, and `holders` from its committed structure.
---@param block table
---@param start_lnum integer 1-based first line number of this block
---@param bptr ffi.cdata*?
function Scanner:rescan_block_max(block, start_lnum, bptr)
  reset_block_bmax(block)
  local bn = block.n
  if bn == 0 or block.all_placeholder then
    return
  end
  if block.uniform_nf ~= nil then
    for slot = 0, bn - 1 do
      local p, n, from_ml = self:_get_line_ptr(start_lnum + slot, bptr)
      if p ~= nil and n > 0 then
        local nf = self:_scan_line_collect(p, n, from_ml, false, 0)
        fold_widths(block, slot, 0, self._ml_widths, 0, nf)
      end
    end
    return
  end

  local lines = block.lines
  for slot = 0, bn - 1 do
    local line = lines[slot]
    local kind = line.kind
    if kind ~= COMMENT and line.nf > 0 and line.flags ~= Store.PLACEHOLDER then
      local p, n, from_ml = self:_get_line_ptr(start_lnum + slot, bptr)
      if p ~= nil then
        local nf = self:_scan_line_collect(p, n, from_ml, kind == ML_CONT, 0)
        fold_widths(block, slot, line.skipped, self._ml_widths, 0, nf)
      end
    end
  end
end

--- Parse a single physical line on demand into reusable segment array `(offset, end_offset, display_width, is_number)`.
---@param lnum integer
---@param kind integer Store.COMMENT | SINGLE | ML_START | ML_CONT
---@param bptr ffi.cdata*?
---@return ffi.cdata* segs
---@return integer nf
function Scanner:parse_line_segments(lnum, kind, bptr)
  if kind == COMMENT then
    return self._segs, 0
  end
  local p, n, from_ml = self:_get_line_ptr(lnum, bptr)
  if p == nil then
    return self._segs, 0
  end
  local inq = kind == ML_CONT
  if not inq and n == 0 then
    return self._segs, 0
  end

  local cls = self._cls
  local Q = self._quote_byte
  local delim_len = self._delim_len
  local delim_ffi = self._delim_ffi

  local segs = self._segs
  local seg_cap = self._seg_cap
  local nf = 0
  local s = 0
  local i = 0
  local hi = false

  while i < n do
    local k = cls[p[i]]
    if k ~= 0 then
      if inq then
        if k == 2 then
          if i + 1 < n and p[i + 1] == Q then
            i = i + 1
          else
            inq = false
          end
        elseif k == 3 then
          hi = true
        end
      elseif k == 1 then
        if delim_len == 1 or match_delim(p, n, i, delim_ffi, delim_len) then
          if nf >= seg_cap then
            segs = self:_ensure_segs(nf + 1)
            seg_cap = self._seg_cap
          end
          local seg = segs[nf]
          seg.offset = s
          seg.end_offset = i
          seg.display_width = hi and field_width_ptr(p, s, i, from_ml) or (i - s)
          seg.is_number = (i > s and p[s] <= 0x39 and is_number_ptr(p, s, i)) and 1 or 0
          nf = nf + 1
          i = i + delim_len - 1
          s = i + 1
          hi = false
        end
      elseif k == 2 then
        inq = true
      else
        hi = true
      end
    end
    i = i + 1
  end

  if nf >= seg_cap then
    segs = self:_ensure_segs(nf + 1)
  end
  local seg = segs[nf]
  seg.offset = s
  seg.end_offset = n
  seg.display_width = hi and field_width_ptr(p, s, n, from_ml) or (n - s)
  seg.is_number = (n > s and p[s] <= 0x39 and is_number_ptr(p, s, n)) and 1 or 0
  nf = nf + 1
  return segs, nf
end

--- Parse a single line as SINGLE (used by retain_open_quote_widths) and return widths table.
---@param lnum integer
---@param bptr ffi.cdata*?
---@return integer[]
function Scanner:scan_single_widths(lnum, bptr)
  local p, n, from_ml = self:_get_line_ptr(lnum, bptr)
  local out = {}
  if p == nil or n == 0 then
    return out
  end
  local nf = self:_scan_line_collect(p, n, from_ml, false, 0)
  local widths = self._ml_widths
  for i = 0, nf - 1 do
    out[i + 1] = widths[i]
  end
  return out
end

return M
