--- Three-tier display-width engine matching Neovim's `strdisplaywidth` / `linetabsize_col`:
---   - Tier 0 (ASCII fast path): printable ASCII bytes (`0x20..0x7E`) have width = byte length.
---   - Tier 1 (BMP codepoint cache `cw[0x10000]`): decodes 2/3-byte UTF-8 in LuaJIT and looks up
---     codepoints lazily learned from Neovim (`utf_ptr2cells` / `utfc_ptr2len` / `linetabsize_col`).
---     Values: `CACHE_EMPTY` = uncached, `CACHE_UNSAFE` = context-sensitive, else `cells + CACHE_WIDTH_BIAS`.
---   - Tier 2 (fallback): calls Neovim's `linetabsize_col` (or `vim.fn.strdisplaywidth`) for tabs,
---     control chars, non-BMP (emoji), invalid UTF-8, and combining/context-sensitive codepoints.
---
--- Why Tier 1 (`cw[0x10000]`) cannot simply be replaced by Tier 0 + `linetabsize_col`:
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

-- BMP cache layout (`uint8_t[0x10000]`, indexed by Unicode codepoint U+0000..U+FFFF).
local BMP_SIZE = 0x10000
local CACHE_EMPTY = 0 -- not yet probed via Neovim
local CACHE_UNSAFE = 255 -- must always fall back to Tier 2 (`linetabsize_col`)
local CACHE_WIDTH_BIAS = 1 -- stored value = `cells + 1` so valid widths never collide with `CACHE_EMPTY`
local MAX_SAFE_CELLS = 4 -- reject abnormally wide control/escape expansions from caching

-- ASCII & memline byte constants.
local ASCII_PRINT_MIN = 0x20 -- ' ' (first printable ASCII)
local ASCII_DEL = 0x7F -- DEL control character
local ASCII_LIMIT = 0x80 -- first non-ASCII byte
local ASCII_PROBE = string.byte("a") -- neutral base char for combining-mark probing
local MEMLINE_NUL = 0x0A -- Neovim memline encodes embedded NUL bytes as LF (`\n`)

-- UTF-8 decoding constants (RFC 3629).
local UTF8_CONT_MASK = 0xC0 -- top 2 bits of a continuation byte (`10xxxxxx`)
local UTF8_CONT_TAG = 0x80
local UTF8_CONT_DATA = 0x3F -- lower 6 payload bits of a continuation byte
local UTF8_2B_MIN = 0xC2 -- 0xC0..0xC1 are overlong 2-byte prefixes
local UTF8_2B_DATA = 0x1F -- lower 5 payload bits of a 2-byte lead byte
local UTF8_3B_MIN = 0xE0 -- 3-byte lead range: 0xE0..0xEF
local UTF8_3B_DATA = 0x0F -- lower 4 payload bits of a 3-byte lead byte
local UTF8_4B_MIN = 0xF0 -- 4-byte lead (>= U+10000, non-BMP) always falls back to Tier 2
local UTF8_3B_CP_MIN = 0x0800 -- smallest valid codepoint for 3-byte UTF-8 (rejects overlong)
local UTF16_SURROGATE_MIN = 0xD800 -- UTF-16 surrogates are invalid in UTF-8
local UTF16_SURROGATE_MAX = 0xDFFF

-- Unicode BMP blocks that are context-sensitive (joining, combining, variation selectors, controls)
-- and therefore must never be cached as standalone fixed-width codepoints.
local C1_CTRL_END = 0x00A0 -- U+0080..U+009F: C1 controls (display depends on 'isprint')
local HANGUL_JAMO_MIN = 0x1100 -- U+1100..U+11FF: Hangul Jamo (L/V/T conjoin across codepoints)
local HANGUL_JAMO_MAX = 0x11FF
local GEN_PUNCT_MIN = 0x2000 -- U+2000..U+206F: General Punctuation (ZWJ/ZWNJ, bidi/format controls)
local GEN_PUNCT_MAX = 0x206F
local HANGUL_EXT_A_MIN = 0xA960 -- U+A960..U+A97F: Hangul Jamo Extended-A
local HANGUL_EXT_A_MAX = 0xA97F
local HANGUL_EXT_B_MIN = 0xD7B0 -- U+D7B0..U+D7FF: Hangul Jamo Extended-B
local HANGUL_EXT_B_MAX = 0xD7FF
local VAR_SEL_MIN = 0xFE00 -- U+FE00..U+FE0F: Variation Selectors (e.g. VS16 widens preceding emoji)
local VAR_SEL_MAX = 0xFE0F
local BOM_CP = 0xFEFF -- U+FEFF: BOM / Zero Width No-Break Space
local SPECIALS_MIN = 0xFFF0 -- U+FFF0..U+FFFF: Specials (annotations, replacement char)

