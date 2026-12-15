--- Three-tier display-width engine matching Neovim's `strdisplaywidth` / `nvim_strwidth`:
---   - Tier 0 (ASCII fast path): printable ASCII bytes (`0x20..0x7E`) have width = byte length.
---   - Tier 1 (BMP codepoint cache `width_cache[0x10000]`): decodes 2/3-byte UTF-8 via `csvview.utf8`
---     and looks up codepoints lazily learned via `vim.api.nvim_strwidth`.
---     Values: `CACHE_EMPTY` = uncached, `CACHE_UNSAFE` = context-sensitive, else `cells + CACHE_WIDTH_BIAS`.
---   - Tier 2: measures the whole field with `linetabsize_col` (or `strdisplaywidth` if unavailable)
---     for tabs, controls, non-BMP characters, invalid UTF-8, and context-sensitive characters.
---
--- Why Tier 1 (`width_cache[0x10000]`) cannot simply be replaced by Tier 0 + Tier 2:
---   1. Parallel workers (`uv.new_thread`) cannot call Neovim's `vim.api.nvim_strwidth` or
---      `vim.fn.strdisplaywidth` because those APIs only exist on the main thread. Without the
---      shared read-only `width_cache` table, every row containing any non-ASCII character (e.g. CJK/UTF-8)
---      would be deferred to `slow_rows` and re-scanned single-threaded on the main thread.
---   2. Even on the main thread, copying and measuring every field slows down CJK-heavy CSVs.
---   3. Learning codepoints lazily from Neovim avoids bundling Unicode width tables and keeps
---      zero startup cost while staying exact across `'ambiwidth'`, `'isprint'`, `'emoji'`,
---      and `setcellwidths()` (applied on `M.reset()` / buffer parse).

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

-- ASCII byte constants.
local ASCII_PRINT_MIN = 0x20 -- ' ' (first printable ASCII)
local ASCII_DEL = 0x7F -- DEL control character
local ASCII_LIMIT = 0x80 -- first non-ASCII byte

-- Unicode BMP ranges excluded from caching (see `is_cacheable_bmp` for why each range is unsafe).
local C1_CTRL_END = 0x00A0
local HANGUL_JAMO_MIN = 0x1100
local HANGUL_JAMO_MAX = 0x11FF
local GEN_PUNCT_FMT1_MIN = 0x200B -- ZWSP..RLM (joiners & bidi marks)
local GEN_PUNCT_FMT1_MAX = 0x200F
local GEN_PUNCT_FMT2_MIN = 0x2028 -- Line/Paragraph separators & bidi embeddings/overrides
local GEN_PUNCT_FMT2_MAX = 0x202F
local GEN_PUNCT_FMT3_MIN = 0x2060 -- Word Joiner, invisible operators & bidi isolates
local GEN_PUNCT_FMT3_MAX = 0x206F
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
local options_gen = 0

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
  -- Format, joiner, separator, and bidi control sub-ranges within General Punctuation:
  -- U+200B..U+200F (ZWSP/ZWNJ/ZWJ/LRM/RLM), U+2028..U+202F (LSEP/PSEP/bidi), U+2060..U+206F (WJ/isolates).
  -- Common punctuation in between (e.g. U+2013 `–`, U+2014 `—`, U+2019 `’`, U+2022 `•`, U+2026 `…`) stays cacheable.
  if
    (codepoint >= GEN_PUNCT_FMT1_MIN and codepoint <= GEN_PUNCT_FMT1_MAX)
    or (codepoint >= GEN_PUNCT_FMT2_MIN and codepoint <= GEN_PUNCT_FMT2_MAX)
    or (codepoint >= GEN_PUNCT_FMT3_MIN and codepoint <= GEN_PUNCT_FMT3_MAX)
  then
    return false
  end
  -- U+FFF0..U+FFFF (Specials): interlinear annotation controls, object replacement, and
  -- non-character sentinels whose display representation is context/editor dependent.
  if codepoint >= SPECIALS_MIN then
    return false
  end
  return true
end

--- Monotonic counter incremented whenever the width cache is invalidated.
---@return integer
function M.generation()
  return options_gen
end

--- Reset the BMP codepoint width cache (e.g. at buffer parse start or option change).
function M.reset()
  ffi.fill(width_cache, BMP_SIZE, CACHE_EMPTY)
  last_ambiwidth = vim.o.ambiwidth
  last_isprint = vim.o.isprint
  last_emoji = vim.o.emoji
  options_gen = options_gen + 1
end

--- Reset only if relevant Neovim display-width options changed.
--- Dynamic `setcellwidths()` changes are not polled here to avoid per-render allocation;
--- they take effect on the next `M.reset()` (e.g. buffer re-parse).
---@return boolean changed
function M.sync_options()
  local ambiwidth, isprint, emoji = vim.o.ambiwidth, vim.o.isprint, vim.o.emoji
  if ambiwidth ~= last_ambiwidth or isprint ~= last_isprint or emoji ~= last_emoji then
    ffi.fill(width_cache, BMP_SIZE, CACHE_EMPTY)
    last_ambiwidth = ambiwidth
    last_isprint = isprint
    last_emoji = emoji
    options_gen = options_gen + 1
    return true
  end
  return false
