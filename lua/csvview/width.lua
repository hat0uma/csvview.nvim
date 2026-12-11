--- Three-tier display-width engine matching Neovim's `strdisplaywidth` / `nvim_strwidth`:
---   - Tier 0 (ASCII fast path): printable ASCII bytes (`0x20..0x7E`) have width = byte length.
---   - Tier 1 (BMP codepoint cache `cw[0x10000]`): decodes 2/3-byte UTF-8 in LuaJIT and looks up
---     codepoints lazily learned via `vim.api.nvim_strwidth`.
---     Values: `CACHE_EMPTY` = uncached, `CACHE_UNSAFE` = context-sensitive, else `cells + CACHE_WIDTH_BIAS`.
---   - Tier 2 (fallback): calls `vim.api.nvim_strwidth` (or `vim.fn.strdisplaywidth` when the field
---     contains `\t`) for tabs, control chars, non-BMP (emoji), invalid UTF-8, and combining/context-sensitive chars.
---
--- Why Tier 1 (`cw[0x10000]`) cannot simply be replaced by Tier 0 + Tier 2:
---   1. Parallel workers (`uv.new_thread`) cannot call Neovim's `vim.api.nvim_strwidth` or
---      `vim.fn.strdisplaywidth` because those APIs only exist on the main thread. Without the
---      shared read-only `cw` table, every row containing any non-ASCII character (e.g. CJK/UTF-8)
---      would be deferred to `slow_rows` and re-scanned single-threaded on the main thread.
---   2. Even on the main thread, calling `nvim_strwidth` per field allocates a Lua string and
---      crosses the C API boundary, making CJK-heavy CSVs significantly slower.
---   3. Learning codepoints lazily from Neovim avoids bundling Unicode width tables and keeps
---      zero startup cost while staying exact across `'ambiwidth'`, `'isprint'`, `'emoji'`, and `setcellwidths()`.

local bit = require("bit")
local ffi = require("ffi")

local band, bor, lshift = bit.band, bit.bor, bit.lshift
local nvim_strwidth = vim.api.nvim_strwidth
local strdisplaywidth = vim.fn.strdisplaywidth

-- BMP (Basic Multilingual Plane: U+0000..U+FFFF) cache layout (`uint8_t[0x10000]`).
local BMP_SIZE = 0x10000
local CACHE_EMPTY = 0 -- not yet probed via Neovim
local CACHE_UNSAFE = 255 -- must always fall back to Tier 2
local CACHE_WIDTH_BIAS = 1 -- stored value = `cells + 1` so valid widths never collide with `CACHE_EMPTY`
local MAX_SAFE_CELLS = 4 -- reject abnormally wide control/escape expansions from caching

-- ASCII & memline byte constants.
local ASCII_TAB = 0x09 -- '\t' (requires column-relative tab-stop expansion via `strdisplaywidth`)
local ASCII_PRINT_MIN = 0x20 -- ' ' (first printable ASCII)
local ASCII_DEL = 0x7F -- DEL control character
local ASCII_LIMIT = 0x80 -- first non-ASCII byte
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

-- Context-sensitive BMP blocks that cannot be detected solely by probing `"a" .. ch .. "a"`
-- (e.g. C1 controls, Hangul Jamo conjoining sequences, format/bidi controls, specials).
-- Note: combining marks, Variation Selectors (U+FE00..FE0F), and BOM (U+FEFF) are already caught
-- by the `"a" .. ch .. "a"` width check in `M.learn`.
local C1_CTRL_END = 0x00A0 -- U+0080..U+009F: C1 controls (display depends on 'isprint')
local HANGUL_JAMO_MIN = 0x1100 -- U+1100..U+11FF: Hangul Jamo (L/V/T conjoin across codepoints)
local HANGUL_JAMO_MAX = 0x11FF
local GEN_PUNCT_MIN = 0x2000 -- U+2000..U+206F: General Punctuation (ZWJ/ZWNJ, bidi/format controls)
local GEN_PUNCT_MAX = 0x206F
local HANGUL_EXT_A_MIN = 0xA960 -- U+A960..U+A97F: Hangul Jamo Extended-A
local HANGUL_EXT_A_MAX = 0xA97F
local HANGUL_EXT_B_MIN = 0xD7B0 -- U+D7B0..U+D7FF: Hangul Jamo Extended-B
local HANGUL_EXT_B_MAX = 0xD7FF
local SPECIALS_MIN = 0xFFF0 -- U+FFF0..U+FFFF: Specials (annotations, replacement char)

local M = {}

local cw = ffi.new("uint8_t[?]", BMP_SIZE)
M.table = cw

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

--- Learn a BMP codepoint's display width safely via `vim.api.nvim_strwidth`.
--- Sandwiches the codepoint between neutral ASCII bytes (`"a" .. ch .. "a"`) to reject
--- combining marks that attach to a preceding or following character.
---@param cp integer BMP codepoint in `[0x80, 0xFFFF]`
---@param p ffi.cdata* const uint8_t*
---@param idx integer byte index in `p`
---@param len integer UTF-8 byte length (2 or 3)
---@return integer encoded `CACHE_UNSAFE` or `cells + CACHE_WIDTH_BIAS`
function M.learn(cp, p, idx, len)
  local v = CACHE_UNSAFE
  if is_cacheable_bmp(cp) then
    local ch = ffi.string(p + idx, len)
    local cells = nvim_strwidth(ch)
    if cells > 0 and cells <= MAX_SAFE_CELLS and nvim_strwidth("a" .. ch .. "a") == cells + 2 then
      v = cells + CACHE_WIDTH_BIAS
    end
  end
  cw[cp] = v
  return v
end

--- Tier 2 fallback: exact Neovim display width via `nvim_strwidth` (or `strdisplaywidth` if tabbed).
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
  local has_tab = false
  local eff_len = len
  local nul_byte = from_memline and MEMLINE_NUL or 0
  for k = 0, len - 1 do
    local b = p[s + k]
    if b == nul_byte then
      -- Truncate at embedded NUL (matches C-string width semantics and avoids Vimscript Blob errors).
      eff_len = k
      break
    elseif b == ASCII_TAB then
      has_tab = true
    end
  end
  if eff_len <= 0 then
    return 0
  end
  local str = ffi.string(p + s, eff_len)
  if has_tab then
    return strdisplaywidth(str, s)
  end
  return nvim_strwidth(str)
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
