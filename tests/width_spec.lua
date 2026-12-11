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
  local saved_ambiwidth, saved_emoji, saved_isprint

  before_each(function()
    saved_ambiwidth = vim.o.ambiwidth
    saved_emoji = vim.o.emoji
    saved_isprint = vim.o.isprint
  end)

  after_each(function()
    vim.o.ambiwidth = saved_ambiwidth
    vim.o.emoji = saved_emoji
    vim.o.isprint = saved_isprint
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

  it("matches strdisplaywidth on complex clusters, tabs, controls, NUL, and invalid UTF-8", function()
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

    -- Embedded NUL truncates like C strings / Neovim memline
    local nul_str = "abc\0def"
    assert.equals(3, ptr_width(nul_str))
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
end)
