--- Pure LuaJIT UTF-8 decoding helpers (no `vim` dependency; safe to `require` from `uv.new_thread` workers).

local bit = require("bit")

local band, bor, lshift = bit.band, bit.bor, bit.lshift

-- UTF-8 byte range and bitmask constants (RFC 3629).
local UTF8_CONT_MASK = 0xC0 -- top 2 bits of a continuation byte (`10xxxxxx`)
local UTF8_CONT_TAG = 0x80
local UTF8_CONT_DATA = 0x3F -- lower 6 payload bits of a continuation byte
local UTF8_2B_MIN = 0xC2 -- 0xC0..0xC1 are overlong 2-byte prefixes
local UTF8_2B_DATA = 0x1F -- lower 5 payload bits of a 2-byte lead byte
local UTF8_3B_MIN = 0xE0 -- 3-byte lead range: 0xE0..0xEF
local UTF8_3B_DATA = 0x0F -- lower 4 payload bits of a 3-byte lead byte
local UTF8_4B_MIN = 0xF0 -- 4-byte lead (>= U+10000, non-BMP)
local UTF8_3B_CP_MIN = 0x0800 -- smallest valid codepoint for 3-byte UTF-8 (rejects overlong)
local UTF16_SURROGATE_MIN = 0xD800 -- UTF-16 surrogates are invalid in UTF-8
local UTF16_SURROGATE_MAX = 0xDFFF

---@class CsvView.Utf8
local M = {}

--- Decode a single 2- or 3-byte BMP (U+0080..U+FFFF) UTF-8 sequence starting at `p[i]` within `[i, e)`.
--- Returns `(codepoint, byte_len)` for valid non-ASCII BMP characters, or `(nil, 0)` for ASCII,
--- truncated/malformed sequences, overlong encodings, UTF-16 surrogates, or 4-byte non-BMP chars.
---@param p ffi.cdata* const uint8_t*
---@param i integer 0-based start offset
---@param e integer 0-based exclusive end offset
---@return integer? codepoint
---@return integer len
function M.decode_bmp(p, i, e)
  local b = p[i]
  if b >= UTF8_2B_MIN and b < UTF8_3B_MIN then
    if i + 1 >= e then
      return nil, 0
    end
    local b1 = p[i + 1]
    if band(b1, UTF8_CONT_MASK) ~= UTF8_CONT_TAG then
      return nil, 0
    end
    return bor(lshift(band(b, UTF8_2B_DATA), 6), band(b1, UTF8_CONT_DATA)), 2
  elseif b >= UTF8_3B_MIN and b < UTF8_4B_MIN then
    if i + 2 >= e then
      return nil, 0
    end
    local b1, b2 = p[i + 1], p[i + 2]
    if band(b1, UTF8_CONT_MASK) ~= UTF8_CONT_TAG or band(b2, UTF8_CONT_MASK) ~= UTF8_CONT_TAG then
      return nil, 0
    end
    local codepoint =
      bor(lshift(band(b, UTF8_3B_DATA), 12), lshift(band(b1, UTF8_CONT_DATA), 6), band(b2, UTF8_CONT_DATA))
    if codepoint < UTF8_3B_CP_MIN or (codepoint >= UTF16_SURROGATE_MIN and codepoint <= UTF16_SURROGATE_MAX) then
      return nil, 0
    end
    return codepoint, 3
  end
  return nil, 0
end

return M