local M = {}

local cw = ffi.new("uint8_t[?]", BMP_SIZE)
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

local linetabsize_void = ffi.typeof("void *")
pcall(ffi.cdef, "int linetabsize_col(int startcol, unsigned char *s);")
pcall(ffi.cdef, "int utf_ptr2cells(const unsigned char *p);")
pcall(ffi.cdef, "int utfc_ptr2len(const unsigned char *p);")

local has_linetabsize = pcall(function()
  return C.linetabsize_col(0, ffi.cast(linetabsize_void, "a"))
end)
local has_utf_cells = pcall(function()
  local vp = ffi.cast(linetabsize_void, "a")
  return C.utf_ptr2cells(vp), C.utfc_ptr2len(vp)
end)

M.has_linetabsize = has_linetabsize
M.has_utf_cells = has_utf_cells

local last_ambiwidth = nil
local last_isprint = nil
local last_emoji = nil

--- Check whether a BMP codepoint lies outside known context-sensitive Unicode blocks.
---@param cp integer
---@return boolean
local function is_cacheable_bmp(cp)
  return cp >= C1_CTRL_END
    and not (cp >= HANGUL_JAMO_MIN and cp <= HANGUL_JAMO_MAX)
    and not (cp >= GEN_PUNCT_MIN and cp <= GEN_PUNCT_MAX)
    and not (cp >= HANGUL_EXT_A_MIN and cp <= HANGUL_EXT_A_MAX)
    and not (cp >= HANGUL_EXT_B_MIN and cp <= HANGUL_EXT_B_MAX)
    and not (cp >= VAR_SEL_MIN and cp <= VAR_SEL_MAX)
    and cp ~= BOM_CP
    and cp < SPECIALS_MIN
end

--- Reset the BMP codepoint width cache (e.g. at buffer parse start or option change).
function M.reset()
  ffi.fill(cw, BMP_SIZE, CACHE_EMPTY)
  last_ambiwidth = vim.o.ambiwidth
  last_isprint = vim.o.isprint
  last_emoji = vim.o.emoji
end

--- Reset only if relevant Neovim display-width options changed.
function M.sync_options()
  local aw, ip, em = vim.o.ambiwidth, vim.o.isprint, vim.o.emoji
  if aw ~= last_ambiwidth or ip ~= last_isprint or em ~= last_emoji then
    ffi.fill(cw, BMP_SIZE, CACHE_EMPTY)
    last_ambiwidth = aw
    last_isprint = ip
    last_emoji = em
  end
end

--- Learn a BMP codepoint's display width safely via Neovim's `utf_ptr2cells` / `utfc_ptr2len`.
--- Sandwiches the codepoint between neutral ASCII bytes (`'a' .. cp .. 'a'`) to reject
--- combining marks that attach to a preceding or following character.
---@param cp integer BMP codepoint in `[0x80, 0xFFFF]`
---@param p ffi.cdata* const uint8_t*
---@param idx integer byte index in `p`
---@param len integer UTF-8 byte length (2 or 3)
---@return integer encoded `CACHE_UNSAFE` or `cells + CACHE_WIDTH_BIAS`
function M.learn(cp, p, idx, len)
  local v = CACHE_UNSAFE
  if has_utf_cells and is_cacheable_bmp(cp) then
    probe_buf[0] = ASCII_PROBE
    for k = 0, len - 1 do
      probe_buf[1 + k] = p[idx + k]
    end
    probe_buf[1 + len] = ASCII_PROBE
    probe_buf[2 + len] = 0

    local p1 = ffi.cast(linetabsize_void, probe_buf + 1)
    local cells = C.utf_ptr2cells(p1)
    local standalone_prev = C.utfc_ptr2len(ffi.cast(linetabsize_void, probe_buf)) == 1
    local standalone_next = C.utfc_ptr2len(p1) == len
    if cells > 0 and cells <= MAX_SAFE_CELLS and standalone_prev and standalone_next then
      -- Also verify linetabsize_col agrees (catches any special 'isprint' / 'listchars' cases)
      if has_linetabsize then
        probe_buf[1 + len] = 0
        if C.linetabsize_col(0, p1) == cells then
          v = cells + CACHE_WIDTH_BIAS
        end
      else
        v = cells + CACHE_WIDTH_BIAS
      end
    end
  end
  cw[cp] = v
  return v
