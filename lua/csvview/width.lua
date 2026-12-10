--- Three-tier display-width engine matching Neovim's `strdisplaywidth` / `linetabsize_col`:
---   - Tier 0 (ASCII fast path): printable ASCII bytes (`0x20..0x7E`) have width = byte length.
---   - Tier 1 (BMP codepoint cache `cw[65536]`): decodes 2/3-byte UTF-8 in LuaJIT and looks up
---     codepoints lazily learned from Neovim (`utf_ptr2cells` / `utfc_ptr2len` / `linetabsize_col`).
---     Values: `0` = uncached, `255` = unsafe/context-sensitive, else `cells + 1`.
---   - Tier 2 (fallback): calls Neovim's `linetabsize_col` (or `vim.fn.strdisplaywidth`) for tabs,
---     control chars, non-BMP (emoji), invalid UTF-8, and combining/context-sensitive codepoints.
---
--- Why Tier 1 (`cw[65536]`) cannot simply be replaced by Tier 0 + `linetabsize_col`:
---   1. Parallel workers (`uv.new_thread`) cannot call Neovim's `linetabsize_col` because it is
---      main-thread-only and reads editor/window state (`curwin`). Without the shared read-only
---      `cw` table, every row containing any non-ASCII character (e.g. CJK/UTF-8) would be deferred
---      to `slow_rows` and re-scanned single-threaded on the main thread, eliminating parallelism.
---   2. Even on the main thread, `linetabsize_col` requires copying each field to a scratch buffer
---      and crossing the FFI boundary, making CJK-heavy CSVs significantly slower.
---   3. Learning codepoints lazily from Neovim avoids bundling Unicode width tables while staying
---      consistent with `'ambiwidth'`, `'isprint'`, and `'emoji'` (reset on option changes).

local bit = require("bit")
local ffi = require("ffi")

local band, bor, lshift = bit.band, bit.bor, bit.lshift
local C = ffi.C

local M = {}

local cw = ffi.new("uint8_t[?]", 65536)
M.table = cw

local buf_size = 8192
local char_buf = ffi.new("unsigned char[?]", buf_size + 1)
local probe_buf = ffi.new("unsigned char[16]")

local function ensure_buf(len)
  if len >= buf_size then
    buf_size = math.max(buf_size * 2, len + 1)
    char_buf = ffi.new("unsigned char[?]", buf_size + 1)
  end
end

local has_linetabsize = false
local linetabsize_void = ffi.typeof("void *")
do
  pcall(ffi.cdef, "int linetabsize_col(int startcol, unsigned char *s);")
  local ok, w = pcall(function()
    probe_buf[0], probe_buf[1] = 97, 0
    return C.linetabsize_col(0, ffi.cast(linetabsize_void, probe_buf))
  end)
  has_linetabsize = ok and w == 1
end

local has_utf_cells = false
do
  pcall(ffi.cdef, "int utf_ptr2cells(const unsigned char *p);")
  pcall(ffi.cdef, "int utfc_ptr2len(const unsigned char *p);")
  local ok, cells, clen = pcall(function()
    -- U+65E5 ('日'): E6 97 A5
    probe_buf[0], probe_buf[1], probe_buf[2], probe_buf[3] = 0xE6, 0x97, 0xA5, 0
    local vp = ffi.cast(linetabsize_void, probe_buf)
    return C.utf_ptr2cells(vp), C.utfc_ptr2len(vp)
  end)
  has_utf_cells = ok and cells == 2 and clen == 3
end

M.has_linetabsize = has_linetabsize
M.has_utf_cells = has_utf_cells

local last_ambiwidth = nil
local last_isprint = nil
local last_emoji = nil

--- Reset the BMP codepoint width cache (e.g. at buffer parse start or option change).
function M.reset()
  ffi.fill(cw, 65536, 0)
  last_ambiwidth = vim.o.ambiwidth
  last_isprint = vim.o.isprint
  last_emoji = vim.o.emoji
end

--- Reset only if relevant Neovim display-width options changed.
function M.sync_options()
  local aw, ip, em = vim.o.ambiwidth, vim.o.isprint, vim.o.emoji
  if aw ~= last_ambiwidth or ip ~= last_isprint or em ~= last_emoji then
    ffi.fill(cw, 65536, 0)
    last_ambiwidth = aw
    last_isprint = ip
    last_emoji = em
  end
end

--- Learn a BMP codepoint's display width safely via Neovim's utf_ptr2cells / utfc_ptr2len.
---@param cp integer BMP codepoint in [0x80, 0xFFFF]
---@param p ffi.cdata* const uint8_t*
---@param idx integer byte index in p
---@param len integer 2 or 3
---@return integer encoded 255 = unsafe, else cells + 1
function M.learn(cp, p, idx, len)
  local v = 255
  if
    has_utf_cells
    and cp >= 0xA0
    and not (cp >= 0x1100 and cp <= 0x11FF)
    and not (cp >= 0x2000 and cp <= 0x206F)
    and not (cp >= 0xA960 and cp <= 0xA97F)
    and not (cp >= 0xD7B0 and cp <= 0xD7FF)
    and not (cp >= 0xFE00 and cp <= 0xFE0F)
    and cp ~= 0xFEFF
    and cp < 0xFFF0
  then
    probe_buf[0] = 97 -- 'a'
    for k = 0, len - 1 do
      probe_buf[1 + k] = p[idx + k]
    end
    probe_buf[1 + len] = 97 -- 'a'
    probe_buf[2 + len] = 0
    local p1 = ffi.cast(linetabsize_void, probe_buf + 1)
    local cells = C.utf_ptr2cells(p1)
    if
      cells > 0
      and cells <= 4
      and C.utfc_ptr2len(ffi.cast(linetabsize_void, probe_buf)) == 1
      and C.utfc_ptr2len(p1) == len
    then
      -- Also verify linetabsize_col agrees (catches any special 'isprint' / 'listchars' cases)
      if has_linetabsize then
        probe_buf[1 + len] = 0
        if C.linetabsize_col(0, p1) == cells then
          v = cells + 1
        end
      else
        v = cells + 1
      end
    end
  end
  cw[cp] = v
  return v
