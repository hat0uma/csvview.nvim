local bit = require("bit")
local ffi = require("ffi")
local band, rshift = bit.band, bit.rshift

ffi.cdef([[
  typedef struct {
    uint32_t fbase;
    uint32_t nf;
    int32_t aux;
    int32_t skipped;
    uint8_t kind;
    uint8_t flags;
  } csvview_line_t;
]])

local CAP = 1024
local COMMENT, SINGLE, ML_START, ML_CONT = 0, 1, 2, 3
local TERMINATED, HAS_WIDE, PLACEHOLDER = 1, 2, 4
local WIDE = 0x7fff
local lines_t = ffi.typeof("csvview_line_t[?]")
local u16 = ffi.typeof("uint16_t[?]")
local u32 = ffi.typeof("uint32_t[?]")
local placeholder = ffi.new("csvview_line_t", { kind = SINGLE, flags = PLACEHOLDER })

---@class CsvView.Store
local Store = {
  CAP = CAP,
  COMMENT = COMMENT,
  SINGLE = SINGLE,
  ML_START = ML_START,
  ML_CONT = ML_CONT,
  TERMINATED = TERMINATED,
  HAS_WIDE = HAS_WIDE,
  PLACEHOLDER = PLACEHOLDER,
}
Store.__index = Store

local function new_block()
  return {
    lines = lines_t(CAP),
    n = 0,
    ncont = 0,
    ncomment = 0,
    fcap = 0,
    fused = 0,
    fdead = 0,
    fend_is32 = false,
  }
end

local function resize_pool(block, capacity, is32)
  local fend = (is32 and u32 or u16)(capacity)
  local fwn = u16(capacity)
  local used = block.fused
  if used > 0 then
    if is32 and not block.fend_is32 then
      for i = 0, used - 1 do
        fend[i] = block.fend[i]
      end
    else
      ffi.copy(fend, block.fend, used * (is32 and 4 or 2))
    end
    ffi.copy(fwn, block.fwn, used * 2)
  end
  block.fend, block.fwn = fend, fwn
  block.fcap, block.fend_is32 = capacity, is32
end

local function ensure_pool(block, needed, is32)
  if needed > block.fcap or (is32 and not block.fend_is32) then
    local capacity = block.fcap
    if needed > capacity then
      capacity = math.max(capacity * 2, needed, 64)
    end
    resize_pool(block, capacity, is32 or block.fend_is32)
  end
end

local function adjust_kind(block, kind, delta)
  if kind == ML_CONT then
    block.ncont = block.ncont + delta
  elseif kind == COMMENT then
    block.ncomment = block.ncomment + delta
  end
end

local function clear_wide(block, line)
  if band(line.flags, HAS_WIDE) ~= 0 then
    for slot = line.fbase, line.fbase + line.nf - 1 do
      block.wide[slot] = nil
    end
  end
end

-- The source and destination pools belong to distinct blocks.
local function copy_line(dst, di, src, si)
  local old = src.lines[si]
  dst.lines[di] = old
  local line = dst.lines[di]
  line.fbase = dst.fused
  adjust_kind(dst, old.kind, 1)
  local nf = old.nf
  if nf == 0 then
    return
  end

  local base = dst.fused
  ensure_pool(dst, base + nf, src.fend[old.fbase + nf - 1] > 0xffff)
  for i = 0, nf - 1 do
    dst.fend[base + i] = src.fend[old.fbase + i]
    dst.fwn[base + i] = src.fwn[old.fbase + i]
  end
  if band(old.flags, HAS_WIDE) ~= 0 then
    dst.wide = dst.wide or {}
    for i = 0, nf - 1 do
      dst.wide[base + i] = src.wide[old.fbase + i]
    end
  end
  dst.fused = base + nf
end

local function compact(block)
  local fresh = new_block()
  local capacity = block.fused - block.fdead
  if capacity > 0 then
    resize_pool(fresh, capacity, block.fend_is32)
  end
  for i = 0, block.n - 1 do
    copy_line(fresh, i, block, i)
  end
  block.lines = fresh.lines
  block.fend, block.fwn, block.wide = fresh.fend, fresh.fwn, fresh.wide
  block.fused, block.fcap, block.fdead = fresh.fused, fresh.fcap, 0
