local Store = require("csvview.store")
local buf_reader = require("csvview.buf_reader")
local ffi = require("ffi")
local util = require("csvview.util")
local width_mod = require("csvview.width")

local COMMENT, SINGLE, ML_START, ML_CONT = Store.COMMENT, Store.SINGLE, Store.ML_START, Store.ML_CONT
local field_width_ptr = width_mod.field_width_ptr
local fold_widths = Store.fold_widths
local reset_block_bmax = Store.reset_block_bmax
local cast = ffi.cast
local u8ptr_t = ffi.typeof("const uint8_t *")

-- Byte classification values for `Scanner._cls`.
local CLS_ASCII = 0 -- printable ASCII (not delimiter or quote)
local CLS_DELIM = 1 -- first byte of delimiter
local CLS_QUOTE = 2 -- quote byte (higher priority than delimiter)
local CLS_WIDE = 3 -- control byte (< 0x20) or non-ASCII (>= 0x7F)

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

---@class CsvView.Scanner.ParallelConfig
---@field bufnr integer
---@field delim_byte integer
---@field quote_byte integer
---@field max_lookahead integer
---@field comment_lines integer
---@field comment_prefixes string[]
---@field is_buffer_source boolean
---@field expected_ncols integer
---@field prewarmed_width_gen integer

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
---@field _parallel_cfg? CsvView.Scanner.ParallelConfig|false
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

  -- Class table: quote check has higher priority than delimiter check (matches Parser:parse_record).
  local cls = ffi.new("uint8_t[256]")
  for byte = 0, 255 do
    if byte == quote_byte then
      cls[byte] = CLS_QUOTE
    elseif byte == delim_first then
      cls[byte] = CLS_DELIM
    elseif byte < 0x20 or byte >= 0x7F then
      cls[byte] = CLS_WIDE
    else
      cls[byte] = CLS_ASCII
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
    local prefix = raw_comments[i]
    comment_prefixes[i] = prefix
    comment_lens[i] = #prefix
    if #prefix == 0 then
      has_empty_comment = true
      comment_firsts[i] = -1
    else
      comment_firsts[i] = prefix:byte(1)
      comment_ptrs[i] = cast(u8ptr_t, prefix)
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
    _parallel_cfg = nil,
  }, Scanner)
end

--- Return immutable dialect/buffer metadata needed by the parallel scanner, or `nil` if
--- this scanner's dialect cannot be handled by the parallel single-byte worker path.
---@return CsvView.Scanner.ParallelConfig?
function Scanner:parallel_config()
  local cached = self._parallel_cfg
  if cached ~= nil then
    return cached or nil
  end
  if
    self._delim_len ~= 1
    or self._quote_byte == 0
    or self._delim_first == 0
    or self._custom_is_comment
    or self._has_empty_comment
  then
    self._parallel_cfg = false
    return nil
  end
  ---@type CsvView.Scanner.ParallelConfig
  local cfg = {
    bufnr = self._bufnr,
    delim_byte = self._delim_first,
    quote_byte = self._quote_byte,
    max_lookahead = self._max_lookahead,
    comment_lines = self._comment_lines or 0,
    comment_prefixes = self._comment_prefixes,
    is_buffer_source = self._is_buffer_source,
    expected_ncols = 0,
    prewarmed_width_gen = -1,
  }
  self._parallel_cfg = cfg
  return cfg
end

--- Scan one physical line's exact display widths into the scanner's scratch buffer.
--- Returns `(widths, field_count)`, or `(nil, 0)` if the line cannot be read.
---@param lnum integer 1-based line number
---@param in_quote boolean Whether the line starts inside a quoted multiline field
---@param buf_ptr ffi.cdata*?
---@return ffi.cdata*? widths
---@return integer field_count
function Scanner:scan_line_widths(lnum, in_quote, buf_ptr)
  local line_ptr, line_len, from_memline = self:_get_line_ptr(lnum, buf_ptr)
  if line_ptr == nil then
    return nil, 0
  end
  local field_count = self:_scan_line_collect(line_ptr, line_len, from_memline, in_quote, 0)
  return self._ml_widths, field_count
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