end

--- Tier 2 fallback: exact Neovim display width via linetabsize_col (or strdisplaywidth).
---@param p ffi.cdata* const uint8_t*
---@param s integer 0-based start offset
---@param e integer 0-based exclusive end offset
---@param from_memline? boolean true if p comes from ml_get_buf (where 0x0A encodes NUL)
---@return integer
function M.slow_width_ptr(p, s, e, from_memline)
  local len = e - s
  if len <= 0 then
    return 0
  end
  ensure_buf(len)
  ffi.copy(char_buf, p + s, len)
  char_buf[len] = 0
  if from_memline then
    for k = 0, len - 1 do
      if char_buf[k] == 0x0A then
        char_buf[k] = 0
      end
    end
  end
  if has_linetabsize then
    return C.linetabsize_col(s, ffi.cast(linetabsize_void, char_buf)) - s
  end
  return vim.fn.strdisplaywidth(ffi.string(char_buf, len), s)
end

--- Exact display width of byte slice [s, e) of pointer p.
---@param p ffi.cdata* const uint8_t*
---@param s integer 0-based start offset
---@param e integer 0-based exclusive end offset
---@param from_memline? boolean
---@return integer
function M.field_width_ptr(p, s, e, from_memline)
  local w = 0
  local i = s
  while i < e do
    local b = p[i]
    if b < 0x80 then
      if b < 0x20 or b == 0x7F then
        return M.slow_width_ptr(p, s, e, from_memline)
      end
      w = w + 1
      i = i + 1
    elseif b >= 0xC2 and b < 0xE0 then
      if i + 1 >= e then
        return M.slow_width_ptr(p, s, e, from_memline)
      end
      local b1 = p[i + 1]
      if band(b1, 0xC0) ~= 0x80 then
        return M.slow_width_ptr(p, s, e, from_memline)
      end
      local cp = bor(lshift(band(b, 0x1F), 6), band(b1, 0x3F))
      local v = cw[cp]
      if v == 0 then
        v = M.learn(cp, p, i, 2)
      end
      if v == 255 then
        return M.slow_width_ptr(p, s, e, from_memline)
      end
      w = w + v - 1
      i = i + 2
    elseif b >= 0xE0 and b < 0xF0 then
      if i + 2 >= e then
        return M.slow_width_ptr(p, s, e, from_memline)
      end
      local b1, b2 = p[i + 1], p[i + 2]
      if band(b1, 0xC0) ~= 0x80 or band(b2, 0xC0) ~= 0x80 then
        return M.slow_width_ptr(p, s, e, from_memline)
      end
      local cp = bor(lshift(band(b, 0x0F), 12), lshift(band(b1, 0x3F), 6), band(b2, 0x3F))
      if cp < 0x800 or (cp >= 0xD800 and cp <= 0xDFFF) then
        return M.slow_width_ptr(p, s, e, from_memline)
      end
      local v = cw[cp]
      if v == 0 then
        v = M.learn(cp, p, i, 3)
      end
      if v == 255 then
        return M.slow_width_ptr(p, s, e, from_memline)
      end
      w = w + v - 1
      i = i + 3
    else
      return M.slow_width_ptr(p, s, e, from_memline)
    end
  end
  return w
end

--- Pre-learn any unknown BMP codepoints in a line buffer (called on main thread before parallel worker threads).
---@param p ffi.cdata* const uint8_t*
---@param n integer
function M.prewarm_ptr(p, n)
  local i = 0
  while i < n do
    local b = p[i]
    if b >= 0xC2 and b < 0xE0 and i + 1 < n and band(p[i + 1], 0xC0) == 0x80 then
      local cp = bor(lshift(band(b, 0x1F), 6), band(p[i + 1], 0x3F))
      if cw[cp] == 0 then
        M.learn(cp, p, i, 2)
      end
      i = i + 2
    elseif b >= 0xE0 and b < 0xF0 and i + 2 < n and band(p[i + 1], 0xC0) == 0x80 and band(p[i + 2], 0xC0) == 0x80 then
      local cp = bor(lshift(band(b, 0x0F), 12), lshift(band(p[i + 1], 0x3F), 6), band(p[i + 2], 0x3F))
      if cp >= 0x800 and not (cp >= 0xD800 and cp <= 0xDFFF) and cw[cp] == 0 then
        M.learn(cp, p, i, 3)
      end
      i = i + 3
    else
      i = i + 1
    end
  end
end

return M