end

local function maybe_compact(block)
  if block.fused > 4096 and block.fdead > block.fused / 2 then
    compact(block)
  end
end

local function split_block(block, at)
  local tail = new_block()
  for i = at, block.n - 1 do
    local line = block.lines[i]
    copy_line(tail, i - at, block, i)
    adjust_kind(block, line.kind, -1)
    clear_wide(block, line)
    block.fdead = block.fdead + line.nf
  end
  tail.n, block.n = block.n - at, at
  maybe_compact(block)
  return tail
end

function Store:new(delim_len)
  local obj = setmetatable({ delim_len = delim_len }, self)
  obj:reset()
  return obj
end

function Store:reset(nlines)
  self.blocks = {}
  self.nlines, self.ncont, self.ncomment = 0, 0, 0
  self._lp, self._cp, self._mp = {}, {}, {}
  self._dirty_from = 1
  self._uniform = true
  self._building = nlines ~= nil
  if nlines then
    self:insert_placeholders(1, nlines)
  end
end

function Store:count()
  return self.nlines
end

function Store:_dirty(index)
  local from = self._dirty_from
  if not from or index < from then
    self._dirty_from = index
  end
end

function Store:prefixes()
  local lp, cp, mp = self._lp, self._cp, self._mp
  local from = self._dirty_from
  if from then
    local blocks = self.blocks
    local lnum, cont, comments = 1, 0, 0
    if from > 1 then
      local prev = blocks[from - 1]
      lnum = lp[from - 1] + prev.n
      cont = cp[from - 1] + prev.ncont
      comments = mp[from - 1] + prev.ncomment
    end
    for i = from, #blocks do
      local block = blocks[i]
      lp[i], cp[i], mp[i] = lnum, cont, comments
      lnum, cont, comments = lnum + block.n, cont + block.ncont, comments + block.ncomment
    end
    for i = #blocks + 1, #lp do
      lp[i], cp[i], mp[i] = nil, nil, nil
    end
    -- Since no block can exceed CAP, this equality proves all preceding blocks are full.
    self._uniform = #blocks == 0 or lnum - blocks[#blocks].n == (#blocks - 1) * CAP + 1
    self._dirty_from = nil
  end
  return lp, cp, mp
end

function Store:locate(lnum)
  if lnum < 1 or lnum > self.nlines or lnum % 1 ~= 0 then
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

function Store:line(lnum)
  local block, i = self:locate(lnum)
  if block then
    local line = block.lines[i]
    return line.kind, line.nf, line.skipped, line.aux, line.flags
  end
end

function Store:fields(lnum)
  local block, i = self:locate(lnum)
  if block then
    local line = block.lines[i]
    return block, line.fbase, line.nf, band(line.flags, HAS_WIDE) ~= 0
  end
end

function Store.width(block, slot, has_wide)
  local width = rshift(block.fwn[slot], 1)
  if has_wide and width == WIDE then
    return block.wide[slot]
  end
  return width
end

-- i is a 1-based index within this physical line.
function Store:field(lnum, i)
  local block, base, nf, has_wide = self:fields(lnum)
  if not block or i < 1 or i > nf or i % 1 ~= 0 then
    return nil
  end
  local slot = base + i - 1
  local start = i == 1 and 0 or block.fend[slot - 1] + self.delim_len
  return start, block.fend[slot], Store.width(block, slot, has_wide), band(block.fwn[slot], 1) ~= 0
end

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