end

--- Tier 2 fallback: exact Neovim display width via `linetabsize_col` (or `strdisplaywidth`).
---@param p ffi.cdata* const uint8_t*
---@param s integer 0-based start offset
---@param e integer 0-based exclusive end offset
---@param from_memline? boolean true if `p` comes from `ml_get_buf` (where `MEMLINE_NUL` encodes NUL)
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
    -- Restore memline-encoded LF back to NUL so width truncates at NUL just like Lua strings.
    for k = 0, len - 1 do
      if char_buf[k] == MEMLINE_NUL then
        char_buf[k] = 0
      end
    end
  end
  if has_linetabsize then
    return C.linetabsize_col(s, ffi.cast(linetabsize_void, char_buf)) - s
  end
  return vim.fn.strdisplaywidth(ffi.string(char_buf, len), s)
end

--- Exact display width of byte slice `[s, e)` of pointer `p`.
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
    if b < ASCII_LIMIT then
      if b < ASCII_PRINT_MIN or b == ASCII_DEL then
        return M.slow_width_ptr(p, s, e, from_memline)
      end
      w = w + 1
      i = i + 1
    elseif b >= UTF8_2B_MIN and b < UTF8_3B_MIN then
      if i + 1 >= e then
        return M.slow_width_ptr(p, s, e, from_memline)
      end
      local b1 = p[i + 1]
      if band(b1, UTF8_CONT_MASK) ~= UTF8_CONT_TAG then
        return M.slow_width_ptr(p, s, e, from_memline)
      end
      local cp = bor(lshift(band(b, UTF8_2B_DATA), 6), band(b1, UTF8_CONT_DATA))
      local v = cw[cp]
      if v == CACHE_EMPTY then
        v = M.learn(cp, p, i, 2)
      end
      if v == CACHE_UNSAFE then
        return M.slow_width_ptr(p, s, e, from_memline)
      end
      w = w + v - CACHE_WIDTH_BIAS
      i = i + 2
    elseif b >= UTF8_3B_MIN and b < UTF8_4B_MIN then
      if i + 2 >= e then
        return M.slow_width_ptr(p, s, e, from_memline)
      end
      local b1, b2 = p[i + 1], p[i + 2]
      if band(b1, UTF8_CONT_MASK) ~= UTF8_CONT_TAG or band(b2, UTF8_CONT_MASK) ~= UTF8_CONT_TAG then
        return M.slow_width_ptr(p, s, e, from_memline)
      end
      local cp = bor(lshift(band(b, UTF8_3B_DATA), 12), lshift(band(b1, UTF8_CONT_DATA), 6), band(b2, UTF8_CONT_DATA))
      if cp < UTF8_3B_CP_MIN or (cp >= UTF16_SURROGATE_MIN and cp <= UTF16_SURROGATE_MAX) then
        return M.slow_width_ptr(p, s, e, from_memline)
      end
      local v = cw[cp]
      if v == CACHE_EMPTY then
        v = M.learn(cp, p, i, 3)
      end
      if v == CACHE_UNSAFE then
        return M.slow_width_ptr(p, s, e, from_memline)
      end
      w = w + v - CACHE_WIDTH_BIAS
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
    if b >= UTF8_2B_MIN and b < UTF8_3B_MIN and i + 1 < n and band(p[i + 1], UTF8_CONT_MASK) == UTF8_CONT_TAG then
      local cp = bor(lshift(band(b, UTF8_2B_DATA), 6), band(p[i + 1], UTF8_CONT_DATA))
      if cw[cp] == CACHE_EMPTY then
        M.learn(cp, p, i, 2)
      end
      i = i + 2
    elseif
      b >= UTF8_3B_MIN
      and b < UTF8_4B_MIN
      and i + 2 < n
      and band(p[i + 1], UTF8_CONT_MASK) == UTF8_CONT_TAG
      and band(p[i + 2], UTF8_CONT_MASK) == UTF8_CONT_TAG
    then
      local cp = bor(
        lshift(band(b, UTF8_3B_DATA), 12),
        lshift(band(p[i + 1], UTF8_CONT_DATA), 6),
        band(p[i + 2], UTF8_CONT_DATA)
      )
      if
        cp >= UTF8_3B_CP_MIN
        and not (cp >= UTF16_SURROGATE_MIN and cp <= UTF16_SURROGATE_MAX)
        and cw[cp] == CACHE_EMPTY
      then
        M.learn(cp, p, i, 3)
      end
      i = i + 3
    else
      i = i + 1
    end
  end
end

return M
