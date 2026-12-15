local bit = require("bit")
local ffi = require("ffi")
local band, bnot, bor, lshift, rshift = bit.band, bit.bnot, bit.bor, bit.lshift, bit.rshift

local line_t = ffi.typeof([[
  struct {
    uint32_t nf;
    int32_t aux;
    int32_t skipped;
    uint8_t kind;
    uint8_t flags;
  }
]])

local CAP = 1024
local HOLDER_WORDS = CAP / 32
local COMMENT, SINGLE, ML_START, ML_CONT = 0, 1, 2, 3
local TERMINATED, PLACEHOLDER = 1, 4
local lines_t = ffi.typeof("$[?]", line_t)
local holders_t = ffi.typeof("uint32_t[?]")
local i32 = ffi.typeof("int32_t[?]")
local placeholder = ffi.new(line_t, { kind = SINGLE, flags = PLACEHOLDER })

---@class CsvView.Store.Block
---@field lines? ffi.cdata* line_t[CAP], allocated once the block holds a real (non-uniform) row
---@field all_placeholder boolean
---@field uniform_nf? integer
---@field n integer
---@field ncont integer
---@field holders ffi.cdata* uint32_t[HOLDER_WORDS]
---@field bmax? ffi.cdata* int32_t[bmax_cap], 0-based per-column maxima
---@field bmax_cap integer
---@field bnc integer
---@field stale boolean

---@class CsvView.Store
---@field delim_len integer
---@field blocks CsvView.Store.Block[]
---@field nlines integer
---@field ncont integer
---@field _lp integer[] First line number of each block (valid from 1 to `_dirty_from - 1`)
---@field _cp integer[] Continuation lines before each block
---@field _dirty_from? integer First block whose prefixes need recomputing
---@field _uniform boolean Every block but the last is full, so lines map to blocks arithmetically
local Store = {
  CAP = CAP,
  COMMENT = COMMENT,
  SINGLE = SINGLE,
  ML_START = ML_START,
  ML_CONT = ML_CONT,
  TERMINATED = TERMINATED,
  PLACEHOLDER = PLACEHOLDER,
}
Store.__index = Store

---@param all_placeholder? boolean
---@return CsvView.Store.Block
local function new_block(all_placeholder)
  return {
    lines = nil,
    all_placeholder = all_placeholder or false,
    uniform_nf = nil,
    n = 0,
    ncont = 0,
    holders = holders_t(HOLDER_WORDS),
    bmax = nil,
    bmax_cap = 0,
    bnc = 0,
    stale = false,
  }
end

---@param block CsvView.Store.Block
---@param i integer 0-based slot
---@return boolean
local function holder_get(block, i)
  return band(block.holders[rshift(i, 5)], lshift(1, band(i, 31))) ~= 0
end

---@param block CsvView.Store.Block
---@param i integer 0-based slot
local function holder_set(block, i)
  local w = rshift(i, 5)
  block.holders[w] = bor(block.holders[w], lshift(1, band(i, 31)))
end

---@param block CsvView.Store.Block
---@param i integer 0-based slot
local function holder_clear(block, i)
  local w = rshift(i, 5)
  block.holders[w] = band(block.holders[w], bnot(lshift(1, band(i, 31))))
end

---@param block CsvView.Store.Block
---@param col integer Number of columns `bmax` must hold
local function ensure_bmax(block, col)
  if col > block.bmax_cap then
    local cap = math.max(block.bmax_cap * 2, 32) --[[@as integer]]
    while col > cap do
      cap = cap * 2
    end
    local nb = i32(cap)
    if block.bmax then
      ffi.copy(nb, block.bmax, block.bmax_cap * 4)
    end
    for k = block.bmax_cap, cap - 1 do
      nb[k] = -1
    end
    block.bmax = nb
    block.bmax_cap = cap
  end
end

---@param block CsvView.Store.Block
---@return ffi.cdata* lines
local function materialize_block(block)
  local lines = block.lines
  if lines then
    return lines
  end
  lines = lines_t(CAP)
  if block.all_placeholder then
    for i = 0, block.n - 1 do
      lines[i] = placeholder
    end
    block.all_placeholder = false
  elseif block.uniform_nf ~= nil then
    local nf = block.uniform_nf
    for i = 0, block.n - 1 do
      local l = lines[i]
      l.nf, l.aux, l.skipped, l.kind, l.flags = nf, 0, 0, SINGLE, TERMINATED
    end
    block.uniform_nf = nil
  end
  block.lines = lines
  return lines
