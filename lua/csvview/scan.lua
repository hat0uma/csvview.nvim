local Store = require("csvview.store")
local buf_reader = require("csvview.buf_reader")
local ffi = require("ffi")
local util = require("csvview.util")
local width_mod = require("csvview.width")

local COMMENT, SINGLE, ML_START, ML_CONT = Store.COMMENT, Store.SINGLE, Store.ML_START, Store.ML_CONT
local TERMINATED = Store.TERMINATED
local field_width_ptr = width_mod.field_width_ptr
local ensure_bmax = Store.ensure_bmax
local holder_set = Store.holder_set
local materialize_lazy_block = Store.materialize_lazy_block
local reset_block_bmax = Store.reset_block_bmax
local ml_get_buf = buf_reader.get_fn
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

  -- Class table for single-byte hot loop:
  -- 0 = normal printable ASCII, 1 = delim_first, 2 = quote_byte, 3 = control (<0x20 or >=0x7f)
  -- Quote check has higher priority than delimiter check (matches Parser:parse_record).
  local cls = ffi.new("uint8_t[256]")
  local cls_nul = ffi.new("uint8_t[256]")
  for b = 0, 255 do
    local k
    if b == quote_byte then
      k = 2
    elseif b == delim_first then
      k = 1
    elseif b < 0x20 or b >= 0x7F then
      k = 3
    else
      k = 0
    end
    cls[b] = k
    cls_nul[b] = b == 0 and 4 or k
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
  local allow_memline = buf_reader.available and is_buffer_source and not delim_has_nul

  local obj = setmetatable({
    _bufnr = bufnr,
    _parser = parser,
    _source = parser._source,
    _is_buffer_source = is_buffer_source,
    _allow_memline = allow_memline,
    _use_nul_fast = allow_memline
      and delim_len == 1
      and quote_byte ~= 0
      and delim_first ~= 0
      and standard_comment
      and not has_empty_comment,
    _quote_byte = quote_byte,
    _delim_first = delim_first,
    _delim_len = delim_len,
    _delim_ffi = delim_ffi,
    _delim_str = parser._delim_str,
    _cls = cls,
    _cls_nul = cls_nul,
    _custom_is_comment = not standard_comment and parser._is_comment_line or nil,
    _comment_lines = standard_comment and opts.parser.comment_lines or nil,
    _comment_prefixes = comment_prefixes,
    _comment_ptrs = comment_ptrs,
    _comment_lens = comment_lens,
    _comment_firsts = comment_firsts,
    _ncomments = #comment_prefixes,
    _has_empty_comment = has_empty_comment,
    _max_lookahead = opts.parser.max_lookahead,
    -- Reusable buffers for lazy single-line segments & multiline record accumulation
    _seg_cap = 64,
    _segs = seg_t(64),
    _ml_widths = ffi.new("uint32_t[?]", 256),
    _ml_widths_cap = 256,
    _ml_counts = {},
  }, Scanner)
  return obj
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

--- Match remaining bytes of a multi-byte delimiter starting at p[pos].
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

--- Scan a single physical line with initial quote state `in_quote`, folding widths directly into `block` at slot `slot`.
--- Returns: nf (integer), open_quote_at_eol (boolean).
--- Caller must ensure `n > 0` when `in_quote == false` (or handle empty line at record start as nf=0).
function Scanner:_scan_line_fold(p, n, from_memline, in_quote, skipped, block, slot)
  local cls = self._cls
  local Q = self._quote_byte
  local delim_len = self._delim_len
  local delim_ffi = self._delim_ffi

  local col = skipped + 1
  local nf = 0
  local s = 0
  local i = 0
  local hi = false
  local inq = in_quote

  if block.bmax_cap == 0 then
    ensure_bmax(block, 32)
  end
  local bmax = block.bmax
  local bmax_cap = block.bmax_cap
  local bnc = block.bnc
  local is_holder = false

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
          local w = hi and field_width_ptr(p, s, i, from_memline) or (i - s)
          if col > bmax_cap then
            ensure_bmax(block, col)
            bmax = block.bmax
            bmax_cap = block.bmax_cap
          end
          if col > bnc then
            bnc = col
          end
          local cur = bmax[col - 1]
          if w >= cur then
            if w > cur then
              bmax[col - 1] = w
            end
            is_holder = true
          end
          nf = nf + 1
          col = col + 1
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

  local w = hi and field_width_ptr(p, s, n, from_memline) or (n - s)
  if col > bmax_cap then
    ensure_bmax(block, col)
    bmax = block.bmax
    bmax_cap = block.bmax_cap
  end
  if col > bnc then
    bnc = col
  end
  local cur = bmax[col - 1]
  if w >= cur then
    if w > cur then
      bmax[col - 1] = w
    end
    is_holder = true
  end
  nf = nf + 1

  block.bnc = bnc
  if is_holder then
    holder_set(block, slot)
  end
  return nf, inq
end

