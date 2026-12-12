local ffi = require("ffi")
local width = require("csvview.width")

--- Encode a Unicode codepoint in `[0x00, 0x10FFFF]` as UTF-8.
---@param cp integer
---@return string
local function encode_utf8(cp)
  if cp < 0x80 then
    return string.char(cp)
  elseif cp < 0x800 then
    return string.char(0xC0 + math.floor(cp / 64), 0x80 + (cp % 64))
  elseif cp < 0x10000 then
    return string.char(0xE0 + math.floor(cp / 4096), 0x80 + (math.floor(cp / 64) % 64), 0x80 + (cp % 64))
  else
    return string.char(
      0xF0 + math.floor(cp / 262144),
      0x80 + (math.floor(cp / 4096) % 64),
      0x80 + (math.floor(cp / 64) % 64),
      0x80 + (cp % 64)
    )
  end
end

---@param str string
---@return integer
local function ptr_width(str)
  local ptr = ffi.cast("const uint8_t *", str)
  return width.field_width_ptr(ptr, 0, #str, false)
end

describe("width differential against Neovim public API", function()
  local saved_ambiwidth, saved_emoji, saved_isprint, saved_fillchars, saved_listchars

  before_each(function()
    saved_ambiwidth = vim.o.ambiwidth
    saved_emoji = vim.o.emoji
    saved_isprint = vim.o.isprint
    saved_fillchars = vim.o.fillchars
    saved_listchars = vim.o.listchars
  end)

  after_each(function()
    vim.o.ambiwidth = saved_ambiwidth
    vim.o.emoji = saved_emoji
    vim.o.isprint = saved_isprint
    vim.o.fillchars = saved_fillchars
    vim.o.listchars = saved_listchars
    width.reset()
  end)

  for _, ambiwidth in ipairs({ "single", "double" }) do
    it("matches nvim_strwidth across the entire BMP (ambiwidth=" .. ambiwidth .. ")", function()
      vim.o.ambiwidth = ambiwidth
      width.reset()

      for cp = 0x0080, 0xFFFF do
        -- Skip UTF-16 surrogates (invalid UTF-8; tested separately below)
        if cp < 0xD800 or cp > 0xDFFF then
          local ch = encode_utf8(cp)
          local solo_expected = vim.api.nvim_strwidth(ch)
          local solo_actual = ptr_width(ch)
          if solo_actual ~= solo_expected then
            error(
              string.format(
                "BMP solo mismatch at U+%04X (ambiwidth=%s): expected=%d actual=%d",
                cp,
                ambiwidth,
                solo_expected,
                solo_actual
              )
            )
          end

          local wrapped = "x" .. ch .. "y"
          local wrap_expected = vim.api.nvim_strwidth(wrapped)
          local wrap_actual = ptr_width(wrapped)
          if wrap_actual ~= wrap_expected then
            error(
              string.format(
                "BMP wrapped mismatch at U+%04X (ambiwidth=%s): expected=%d actual=%d",
                cp,
                ambiwidth,
                wrap_expected,
                wrap_actual
              )
            )
          end

          local paired = ch .. ch
          local pair_expected = vim.api.nvim_strwidth(paired)
          local pair_actual = ptr_width(paired)
          if pair_actual ~= pair_expected then
            error(
              string.format(
                "BMP paired mismatch at U+%04X (ambiwidth=%s): expected=%d actual=%d",
                cp,
                ambiwidth,
                pair_expected,
                pair_actual
              )
            )
          end
        end
      end
    end)
  end

  it("matches strdisplaywidth on complex clusters, tabs, controls, and invalid UTF-8", function()
    width.reset()
    local cases = {
      "",
      "plain ascii 123",
      "日本語テスト",
      "e\204\129", -- e + combining acute
      "か\227\130\153", -- ka + combining dakuten
      "한글",
      "\225\132\128\225\133\161", -- Hangul Jamo L+V
      "😀",
      "👨‍👩‍👧‍👦",
      "⚠️",
      "a\tb",
      "\t\t123",
      "ctrl\001\007\127end",
      "\xFF\xFE\x80", -- invalid UTF-8
      "\xED\xA0\x80", -- UTF-8 surrogate
      "\xC0\xAF", -- overlong 2-byte
      "\xE0\x80\xAF", -- overlong 3-byte
    }
    for _, s in ipairs(cases) do
      assert.equals(vim.fn.strdisplaywidth(s, 0), ptr_width(s), "mismatch for: " .. vim.inspect(s))
    end

    -- Common General Punctuation stays cacheable (not forced to Tier-2 slow_rows)
    for _, cp in ipairs({ 0x2013, 0x2014, 0x2019, 0x2022, 0x2026 }) do
      local ch = encode_utf8(cp)
      assert.equals(vim.api.nvim_strwidth(ch), ptr_width(ch))
      assert.is_true(width.table[cp] > 0 and width.table[cp] < 255)
    end
  end)

  it("measures only the field slice at its starting column, including after scratch growth", function()
    for _, field in ipairs({ string.rep("x", 8191) .. "\001", "\t\127", "😀", "\007" }) do
      local line = "abc," .. field .. ",tail"
      local ptr = ffi.cast("const uint8_t *", line)
      assert.equals(vim.fn.strdisplaywidth(field, 4), width.field_width_ptr(ptr, 4, 4 + #field))
    end
  end)

  it("measures embedded NUL and the rest of the field in Lua and memline input", function()
    for _, field in ipairs({ "abc\0def", "\0a", "a\0", "a\0\0b", "\0", "a\0\tbc", "東京\0😀" }) do
      local line = "a," .. field .. ",tail"
      local memline = line:gsub("%z", "\n")
      local expected = vim.fn.strdisplaywidth(field:gsub("%z", "^@"), 2)
      local stop = 2 + #field
      assert.equals(expected, width.field_width_ptr(ffi.cast("const uint8_t *", line), 2, stop, false))
      assert.equals(expected, width.field_width_ptr(ffi.cast("const uint8_t *", memline), 2, stop, true))
    end
  end)

  it("tracks option generation and invalidates cache on sync_options()", function()
    vim.o.ambiwidth = "single"
    width.reset()
    local gen1 = width.generation()
    assert.equals(3, ptr_width("ΩΩΩ"))
    assert.is_false(width.sync_options())
    assert.equals(gen1, width.generation())

    vim.o.ambiwidth = "double"
    assert.is_true(width.sync_options())
    assert.is_true(width.generation() > gen1)
    assert.equals(6, ptr_width("ΩΩΩ"))
  end)

  it("matches strdisplaywidth on seeded random mixed-script Unicode concatenations", function()
    local atoms = {
      "a",
      "Z",
      "0",
      " ",
      "é",
      "Ω", -- ambiguous width
      "─", -- box drawing (ambiguous)
      "①", -- circled digit (ambiguous)
      "日",
      "か",
      "ｶ", -- halfwidth katakana
      "한", -- Hangul syllable
      encode_utf8(0x1100), -- Hangul Jamo L
      encode_utf8(0x1161), -- Hangul Jamo V
      encode_utf8(0x11A8), -- Hangul Jamo T
      encode_utf8(0x0301), -- combining acute accent
      encode_utf8(0x3099), -- combining katakana-hiragana voiced sound mark
      encode_utf8(0x0600), -- Arabic number sign (Prepend)
      encode_utf8(0x0627), -- Arabic letter alef
      encode_utf8(0x0915), -- Devanagari Ka
      encode_utf8(0x094D), -- Devanagari virama
      encode_utf8(0x200D), -- ZWJ
      encode_utf8(0x200C), -- ZWNJ
      encode_utf8(0xFE0F), -- VS16
      encode_utf8(0x26A0), -- warning sign
      "😀",
      "👩",
      "\t",
      "\001",
    }

    for _, ambiwidth in ipairs({ "single", "double" }) do
      vim.o.fillchars = ""
      vim.o.listchars = ""
      vim.o.ambiwidth = ambiwidth
      width.reset()

      local seed = ambiwidth == "single" and 314159 or 271828
      local function rand(n)
        seed = (seed * 48271) % 2147483647
        return (seed % n) + 1
      end

      for case_idx = 1, 500 do
        local parts = {}
        local len = rand(12)
        for j = 1, len do
          parts[j] = atoms[rand(#atoms)]
        end
        local s = table.concat(parts)
        local expected = vim.fn.strdisplaywidth(s, 0)
        local actual = ptr_width(s)
        if actual ~= expected then
          error(
            string.format(
              "random mixed-script mismatch (ambiwidth=%s, case=%d, s=%s): expected=%d actual=%d",
              ambiwidth,
              case_idx,
              vim.inspect(s),
              expected,
              actual
            )
          )
        end
      end
    end
  end)
end)