end

---@param block CsvView.Store.Block
---@param at integer 0-based slot that becomes the first line of the returned tail
---@return CsvView.Store.Block tail
local function split_block(block, at)
  local lines = materialize_block(block)
  local tail = new_block(false)
  local tlines = lines_t(CAP)
  tail.lines = tlines
  for i = at, block.n - 1 do
    local line = lines[i]
    tlines[i - at] = line
    if line.kind == ML_CONT then
      tail.ncont = tail.ncont + 1
      block.ncont = block.ncont - 1
    end
    if holder_get(block, i) then
      holder_set(tail, i - at)
      holder_clear(block, i)
    end
  end
  tail.n, block.n = block.n - at, at
  block.stale = true
  tail.stale = true
  return tail
end

---@param block CsvView.Store.Block
---@param from integer
---@param n integer
---@param delta integer
local function shift_holders_up(block, from, n, delta)
  for i = n - 1, from, -1 do
    if holder_get(block, i) then
      holder_set(block, i + delta)
      holder_clear(block, i)
    else
      holder_clear(block, i + delta)
    end
  end
end

---@param block CsvView.Store.Block
---@param from integer
---@param n integer
---@param delta integer
local function shift_holders_down(block, from, n, delta)
  for i = from, n - 1 do
    if holder_get(block, i) then
      holder_set(block, i - delta)
      holder_clear(block, i)
    else
      holder_clear(block, i - delta)
    end
  end
end

---@param block CsvView.Store.Block
function Store.reset_block_bmax(block)
  if block.bmax and block.bnc > 0 then
    for k = 0, block.bnc - 1 do
      block.bmax[k] = -1
    end
  end
  block.bnc = 0
  ffi.fill(block.holders, HOLDER_WORDS * 4, 0)
  block.stale = false
end

--- Fold a row's display widths into `block.bmax` / `block.bnc` and set its holder bit if it
--- meets or raises any column maximum.
---@param block CsvView.Store.Block
---@param slot integer 0-based line slot within `block`
---@param col_offset integer 0-based starting column index (e.g. `skipped` for continuations)
---@param widths ffi.cdata* int32_t[]
---@param widths_offset integer 0-based starting index in `widths`
---@param field_count integer
function Store.fold_widths(block, slot, col_offset, widths, widths_offset, field_count)
  if field_count <= 0 then
    return
  end
  local max_col = col_offset + field_count
  if max_col > block.bmax_cap then
    ensure_bmax(block, max_col)
  end
  if max_col > block.bnc then
    block.bnc = max_col
  end
  local col_max = block.bmax
  ---@cast col_max -nil ensure_bmax above allocated it
  local is_holder = false
  for j = 0, field_count - 1 do
    local col_idx = col_offset + j
    local field_width = widths[widths_offset + j]
    local existing_max = col_max[col_idx]
    if field_width >= existing_max then
      if field_width > existing_max then
        col_max[col_idx] = field_width
      end
      is_holder = true
    end
  end
  if is_holder then
    holder_set(block, slot)
  end
end

Store.ensure_bmax = ensure_bmax
Store.holder_get = holder_get
Store.holder_set = holder_set

---@param delim_len integer
---@return CsvView.Store
function Store:new(delim_len)
  local obj = setmetatable({ delim_len = delim_len }, self)
  obj:reset()
  return obj
end

---@param nlines? integer Fill with this many placeholder lines
function Store:reset(nlines)
  self.blocks = {}
  self.nlines, self.ncont = 0, 0
  self._lp, self._cp = {}, {}
  self._dirty_from = 1
  self._uniform = true
  if nlines then
    self:insert_placeholders(1, nlines)
  end
end

---@return boolean
function Store:is_uniform()
  return self._uniform
end

