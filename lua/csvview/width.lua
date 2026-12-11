--- Three-tier display-width engine matching Neovim's `strdisplaywidth` / `nvim_strwidth`:
---   - Tier 0 (ASCII fast path): printable ASCII bytes (`0x20..0x7E`) have width = byte length.
---   - Tier 1 (BMP codepoint cache `width_cache[0x10000]`): decodes 2/3-byte UTF-8 via `csvview.utf8`
---     and looks up codepoints lazily learned via `vim.api.nvim_strwidth`.
---     Values: `CACHE_EMPTY` = uncached, `CACHE_UNSAFE` = context-sensitive, else `cells + CACHE_WIDTH_BIAS`.
---   - Tier 2 (fallback): calls `vim.api.nvim_strwidth` (or `vim.fn.strdisplaywidth` when the field
---     contains `\t`) for tabs, control chars, non-BMP (emoji), invalid UTF-8, and combining/context-sensitive chars.
---
--- Why Tier 1 (`width_cache[0x10000]`) cannot simply be replaced by Tier 0 + Tier 2:
---   1. Parallel workers (`uv.new_thread`) cannot call Neovim's `vim.api.nvim_strwidth` or
---      `vim.fn.strdisplaywidth` because those APIs only exist on the main thread. Without the
---      shared read-only `width_cache` table, every row containing any non-ASCII character (e.g. CJK/UTF-8)
---      would be deferred to `slow_rows` and re-scanned single-threaded on the main thread.
---   2. Even on the main thread, calling `nvim_strwidth` per field allocates a Lua string and
---      crosses the C API boundary, making CJK-heavy CSVs significantly slower.
---   3. Learning codepoints lazily from Neovim avoids bundling Unicode width tables and keeps
---      zero startup cost while staying exact across `'ambiwidth'`, `'isprint'`, `'emoji'`, and `setcellwidths()`.

local ffi = require("ffi")
local utf8 = require("csvview.utf8")

local decode_bmp = utf8.decode_bmp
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

-- Unicode BMP ranges excluded from caching (see `is_cacheable_bmp` for why each range is unsafe).
local C1_CTRL_END = 0x00A0
local HANGUL_JAMO_MIN = 0x1100
local HANGUL_JAMO_MAX = 0x11FF
local GEN_PUNCT_MIN = 0x2000
local GEN_PUNCT_MAX = 0x206F
local HANGUL_EXT_A_MIN = 0xA960
local HANGUL_EXT_A_MAX = 0xA97F
local HANGUL_EXT_B_MIN = 0xD7B0
local HANGUL_EXT_B_MAX = 0xD7FF
local SPECIALS_MIN = 0xFFF0

local M = {}

local width_cache = ffi.new("uint8_t[?]", BMP_SIZE)
M.table = width_cache

local last_ambiwidth = nil
local last_isprint = nil
local last_emoji = nil

--- Check whether a BMP codepoint can safely be cached as a fixed standalone cell width.
--- Note: combining marks, Variation Selectors (U+FE00..FE0F), and BOM (U+FEFF) are already
--- caught by the `"a" .. ch .. "a"` width check in `M.learn`. The blocks below must be excluded
--- explicitly because their width or joining behavior depends on neighboring non-ASCII characters
--- or control-character formatting, which probing next to `'a'` does not trigger.
---@param codepoint integer
---@return boolean
local function is_cacheable_bmp(codepoint)
  -- U+0080..U+009F (C1 control characters): rendered as `<80>`..`<9f>` depending on `'isprint'`,
  -- rather than a normal printable glyph with a stable standalone cell width.
  if codepoint < C1_CTRL_END then
    return false
  end
  -- U+1100..U+11FF, U+A960..U+A97F, U+D7B0..U+D7FF (Hangul Jamo & Extended-A/B):
  -- L/V/T jamo conjoin with adjacent jamo into a single syllable cell, which probing next to `'a'` misses.
  if
    (codepoint >= HANGUL_JAMO_MIN and codepoint <= HANGUL_JAMO_MAX)
    or (codepoint >= HANGUL_EXT_A_MIN and codepoint <= HANGUL_EXT_A_MAX)
    or (codepoint >= HANGUL_EXT_B_MIN and codepoint <= HANGUL_EXT_B_MAX)
  then
    return false
  end
  -- U+2000..U+206F (General Punctuation): contains joiners and bidi/format controls
  -- (e.g. ZWJ U+200D, ZWNJ U+200C, LRM/RLM) that can merge or alter neighboring glyph clusters.
  if codepoint >= GEN_PUNCT_MIN and codepoint <= GEN_PUNCT_MAX then
    return false
  end
  -- U+FFF0..U+FFFF (Specials): interlinear annotation controls, object replacement, and
  -- non-character sentinels whose display representation is context/editor dependent.
  if codepoint >= SPECIALS_MIN then
    return false
  end
  return true
end

--- Reset the BMP codepoint width cache (e.g. at buffer parse start or option change).
function M.reset()
  ffi.fill(width_cache, BMP_SIZE, CACHE_EMPTY)
  last_ambiwidth = vim.o.ambiwidth
  last_isprint = vim.o.isprint
  last_emoji = vim.o.emoji
end

--- Reset only if relevant Neovim display-width options changed.
function M.sync_options()
  local aw, ip, em = vim.o.ambiwidth, vim.o.isprint, vim.o.emoji
  if aw ~= last_ambiwidth or ip ~= last_isprint or em ~= last_emoji then
    ffi.fill(width_cache, BMP_SIZE, CACHE_EMPTY)
    last_ambiwidth = aw
    last_isprint = ip
    last_emoji = em
  end
end

--- Learn a BMP codepoint's display width safely via `vim.api.nvim_strwidth`.
--- Sandwiches the codepoint between neutral ASCII bytes (`"a" .. ch .. "a"`) to reject
--- combining marks that attach to a preceding or following character.
---@param codepoint integer BMP codepoint in `[0x80, 0xFFFF]`
---@param p ffi.cdata* const uint8_t*
---@param idx integer byte index in `p`
---@param len integer UTF-8 byte length (2 or 3)
---@return integer encoded `CACHE_UNSAFE` or `cells + CACHE_WIDTH_BIAS`
function M.learn(codepoint, p, idx, len)
  local encoded = CACHE_UNSAFE
  if is_cacheable_bmp(codepoint) then
    local ch = ffi.string(p + idx, len)
    local cells = nvim_strwidth(ch)
    if cells > 0 and cells <= MAX_SAFE_CELLS and nvim_strwidth("a" .. ch .. "a") == cells + 2 then
      encoded = cells + CACHE_WIDTH_BIAS
    end
  end
  width_cache[codepoint] = encoded
  return encoded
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
    else
      local codepoint, len = decode_bmp(p, i, e)
      if not codepoint then
        return M.slow_width_ptr(p, s, e, from_memline)
      end
      local cached = width_cache[codepoint]
      if cached == CACHE_EMPTY then
        cached = M.learn(codepoint, p, i, len)
      end
      if cached == CACHE_UNSAFE then
        return M.slow_width_ptr(p, s, e, from_memline)
      end
      w = w + cached - CACHE_WIDTH_BIAS
      i = i + len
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
    if p[i] < ASCII_LIMIT then
      i = i + 1
    else
      local codepoint, len = decode_bmp(p, i, n)
      if codepoint then
        if width_cache[codepoint] == CACHE_EMPTY then
          M.learn(codepoint, p, i, len)
        end
        i = i + len
      else
        i = i + 1
      end
    end
  end
end

return M