function Scanner:is_comment_ptr(lnum, line_ptr, line_len)
  local custom = self._custom_is_comment
  if custom then
    return custom(lnum, ffi.string(line_ptr, line_len))
  end
  local comment_lines = self._comment_lines
  if comment_lines and lnum <= comment_lines then
    return true
  end
  local num_comments = self._ncomments
  if num_comments == 0 then
    return false
  end
  if self._has_empty_comment then
    return true
  end
  if line_len == 0 then
    return false
  end
  local first_byte = line_ptr[0]
  local firsts = self._comment_firsts
  local lens = self._comment_lens
  local ptrs = self._comment_ptrs
  for idx = 1, num_comments do
    if first_byte == firsts[idx] then
      local prefix_len = lens[idx]
      if line_len >= prefix_len then
        local matched = true
        local prefix_ptr = ptrs[idx]
        for j = 1, prefix_len - 1 do
          if line_ptr[j] ~= prefix_ptr[j] then
            matched = false
            break
          end
        end
        if matched then
          return true
        end
      end
    end
  end
  return false
end

--- Fetch line as (const uint8_t* ptr, len, from_memline) or (nil, 0, false) on EOF.
---@param lnum integer
---@param buf_ptr ffi.cdata*?
function Scanner:_get_line_ptr(lnum, buf_ptr)
  if buf_ptr ~= nil then
    local line_ptr, line_len = buf_reader.get_line(buf_ptr, lnum)
    return line_ptr, line_len, true
  end
  local line = self._source:get_line(lnum)
  if not line then
    return nil, 0, false
  end
  return cast(u8ptr_t, line), #line, false
end

local function match_delim(line_ptr, line_len, pos, delim_ffi, delim_len)
  if pos + delim_len > line_len then
    return false
  end
  for j = 1, delim_len - 1 do
    if line_ptr[pos + j] ~= delim_ffi[j] then
      return false
    end
  end
  return true
end

--- Scan a single physical line into `self._ml_widths` starting at `widths_offset`.
function Scanner:_scan_line_collect(line_ptr, line_len, from_memline, initial_in_quote, widths_offset)
  local cls = self._cls
  local quote_byte = self._quote_byte
  local delim_len = self._delim_len
  local delim_ffi = self._delim_ffi

  local field_count = 0
  local field_start = 0
  local i = 0
  local has_non_ascii = false
  local in_quote = initial_in_quote
  local widths = self._ml_widths
  local cap = self._ml_widths_cap

  while i < line_len do
    local char_class = cls[line_ptr[i]]
    if char_class ~= CLS_ASCII then
      if in_quote then
        if char_class == CLS_QUOTE then
          if i + 1 < line_len and line_ptr[i + 1] == quote_byte then
            i = i + 1
          else
            in_quote = false
          end
        elseif char_class == CLS_WIDE then
          has_non_ascii = true
        end
      elseif char_class == CLS_DELIM then
        if delim_len == 1 or match_delim(line_ptr, line_len, i, delim_ffi, delim_len) then
          local idx = widths_offset + field_count
          if idx >= cap then
            widths = self:_ensure_ml_widths(idx + 1)
            cap = self._ml_widths_cap
          end
          widths[idx] = has_non_ascii and field_width_ptr(line_ptr, field_start, i, from_memline) or (i - field_start)
          field_count = field_count + 1
          i = i + delim_len - 1
          field_start = i + 1
          has_non_ascii = false
        end
      elseif char_class == CLS_QUOTE then
        in_quote = true
      else
        has_non_ascii = true
      end
    end
    i = i + 1
  end

  local idx = widths_offset + field_count
  if idx >= cap then
    widths = self:_ensure_ml_widths(idx + 1)
  end
  widths[idx] = has_non_ascii and field_width_ptr(line_ptr, field_start, line_len, from_memline)
    or (line_len - field_start)
  field_count = field_count + 1
  return field_count, in_quote
end