--- Copy precomputed column maxima and holder bitmask into `block`.
---@param block CsvView.Store.Block
---@param col_max_src ffi.cdata*? const int32_t*
---@param max_cols integer
---@param holders_src ffi.cdata* const uint32_t* (HOLDER_WORDS elements)
local function apply_block_widths(block, col_max_src, max_cols, holders_src)
  local old_bnc = block.bnc
  if max_cols > 0 and col_max_src ~= nil then
    ensure_bmax(block, max_cols)
    ffi.copy(block.bmax, col_max_src, max_cols * 4)
  end
  if block.bmax and old_bnc > max_cols then
    for k = max_cols, old_bnc - 1 do
      block.bmax[k] = -1
    end
  end
  block.bnc = max_cols
  ffi.copy(block.holders, holders_src, HOLDER_WORDS * 4)
  block.stale = false
  block.all_placeholder = false
end

--- Commit a uniform single-line block (all rows share the same field count, no comments/multiline).
---@param block_idx integer 1-based block index in `self.blocks`
---@param field_count integer
---@param col_max_src ffi.cdata*? const int32_t*
---@param max_cols integer
---@param holders_src ffi.cdata* const uint32_t*
function Store:commit_uniform_block(block_idx, field_count, col_max_src, max_cols, holders_src)
  local block = self.blocks[block_idx]
  if block.ncont > 0 then
    self.ncont = self.ncont - block.ncont
    block.ncont = 0
    self:_dirty(block_idx)
  end
  apply_block_widths(block, col_max_src, max_cols, holders_src)
  block.uniform_nf = field_count
  block.lines = nil
end

--- Drop a block's per-line array when every row is a terminated single-line record with the
--- same field count. This is the layout `commit_uniform_block` stores directly, so blocks
--- committed one line at a time end up as small as blocks from the parallel scanner.
---@param block_idx integer 1-based block index in `self.blocks`
---@return boolean compacted
function Store:compact_block(block_idx)
  local block = self.blocks[block_idx]
  local lines = block and block.lines
  if not lines or block.n == 0 then
    return false
  end
  local nf = lines[0].nf
  for i = 0, block.n - 1 do
    local line = lines[i]
    -- Placeholders fail the flags check, so partly scanned blocks are kept as they are.
    if line.kind ~= SINGLE or line.flags ~= TERMINATED or line.nf ~= nf or line.skipped ~= 0 or line.aux ~= 0 then
      return false
    end
  end
  block.uniform_nf = nf
  block.lines = nil
  return true
end

--- Commit a non-uniform block from parallel-scanned per-row metadata arrays.
--- Rows in `[first_row, end_row)` are populated from the arrays; rows outside are marked `PLACEHOLDER`.
---@param block_idx integer 1-based block index in `self.blocks`
---@param first_row integer 0-based inclusive start row within block
---@param end_row integer 0-based exclusive end row within block
---@param nf_arr ffi.cdata*
---@param aux_arr ffi.cdata*
---@param skipped_arr ffi.cdata*
---@param kind_arr ffi.cdata*
---@param flags_arr ffi.cdata*
---@param col_max_src ffi.cdata*? const int32_t*
---@param max_cols integer
---@param holders_src ffi.cdata* const uint32_t*
function Store:commit_block_rows(
  block_idx,
  first_row,
  end_row,
  nf_arr,
  aux_arr,
  skipped_arr,
  kind_arr,
  flags_arr,
  col_max_src,
  max_cols,
  holders_src
)
  local block = self.blocks[block_idx]
  local old_ncont = block.ncont
  apply_block_widths(block, col_max_src, max_cols, holders_src)
  block.uniform_nf = nil

  local lines = materialize_block(block)
  local block_rows = block.n
  local ncont = 0
  for row = first_row, end_row - 1 do
    local row_kind = kind_arr[row]
    local line_entry = lines[row]
    line_entry.nf = nf_arr[row]
    line_entry.aux = aux_arr[row]
    line_entry.skipped = skipped_arr[row]
    line_entry.kind = row_kind
    line_entry.flags = flags_arr[row]
    if row_kind == ML_CONT then
      ncont = ncont + 1
    end
  end
  for row = 0, first_row - 1 do
    local line_entry = lines[row]
    line_entry.nf, line_entry.aux, line_entry.skipped, line_entry.kind, line_entry.flags = 0, 0, 0, SINGLE, PLACEHOLDER
  end
  for row = end_row, block_rows - 1 do
    local line_entry = lines[row]
    line_entry.nf, line_entry.aux, line_entry.skipped, line_entry.kind, line_entry.flags = 0, 0, 0, SINGLE, PLACEHOLDER
  end

  block.ncont = ncont
  if ncont ~= old_ncont then
    self.ncont = self.ncont + (ncont - old_ncont)
    self:_dirty(block_idx)
  end