--- Fast NUL-sentinel single-line fold for memline pointers (single-byte delimiter, non-empty line, in_quote=false).
--- Avoids `ml_get_buf_len` and eliminates the `i < n` loop condition on every byte.
function Scanner:_scan_line_fold_ml(p, block, slot)
  local cls = self._cls_nul
  local Q = self._quote_byte

  local col = 1
  local nf = 0
  local s = 0
  local i = 0
  local hi = false
  local inq = false

  if block.bmax_cap == 0 then
    ensure_bmax(block, 32)
  end
  local bmax = block.bmax
  local bmax_cap = block.bmax_cap
  local bnc = block.bnc
  local is_holder = false

  while true do
    local k = cls[p[i]]
    while k == 0 do
      i = i + 1
      k = cls[p[i]]
    end
    if k == 4 then
      break
    elseif inq then
      if k == 2 then
        if p[i + 1] == Q then
          i = i + 2
        else
          inq = false
          i = i + 1
        end
      else
        if k == 3 then
          hi = true
        end
        i = i + 1
      end
    elseif k == 1 then
      local w = hi and field_width_ptr(p, s, i, true) or (i - s)
      if col > bmax_cap then
        ensure_bmax(block, col)
        bmax = block.bmax
        bmax_cap = block.bmax_cap
      end
      if col > bnc then
        bnc = col
      end
      local cur = bmax[col - 1]
      if w >= cur then
        if w > cur then
          bmax[col - 1] = w
        end
        is_holder = true
      end
      nf = nf + 1
      col = col + 1
      i = i + 1
      s = i
      hi = false
    elseif k == 2 then
      inq = true
      i = i + 1
    else
      hi = true
      i = i + 1
    end
  end

  local w = hi and field_width_ptr(p, s, i, true) or (i - s)
  if col > bmax_cap then
    ensure_bmax(block, col)
    bmax = block.bmax
  end
  if col > bnc then
    bnc = col
  end
  local cur = bmax[col - 1]
  if w >= cur then
    if w > cur then
      bmax[col - 1] = w
    end
    is_holder = true
  end
  nf = nf + 1

  block.bnc = bnc
  if is_holder then
    holder_set(block, slot)
  end
  return nf, inq
end

--- Check if a NUL-terminated non-empty memline pointer matches any configured comment prefix.
function Scanner:_is_comment_ml(lnum, p)
  local cl = self._comment_lines
  if cl and lnum <= cl then
    return true
  end
  local nc = self._ncomments
  if nc == 0 then
    return false
  end
  local b0 = p[0]
  local firsts = self._comment_firsts
  local lens = self._comment_lens
  local ptrs = self._comment_ptrs
  for k = 1, nc do
    if b0 == firsts[k] then
      local plen = lens[k]
      local cp = ptrs[k]
      local match = true
      for j = 1, plen - 1 do
        local pb = p[j]
        if pb == 0 or pb ~= cp[j] then
          match = false
          break
        end
      end
      if match then
        return true
      end
    end
  end
  return false
end

--- Scan a single line into `self._ml_widths` (starting at `w_offset`), without touching `block` yet.
--- Used when a line opens a multiline quote or we need to inspect/commit after record end.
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
--- If `on_open_quote_eof` is provided, called before committing when a lookahead-truncated record
--- absorbs the final line of the buffer.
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

  -- Fast single-line check: scan line into ml_widths? Even better: fold directly if single line,
  -- or collect first line into _ml_widths ONLY if it might be multiline.
  -- Wait: collecting into _ml_widths for 1 line is tiny (15 uint32 writes), OR we can fold directly
  -- and ONLY use _ml_widths for continuation lines?
  -- WAIT: If line `lnum` turns out to be ML_START, we STILL know its widths, EXCEPT we must
  -- call `commit_structure` BEFORE folding widths so `commit_structure` checks the OLD holder bit!
  -- So collect into `_ml_widths` for line 0 (15 uint32 writes = ~15ns) -> if not open_quote,
  -- commit SINGLE and fold; if open_quote, continue collecting lines 1..k, check open_quote_eof,
  -- then commit all lines and fold!
  local nf0, open_quote = self:_scan_line_collect(p, n, from_ml, false, 0)
  if not open_quote then
    local block, slot = store:commit_structure(lnum, SINGLE, 0, 0, true, nf0)
    local widths = self._ml_widths
    if nf0 > block.bmax_cap then
      ensure_bmax(block, nf0)
    end
    if nf0 > block.bnc then
      block.bnc = nf0
    end
    local bmax = block.bmax
    local is_holder = false
    for j = 0, nf0 - 1 do
      local w = widths[j]
      local cur = bmax[j]
      if w >= cur then
        if w > cur then
          bmax[j] = w
        end
        is_holder = true
      end
    end
    if is_holder then
      holder_set(block, slot)
    end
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
    if nf > 0 then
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
        local old_m = bmax[col0]
        if w >= old_m then
          if w > old_m then
            bmax[col0] = w
          end
          is_holder = true
        end
      end
      if is_holder then
        holder_set(block, slot)
      end
    end
    offset = offset + nf
    skipped = skipped + math.max(nf - 1, 0)
  end

  return current_lnum