--- Scan one record starting at `lnum`, committing structure + folding widths into `store`.
---@param lnum integer
---@param total_lines integer
---@param store CsvView.Store
---@param buf_ptr ffi.cdata*?
---@param on_open_quote_eof? fun(first: integer, last: integer, terminated: boolean)
---@return integer end_lnum
function Scanner:scan_record(lnum, total_lines, store, buf_ptr, on_open_quote_eof)
  local line_ptr, line_len, from_memline = self:_get_line_ptr(lnum, buf_ptr)
  if line_ptr == nil then
    return lnum
  end

  if self:is_comment_ptr(lnum, line_ptr, line_len) then
    store:commit_structure(lnum, COMMENT, 0, 0, false, 0)
    return lnum
  end

  if line_len == 0 then
    store:commit_structure(lnum, SINGLE, 0, 0, true, 0)
    return lnum
  end

  local first_fields, open_quote = self:_scan_line_collect(line_ptr, line_len, from_memline, false, 0)
  if not open_quote then
    local block, slot = store:commit_structure(lnum, SINGLE, 0, 0, true, first_fields)
    fold_widths(block, slot, 0, self._ml_widths, 0, first_fields)
    return lnum
  end

  -- Multiline record
  local counts = self._ml_counts
  counts[0] = first_fields
  local widths_used = first_fields
  local current_lnum = lnum
  local limit = math.min(lnum + self._max_lookahead, total_lines)
  local terminated = true

  while true do
    if current_lnum >= limit then
      terminated = false
      break
    end
    current_lnum = current_lnum + 1
    local next_ptr, next_len, next_from_memline = self:_get_line_ptr(current_lnum, buf_ptr)
    if next_ptr == nil then
      terminated = false
      break
    end
    local cont_fields, still_open = self:_scan_line_collect(next_ptr, next_len, next_from_memline, true, widths_used)
    counts[current_lnum - lnum] = cont_fields
    widths_used = widths_used + cont_fields
    if not still_open then
      break
    end
  end

  if on_open_quote_eof and not terminated then
    on_open_quote_eof(lnum, current_lnum, terminated)
  end

  local widths = self._ml_widths
  local widths_offset, col_offset = 0, 0
  for cur_lnum = lnum, current_lnum do
    local rel_offset = cur_lnum - lnum
    local field_count = counts[rel_offset] or 0
    counts[rel_offset] = nil
    local kind, aux = SINGLE, 0
    if lnum ~= current_lnum then
      if rel_offset == 0 then
        kind, aux = ML_START, current_lnum - lnum
      else
        kind, aux = ML_CONT, rel_offset
      end
    end
    local block, slot = store:commit_structure(cur_lnum, kind, aux, col_offset, terminated, field_count)
    fold_widths(block, slot, col_offset, widths, widths_offset, field_count)
    widths_offset = widths_offset + field_count
    col_offset = col_offset + math.max(field_count - 1, 0)
  end

  return current_lnum
end

--- Rescan a single stale block to recompute exact `bmax`, `bnc`, and `holders` from its committed structure.
---@param block table
---@param start_lnum integer 1-based first line number of this block
---@param buf_ptr ffi.cdata*?
function Scanner:rescan_block_max(block, start_lnum, buf_ptr)
  reset_block_bmax(block)
  local block_rows = block.n
  if block_rows == 0 or block.all_placeholder then
    return
  end
  if block.uniform_nf ~= nil then
    for slot = 0, block_rows - 1 do
      local line_ptr, line_len, from_memline = self:_get_line_ptr(start_lnum + slot, buf_ptr)
      if line_ptr ~= nil and line_len > 0 then
        local field_count = self:_scan_line_collect(line_ptr, line_len, from_memline, false, 0)
        fold_widths(block, slot, 0, self._ml_widths, 0, field_count)
      end
    end
    return
  end

  local lines = block.lines
  for slot = 0, block_rows - 1 do
    local line = lines[slot]
    local kind = line.kind
    if kind ~= COMMENT and line.nf > 0 and line.flags ~= Store.PLACEHOLDER then
      local line_ptr, line_len, from_memline = self:_get_line_ptr(start_lnum + slot, buf_ptr)
      if line_ptr ~= nil then
        local field_count = self:_scan_line_collect(line_ptr, line_len, from_memline, kind == ML_CONT, 0)
        fold_widths(block, slot, line.skipped, self._ml_widths, 0, field_count)
      end
    end
  end