-- fields is a zero-based array of parser segments, offset identifies its first slot.
function Store:commit_line(lnum, kind, aux, skipped, terminated, fields, offset, nf)
  local block, i, index = self:locate(lnum)
  local line = block.lines[i]
  local old_kind = line.kind
  if old_kind ~= kind then
    adjust_kind(block, old_kind, -1)
    adjust_kind(block, kind, 1)
    self.ncont = self.ncont + (kind == ML_CONT and 1 or 0) - (old_kind == ML_CONT and 1 or 0)
    self.ncomment = self.ncomment + (kind == COMMENT and 1 or 0) - (old_kind == COMMENT and 1 or 0)
    self:_dirty(index + 1)
  end

  local base, old_nf = line.fbase, line.nf
  clear_wide(block, line)
  local needed = block.fused
  if nf <= old_nf then
    block.fdead = block.fdead + old_nf - nf
  else
    block.fdead = block.fdead + old_nf
    base = block.fused
    needed = base + nf
  end

  if nf > 0 then
    local is32 = fields[offset + nf - 1].end_offset > 0xffff
    if self._building and block.fcap == 0 then
      -- Most records have the same number of fields. Cap the estimate so
      -- an unusually wide first row cannot reserve an enormous pool.
      local estimated = math.min(nf * block.n, 65536)
      ensure_pool(block, math.max(needed, estimated), is32)
    else
      ensure_pool(block, needed, is32)
    end
    block.fused = needed
  end
  local flags = terminated and TERMINATED or 0
  local wide = block.wide
  local expected_start = 0
  for j = 0, nf - 1 do
    local field = fields[offset + j]
    assert(field.offset == expected_start, "non-contiguous CSV field offsets")
    local slot = base + j
    local width = field.display_width
    block.fend[slot] = field.end_offset
    expected_start = field.end_offset + self.delim_len
    if width >= WIDE then
      wide = wide or {}
      wide[slot] = width
      flags = bit.bor(flags, HAS_WIDE)
      width = WIDE
    end
    block.fwn[slot] = width * 2 + field.is_number
  end
  block.wide = wide
  line.fbase, line.nf, line.aux, line.skipped = base, nf, aux, skipped
  line.kind, line.flags = kind, flags
  maybe_compact(block)
end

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
        block = new_block()
        blocks[#blocks + 1] = block
        self:_dirty(#blocks)
      end
      local take = math.min(count, CAP - block.n)
      for i = block.n, block.n + take - 1 do
        block.lines[i] = placeholder
      end
      block.n = block.n + take
      self.nlines = self.nlines + take
      count = count - take
    end
    return
  end

  local block, slot, index = self:locate(at)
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
  local take = math.min(count, CAP - block.n)
  for i = block.n - 1, slot, -1 do
    block.lines[i + take] = block.lines[i]
  end
  for i = slot, slot + take - 1 do
    block.lines[i] = placeholder
  end
  block.n = block.n + take
  local remaining = count - take
  while remaining > 0 do
    index = index + 1
    local added = new_block()
    added.n = math.min(remaining, CAP)
    for i = 0, added.n - 1 do
      added.lines[i] = placeholder
    end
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
    local take = math.min(remaining, block.n - slot)
    for i = slot, slot + take - 1 do
      local line = block.lines[i]
      adjust_kind(block, line.kind, -1)
      self.ncont = self.ncont - (line.kind == ML_CONT and 1 or 0)
      self.ncomment = self.ncomment - (line.kind == COMMENT and 1 or 0)
      clear_wide(block, line)
      block.fdead = block.fdead + line.nf
    end
    for i = slot + take, block.n - 1 do
      block.lines[i - take] = block.lines[i]
    end
    block.n = block.n - take
    remaining = remaining - take
    if block.n == 0 then
      table.remove(blocks, index)
    else
      maybe_compact(block)
      index = index + 1
    end
    slot = 0
  end

  -- Coalesce adjacent underfilled blocks around the splice.
  for i = math.min(index, #blocks - 1), math.max(first - 1, 1), -1 do
    local left, right = blocks[i], blocks[i + 1]
    if right and left.n + right.n <= CAP then
      for j = 0, right.n - 1 do
        copy_line(left, left.n + j, right, j)
      end
      left.n = left.n + right.n
      table.remove(blocks, i + 1)
    end
  end
  self.nlines = self.nlines - count
  self._uniform = false
  self:_dirty(math.max(first - 1, 1))
end

function Store:shrink_to_fit()
  self._building = false
  for _, block in ipairs(self.blocks) do
    if block.fdead > 0 then
      compact(block)
    elseif block.fused > 0 and block.fused < block.fcap then
      resize_pool(block, block.fused, block.fend_is32)
    end
  end
end

return Store