end

--- Fast bulk scan of a contiguous range `[start_lnum, chunk_end]` during initial full-buffer build.
--- Exploits full-block uniform fast path (0 bytes of `block.lines` allocated for uniform blocks!).
--- Returns the next unprocessed line number (`> chunk_end`).
---@param start_lnum integer
---@param chunk_end integer
---@param total_lines integer
---@param store CsvView.Store
---@param bptr ffi.cdata*?
---@return integer next_lnum
function Scanner:scan_bulk_range(start_lnum, chunk_end, total_lines, store, bptr)
  local lnum = start_lnum
  local cap = Store.CAP
  local blocks = store.blocks
  local allow_uniform = store._uniform

  while lnum <= chunk_end do
    -- Check if we are at the start of a whole untouched placeholder block contained within chunk_end.
    if allow_uniform and (lnum - 1) % cap == 0 then
      local bidx = math.floor((lnum - 1) / cap) + 1
      local block = blocks[bidx]
      if block and block.all_placeholder and lnum + block.n - 1 <= chunk_end then
        local bn = block.n
        local uniform = true
        local uniform_nf = -1
        local slot = 0
        local use_nul = bptr ~= nil and self._use_nul_fast and ml_get_buf ~= nil
        while slot < bn do
          local cur_lnum = lnum + slot
          local nf, open_quote
          if use_nul then
            local p = ml_get_buf(bptr, cur_lnum)
            if p == nil or p[0] == 0 or self:_is_comment_ml(cur_lnum, p) then
              uniform = false
              break
            end
            nf, open_quote = self:_scan_line_fold_ml(p, block, slot)
          else
            local p, n, from_ml = self:_get_line_ptr(cur_lnum, bptr)
            if p == nil or n == 0 or self:is_comment_ptr(cur_lnum, p, n) then
              uniform = false
              break
            end
            nf, open_quote = self:_scan_line_fold(p, n, from_ml, false, 0, block, slot)
          end
          if open_quote then
            -- This line opened a multiline quote; roll back uniformity and let scan_record handle it cleanly.
            uniform = false
            break
          end
          if uniform_nf == -1 then
            uniform_nf = nf
          elseif nf ~= uniform_nf then
            -- Materialize previous uniform lines 0..slot-1, then commit slot and finish block via scan_record.
            block.all_placeholder = false
            local lines = materialize_lazy_block(block)
            for k = 0, slot - 1 do
              local l = lines[k]
              l.nf, l.aux, l.skipped, l.kind, l.flags = uniform_nf, 0, 0, SINGLE, TERMINATED
            end
            local cur = lines[slot]
            cur.nf, cur.aux, cur.skipped, cur.kind, cur.flags = nf, 0, 0, SINGLE, TERMINATED
            for k = slot + 1, bn - 1 do
              lines[k].kind = SINGLE
              lines[k].nf = 0
              lines[k].aux = 0
              lines[k].skipped = 0
              lines[k].flags = Store.PLACEHOLDER
            end
            lnum = cur_lnum + 1
            uniform = false
            slot = -1 -- signal already handled up to cur_lnum
            break
          end
          slot = slot + 1
        end

        if uniform then
          block.all_placeholder = false
          block.uniform_nf = uniform_nf
          lnum = lnum + bn
        elseif slot >= 0 then
          -- Hit comment / empty / open quote at `slot`: materialize 0..slot-1 as uniform, slot..bn-1 as placeholders.
          if slot > 0 then
            block.all_placeholder = false
            local lines = materialize_lazy_block(block)
            for k = 0, slot - 1 do
              local l = lines[k]
              l.nf, l.aux, l.skipped, l.kind, l.flags = uniform_nf, 0, 0, SINGLE, TERMINATED
            end
            for k = slot, bn - 1 do
              lines[k].kind = SINGLE
              lines[k].nf = 0
              lines[k].aux = 0
              lines[k].skipped = 0
              lines[k].flags = Store.PLACEHOLDER
            end
          end
          -- Note: if open_quote happened at `slot`, `_scan_line_fold` may have bumped `bmax` conservatively,
          -- which is valid because those widths ARE line `slot`'s actual widths; `scan_record` will commit `slot`
          -- and its continuations cleanly.
          lnum = self:scan_record(lnum + slot, total_lines, store, bptr) + 1
        end
      else
        lnum = self:scan_record(lnum, total_lines, store, bptr) + 1
      end
    else
      lnum = self:scan_record(lnum, total_lines, store, bptr) + 1
    end
  end

  return lnum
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
  local unf = block.uniform_nf
  if unf ~= nil then
    for slot = 0, bn - 1 do
      local p, n, from_ml = self:_get_line_ptr(start_lnum + slot, bptr)
      if p ~= nil and n > 0 then
        self:_scan_line_fold(p, n, from_ml, false, 0, block, slot)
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
        self:_scan_line_fold(p, n, from_ml, kind == ML_CONT, line.skipped, block, slot)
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
