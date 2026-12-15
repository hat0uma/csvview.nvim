local ffi = require("ffi")
local utf8 = require("csvview.utf8")

local function decode_str(s, offset, endpos)
  local p = ffi.cast("const uint8_t *", s)
  return utf8.decode_bmp(p, offset or 0, endpos or #s)
end

describe("utf8.decode_bmp", function()
  it("decodes valid 2-byte BMP sequences and boundaries", function()
    -- U+0080 (minimum 2-byte)
    local cp, len = decode_str("\xC2\x80")
    assert.equals(0x0080, cp)
    assert.equals(2, len)

    -- U+00E9 ('é')
    cp, len = decode_str("a\xC3\xA9b", 1, 4)
    assert.equals(0x00E9, cp)
    assert.equals(2, len)

    -- U+07FF (maximum 2-byte)
    cp, len = decode_str("\xDF\xBF")
    assert.equals(0x07FF, cp)
    assert.equals(2, len)
  end)

  it("decodes valid 3-byte BMP sequences and boundaries", function()
    -- U+0800 (minimum 3-byte)
    local cp, len = decode_str("\xE0\xA0\x80")
    assert.equals(0x0800, cp)
    assert.equals(3, len)

    -- U+65E5 ('日')
    cp, len = decode_str("日")
    assert.equals(0x65E5, cp)
    assert.equals(3, len)

    -- U+D7FF (just below surrogate range)
    cp, len = decode_str("\xED\x9F\xBF")
    assert.equals(0xD7FF, cp)
    assert.equals(3, len)

    -- U+E000 (just above surrogate range)
    cp, len = decode_str("\xEE\x80\x80")
    assert.equals(0xE000, cp)
    assert.equals(3, len)

    -- U+FFFF (maximum BMP)
    cp, len = decode_str("\xEF\xBF\xBF")
    assert.equals(0xFFFF, cp)
    assert.equals(3, len)
  end)

  it("rejects ASCII, overlong encodings, surrogates, truncated, malformed, and 4-byte UTF-8", function()
    local invalid = {
      "a", -- ASCII
      "\x80", -- lone continuation byte
      "\xC0\xAF", -- overlong 2-byte ('/')
      "\xC1\xBF", -- overlong 2-byte
      "\xC2", -- truncated 2-byte
      "\xC2\x20", -- invalid 2nd byte
      "\xE0\x80\x80", -- overlong 3-byte (U+0000)
      "\xE0\x9F\xBF", -- overlong 3-byte (U+07FF)
      "\xED\xA0\x80", -- UTF-16 high surrogate (U+D800)
      "\xED\xBF\xBF", -- UTF-16 low surrogate (U+DFFF)
      "\xE6\x97", -- truncated 3-byte
      "\xE6\x97\x20", -- invalid 3rd byte
      "\xF0\x9F\x9A\x80", -- 4-byte emoji (U+1F680, non-BMP)
      "\xFF", -- invalid lead byte
    }
    for _, s in ipairs(invalid) do
      local cp, len = decode_str(s)
      assert.is_nil(cp)
      assert.equals(0, len)
    end
  end)
end)