end

--- Reset a speculated block back to untouched placeholders and clear its column maxima / holders.
---@param block_idx integer 1-based block index in `self.blocks`
function Store:reset_block(block_idx)
  local block = self.blocks[block_idx]
  if block.ncont > 0 then
    self.ncont = self.ncont - block.ncont
    block.ncont = 0
    self:_dirty(block_idx)
  end
  block.lines = nil
  block.uniform_nf = nil
  block.all_placeholder = true
  Store.reset_block_bmax(block)
end

--- Mark a block's column maxima as stale so `_recompute_globals` rescans it.
---@param block_idx integer 1-based block index in `self.blocks`
function Store:mark_block_stale(block_idx)
  self.blocks[block_idx].stale = true
end

--- Fold a single row's display widths into `self.blocks[block_idx]`.
---@param block_idx integer 1-based block index in `self.blocks`
---@param slot integer 0-based line slot within block
---@param col_offset integer 0-based starting column index
---@param widths ffi.cdata*
---@param widths_offset integer 0-based starting index in `widths`
---@param field_count integer
function Store:fold_block_widths(block_idx, slot, col_offset, widths, widths_offset, field_count)
  Store.fold_widths(self.blocks[block_idx], slot, col_offset, widths, widths_offset, field_count)
end

---@param index integer
function Store:_dirty(index)
  local from = self._dirty_from
  if not from or index < from then
    self._dirty_from = index
  end
end

---@return integer[] lp First line number of each block
---@return integer[] cp Continuation lines before each block
function Store:prefixes()
  local lp, cp = self._lp, self._cp
  local from = self._dirty_from
  if from then
    local blocks = self.blocks
    local lnum, cont = 1, 0
    if from > 1 then
      local prev = blocks[from - 1]
      lnum = lp[from - 1] + prev.n
      cont = cp[from - 1] + prev.ncont
    end
    for i = from, #blocks do
      local block = blocks[i]
      lp[i], cp[i] = lnum, cont
      lnum, cont = lnum + block.n, cont + block.ncont
    end
    for i = #blocks + 1, #lp do
      lp[i], cp[i] = nil, nil
    end
    -- Since no block can exceed CAP, this equality proves all preceding blocks are full.
    self._uniform = #blocks == 0 or lnum - blocks[#blocks].n == (#blocks - 1) * CAP + 1
    self._dirty_from = nil
  end
  return lp, cp
end

---@param lnum integer
---@return CsvView.Store.Block? block nil when `lnum` is out of range
---@return integer slot 0-based slot within `block`
---@return integer index 1-based block index
function Store:locate(lnum)
  if lnum < 1 or lnum > self.nlines or lnum % 1 ~= 0 then
    ---@diagnostic disable-next-line: missing-return-value
    return nil
  end
  if self._uniform then
    local index = math.floor((lnum - 1) / CAP) + 1
    return self.blocks[index], (lnum - 1) % CAP, index
  end
  local lp = self:prefixes()
  local low, high = 1, #self.blocks
  while low < high do
    local mid = math.floor((low + high + 1) / 2)
    if lp[mid] <= lnum then
      low = mid
    else
      high = mid - 1
    end
  end
  return self.blocks[low], lnum - lp[low], low
end

---@param lnum integer
---@return integer? kind nil when `lnum` is out of range
---@return integer nf
---@return integer skipped
---@return integer aux
---@return integer flags
function Store:line(lnum)
  local block, i = self:locate(lnum)
  if block then
    local unf = block.uniform_nf
    if unf ~= nil then
      return SINGLE, unf, 0, 0, TERMINATED
    end
    if block.all_placeholder then
      return SINGLE, 0, 0, 0, PLACEHOLDER
    end
    -- Neither uniform nor all placeholders, so the block is materialized.
    local lines = block.lines
    ---@cast lines -nil
    local line = lines[i]
    return line.kind, line.nf, line.skipped, line.aux, line.flags
  end
  ---@diagnostic disable-next-line: missing-return-value
  return nil