end

--- Learn a BMP codepoint's display width safely via `vim.api.nvim_strwidth`.
--- Probes `"a" .. ch .. "a"` and `ch .. ch` to reject combining marks, grapheme prepend
--- characters (e.g. U+0600..U+0605), and any other codepoints whose width is not additive.
---@param codepoint integer BMP codepoint in `[0x80, 0xFFFF]`
---@param bytes ffi.cdata* const uint8_t*
---@param offset integer byte index in `bytes`
---@param byte_len integer UTF-8 byte length (2 or 3)
---@return integer encoded `CACHE_UNSAFE` or `cells + CACHE_WIDTH_BIAS`
function M.learn(codepoint, bytes, offset, byte_len)
  local encoded = CACHE_UNSAFE
  if is_cacheable_bmp(codepoint) then
    local ch = ffi.string(bytes + offset, byte_len)
    local cells = nvim_strwidth(ch)
    if
      cells > 0
      and cells <= MAX_SAFE_CELLS
      and nvim_strwidth("a" .. ch .. "a") == cells + 2
      and nvim_strwidth(ch .. ch) == cells * 2
    then
      encoded = cells + CACHE_WIDTH_BIAS
    end
  end
  width_cache[codepoint] = encoded
  return encoded
end

pcall(ffi.cdef, "void *memchr(const void *s, int c, size_t n);")
pcall(ffi.cdef, "int linetabsize_col(int startcol, const uint8_t *s);")
local has_linetabsize, linetabsize_col = pcall(function()
  return ffi.C.linetabsize_col
end)
-- Only called when `has_linetabsize` is true.
---@cast linetabsize_col fun(startcol: integer, s: ffi.cdata*): integer
-- Keep the capacity outside the hot path's ffi.sizeof on variable-length arrays.
local capacity = 8192
local scratch = ffi.new("uint8_t[?]", capacity)

--- Tier 2 runs on the main thread. Neovim 0.10/0.11 undercount controls in nvim_strwidth.
---@param bytes ffi.cdata* const uint8_t*
---@param start_pos integer 0-based start offset
---@param end_pos integer 0-based exclusive end offset
---@param from_memline? boolean true if `bytes` comes from `ml_get_buf` (NUL already encoded as LF)
---@return integer
function M.slow_width_ptr(bytes, start_pos, end_pos, from_memline)
  local len = end_pos - start_pos
  if len <= 0 then
    return 0
  end
  local src = bytes + start_pos
  -- Match memline's LF encoding so Neovim measures the entire field, including tabs after NUL.
  if not from_memline and ffi.C.memchr(src, 0, len) ~= nil then
    local text = ffi.string(src, len):gsub("%z", "\n")
    return strdisplaywidth(text, start_pos)
  end
  if not has_linetabsize then
    return strdisplaywidth(ffi.string(src, len), start_pos)
  end
  -- Terminate the slice without writing into Neovim's line or the source Lua string.
  if len >= capacity then
    local size = math.max(len + 1, capacity * 2)
    scratch = ffi.new("uint8_t[?]", size)
    capacity = size
  end
  ffi.copy(scratch, src, len)
  scratch[len] = 0
  return linetabsize_col(start_pos, scratch) - start_pos
end

--- Exact display width of byte slice `[start_pos, end_pos)` of pointer `bytes`.
---@param bytes ffi.cdata* const uint8_t*
---@param start_pos integer 0-based start offset
---@param end_pos integer 0-based exclusive end offset
---@param from_memline? boolean
---@return integer
function M.field_width_ptr(bytes, start_pos, end_pos, from_memline)
  local total_width = 0
  local i = start_pos
  while i < end_pos do
    local byte = bytes[i]
    if byte < ASCII_LIMIT then
      if byte < ASCII_PRINT_MIN or byte == ASCII_DEL then
        return M.slow_width_ptr(bytes, start_pos, end_pos, from_memline)
      end
      total_width = total_width + 1
      i = i + 1
    else
      local codepoint, byte_len = decode_bmp(bytes, i, end_pos)
      if not codepoint then
        return M.slow_width_ptr(bytes, start_pos, end_pos, from_memline)
      end
      local cached = width_cache[codepoint]
      if cached == CACHE_EMPTY then
        cached = M.learn(codepoint, bytes, i, byte_len)
      end
      if cached == CACHE_UNSAFE then
        return M.slow_width_ptr(bytes, start_pos, end_pos, from_memline)
      end
      total_width = total_width + cached - CACHE_WIDTH_BIAS
      i = i + byte_len
    end
  end
  return total_width
end

--- Pre-learn any unknown BMP codepoints in a line buffer (called on main thread before parallel worker threads).
---@param bytes ffi.cdata* const uint8_t*
---@param line_len integer
function M.prewarm_ptr(bytes, line_len)
  local i = 0
  while i < line_len do
    if bytes[i] < ASCII_LIMIT then
      i = i + 1
    else
      local codepoint, byte_len = decode_bmp(bytes, i, line_len)
      if codepoint then
        if width_cache[codepoint] == CACHE_EMPTY then
          M.learn(codepoint, bytes, i, byte_len)
        end
        i = i + byte_len
      else
        i = i + 1
      end
    end
  end
end

return M