end

--- Parse a single physical line on demand into reusable segment array `(offset, end_offset, display_width, is_number)`.
---@param lnum integer
---@param kind integer Store.COMMENT | SINGLE | ML_START | ML_CONT
---@param buf_ptr ffi.cdata*?
---@return ffi.cdata* segs
---@return integer field_count
function Scanner:parse_line_segments(lnum, kind, buf_ptr)
  if kind == COMMENT then
    return self._segs, 0
  end
  local line_ptr, line_len, from_memline = self:_get_line_ptr(lnum, buf_ptr)
  if line_ptr == nil then
    return self._segs, 0
  end
  local in_quote = kind == ML_CONT
  if not in_quote and line_len == 0 then
    return self._segs, 0
  end

  local cls = self._cls
  local quote_byte = self._quote_byte
  local delim_len = self._delim_len
  local delim_ffi = self._delim_ffi

  local segs = self._segs
  local seg_cap = self._seg_cap
  local field_count = 0
  local field_start = 0
  local i = 0
  local has_non_ascii = false

  while i < line_len do
    local char_class = cls[line_ptr[i]]
    if char_class ~= CLS_ASCII then
      if in_quote then
        if char_class == CLS_QUOTE then
          if i + 1 < line_len and line_ptr[i + 1] == quote_byte then
            i = i + 1
          else
            in_quote = false
          end
        elseif char_class == CLS_WIDE then
          has_non_ascii = true
        end
      elseif char_class == CLS_DELIM then
        if delim_len == 1 or match_delim(line_ptr, line_len, i, delim_ffi, delim_len) then
          if field_count >= seg_cap then
            segs = self:_ensure_segs(field_count + 1)
            seg_cap = self._seg_cap
          end
          local seg = segs[field_count]
          seg.offset = field_start
          seg.end_offset = i
          seg.display_width = has_non_ascii and field_width_ptr(line_ptr, field_start, i, from_memline)
            or (i - field_start)
          seg.is_number = (
            i > field_start
            and line_ptr[field_start] <= 0x39
            and is_number_ptr(line_ptr, field_start, i)
          )
              and 1
            or 0
          field_count = field_count + 1
          i = i + delim_len - 1
          field_start = i + 1
          has_non_ascii = false
        end
      elseif char_class == CLS_QUOTE then
        in_quote = true
      else
        has_non_ascii = true
      end
    end
    i = i + 1
  end

  if field_count >= seg_cap then
    segs = self:_ensure_segs(field_count + 1)
  end
  local seg = segs[field_count]
  seg.offset = field_start
  seg.end_offset = line_len
  seg.display_width = has_non_ascii and field_width_ptr(line_ptr, field_start, line_len, from_memline)
    or (line_len - field_start)
  seg.is_number = (
    line_len > field_start
    and line_ptr[field_start] <= 0x39
    and is_number_ptr(line_ptr, field_start, line_len)
  )
      and 1
    or 0
  field_count = field_count + 1
  return segs, field_count
end

--- Parse a single line as SINGLE (used by retain_open_quote_widths) and return widths table.
---@param lnum integer
---@param buf_ptr ffi.cdata*?
---@return integer[]
function Scanner:scan_single_widths(lnum, buf_ptr)
  local line_ptr, line_len, from_memline = self:_get_line_ptr(lnum, buf_ptr)
  local out = {}
  if line_ptr == nil or line_len == 0 then
    return out
  end
  local field_count = self:_scan_line_collect(line_ptr, line_len, from_memline, false, 0)
  local widths = self._ml_widths
  for i = 0, field_count - 1 do
    out[i + 1] = widths[i]
  end
  return out
end

return M