end

---@param lnum integer
---@return integer first
---@return integer last
function Store:record_range(lnum)
  local kind, _, _, aux = self:line(lnum)
  if not kind then
    error(string.format("Row out of bounds lnum=%d", lnum))
  end
  if kind == ML_CONT then
    local start = lnum - aux
    local _, _, _, end_offset = self:line(start)
    if not end_offset then
      error(string.format("Start row not found for lnum=%d", lnum))
    end
    return start, start + end_offset
  end
  return lnum, kind == ML_START and lnum + aux or lnum
end

-- Structural commit: stores line metadata (no per-field pools) and tracks holder staleness.
---@param lnum integer
---@param kind integer
---@param aux integer
---@param skipped integer
---@param terminated boolean
---@param nf integer
---@return CsvView.Store.Block block
---@return integer slot
function Store:commit_structure(lnum, kind, aux, skipped, terminated, nf)
  local block, i, index = self:locate(lnum)
  ---@cast block -nil Callers commit lines that are already in the store
  local lines = materialize_block(block)
  local line = lines[i]
  local old_kind = line.kind
  if holder_get(block, i) then
    block.stale = true
    holder_clear(block, i)
  end
  if old_kind ~= kind and (kind == ML_CONT or old_kind == ML_CONT) then
    local delta = kind == ML_CONT and 1 or -1
    block.ncont = block.ncont + delta
    self.ncont = self.ncont + delta
    self:_dirty(index + 1)
  end
  line.nf, line.aux, line.skipped = nf, aux, skipped
  line.kind, line.flags = kind, terminated and TERMINATED or 0
  return block, i
end

---@param at integer
---@param count integer
function Store:insert_placeholders(at, count)
  if count == 0 then
    return
  end
  local blocks = self.blocks
  -- Initial construction and appends retain the uniform layout.
  if at == self.nlines + 1 then
    while count > 0 do
      local block = blocks[#blocks]
      if not block or block.n == CAP then
        block = new_block(true)
        blocks[#blocks + 1] = block
        self:_dirty(#blocks)
      end
      local take = math.min(count, CAP - block.n)
      if not block.all_placeholder then
        local lines = materialize_block(block)
        for i = block.n, block.n + take - 1 do
          lines[i] = placeholder
          holder_clear(block, i)
        end
      end
      block.n = block.n + take
      self.nlines = self.nlines + take
      count = count - take
    end
    return
  end

  local block, slot, index = self:locate(at)
  ---@cast block -nil Appends returned above, so `at` is an existing line
  local first = index
  if count > CAP - block.n and count <= CAP / 2 and block.n > 1 then
    local split = math.floor(block.n / 2)
    local tail = split_block(block, split)
    table.insert(blocks, index + 1, tail)
    if slot > split then
      block, slot, index = tail, slot - split, index + 1
    end
  end

  local suffix
  if count > CAP - block.n and slot < block.n then
    suffix = split_block(block, slot)
  end
  local take = math.min(count, CAP - block.n) --[[@as integer]]
  if not block.all_placeholder then
    local lines = materialize_block(block)
    for i = block.n - 1, slot, -1 do
      lines[i + take] = lines[i]
    end
    shift_holders_up(block, slot, block.n, take)
    for i = slot, slot + take - 1 do
      lines[i] = placeholder
      holder_clear(block, i)
    end
  end
  block.n = block.n + take
  local remaining = count - take
  while remaining > 0 do
    index = index + 1
    local added = new_block(true)
    added.n = math.min(remaining, CAP)
    table.insert(blocks, index, added)
    remaining = remaining - added.n
  end
  if suffix then
    table.insert(blocks, index + 1, suffix)
  end
  self.nlines = self.nlines + count
  self._uniform = false
  self:_dirty(first)
end

---@param at integer
---@param count integer
function Store:remove(at, count)
  if count == 0 then
    return
  end
  local blocks = self.blocks
  local _, slot, index = self:locate(at)
  local first = index
  local remaining = count
  while remaining > 0 do
    local block = blocks[index]
    local take = math.min(remaining, block.n - slot) --[[@as integer]]
    for i = slot, slot + take - 1 do
      if holder_get(block, i) then
        block.stale = true
        holder_clear(block, i)
      end
    end
    local lines = block.lines
    if lines then
      for i = slot, slot + take - 1 do
        if lines[i].kind == ML_CONT then
          block.ncont = block.ncont - 1
          self.ncont = self.ncont - 1
        end
      end
      for i = slot + take, block.n - 1 do
        lines[i - take] = lines[i]
      end
    end
    shift_holders_down(block, slot + take, block.n, take)
    block.n = block.n - take
    remaining = remaining - take
    if block.n == 0 then
      table.remove(blocks, index)
    else
      index = index + 1
    end
    slot = 0
  end

  -- Coalesce adjacent underfilled blocks around the splice.
  for i = math.min(index, #blocks - 1), math.max(first - 1, 1), -1 do
    local left, right = blocks[i], blocks[i + 1]
    if right and left.n + right.n <= CAP then
      local old_left_n = left.n
      local both_empty = left.all_placeholder and right.all_placeholder
      local same_field_count = left.uniform_nf ~= nil and left.uniform_nf == right.uniform_nf
      if not both_empty and not same_field_count then
        local llines = materialize_block(left)
        local rlines = materialize_block(right)
        for j = 0, right.n - 1 do
          llines[old_left_n + j] = rlines[j]
        end
      end
      left.n = old_left_n + right.n
      left.ncont = left.ncont + right.ncont
      for j = 0, right.n - 1 do
        if holder_get(right, j) then
          holder_set(left, old_left_n + j)
        else
          holder_clear(left, old_left_n + j)
        end
      end
      if left.stale or right.stale then
        left.stale = true
      elseif right.bnc > 0 then
        ensure_bmax(left, right.bnc)
        if right.bnc > left.bnc then
          left.bnc = right.bnc
        end
        local lb, rb = left.bmax, right.bmax
        -- `right.bnc > 0` means `rb` exists, and ensure_bmax just allocated `lb`.
        ---@cast lb -nil
        ---@cast rb -nil
        for c = 0, right.bnc - 1 do
          if rb[c] > lb[c] then
            lb[c] = rb[c]
          end
        end
      end
      table.remove(blocks, i + 1)
    end
  end
  self.nlines = self.nlines - count
  self._uniform = false
  self:_dirty(math.max(first - 1, 1))
end

---@param lnum number
---@return integer? row nil past the last line
function Store:physical_to_logical(lnum)
  lnum = math.max(0, math.floor(lnum)) --[[@as integer]]
  if lnum > self.nlines then
    return nil
  end
  if self.ncont == 0 or lnum == 0 then
    return lnum
  end
  local block, slot, index = self:locate(lnum)
  ---@cast block -nil `lnum` was bounds-checked above
  local _, cp = self:prefixes()
  local logical = lnum - cp[index]
  if block.ncont > 0 then
    -- Continuation lines exist only in materialized blocks.
    local lines = block.lines
    ---@cast lines -nil
    for i = 0, slot do
      if lines[i].kind == ML_CONT then
        logical = logical - 1
      end
    end
  end
  return logical
end

---@param row_idx integer
---@return integer? lnum nil when `row_idx` is out of range
function Store:logical_to_physical(row_idx)
  if row_idx < 1 or row_idx > self.nlines - self.ncont or row_idx % 1 ~= 0 then
    return nil
  end
  if self.ncont == 0 then
    return row_idx
  end
  local lp, cp = self:prefixes()
  local blocks = self.blocks
  local low, high = 1, #blocks
  while low < high do
    local mid = math.floor((low + high + 1) / 2)
    local preceding = lp[mid] - 1 - cp[mid]
    if preceding < row_idx then
      low = mid
    else
      high = mid - 1
    end
  end
  local within = row_idx - (lp[low] - 1 - cp[low])
  local block = blocks[low]
  if block.ncont == 0 then
    return lp[low] + within - 1
  end
  -- Continuation lines exist only in materialized blocks.
  local lines = block.lines
  ---@cast lines -nil
  for i = 0, block.n - 1 do
    local kind = lines[i].kind
    if kind ~= ML_CONT then
      within = within - 1
      if within == 0 then
        return lp[low] + i
      end
    end
  end
  return nil
end

return Store
