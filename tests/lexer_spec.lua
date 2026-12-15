local Parser = require("csvview.parser")
local ffi = require("ffi")
local lexer = require("csvview.parser.lexer")

describe("parser.lexer", function()
  it("classifies delimiters, quotes and bytes requiring width measurement", function()
    local cls = ffi.new("uint8_t[256]")
    local quote = string.byte('"')
    lexer.fill_cls(cls, string.byte(","), quote, true)
    assert.equals(lexer.CLS_DELIM, cls[string.byte(",")])
    assert.equals(lexer.CLS_QUOTE, cls[quote])
    assert.equals(lexer.CLS_ASCII, cls[string.byte("a")])
    assert.equals(lexer.CLS_WIDE, cls[0x09])
    assert.equals(lexer.CLS_WIDE, cls[0xE6])
    lexer.fill_cls(cls, quote, quote, true)
    assert.equals(lexer.CLS_QUOTE, cls[quote])
  end)

  it("reserves NUL as a terminator only for worker input", function()
    local cls = ffi.new("uint8_t[256]")
    local quote = string.byte('"')
    lexer.fill_cls(cls, string.byte(","), quote, false)
    assert.equals(lexer.CLS_WIDE, cls[0])
    lexer.fill_cls(cls, 0, quote, false)
    assert.equals(lexer.CLS_DELIM, cls[0])
    lexer.fill_cls(cls, 0, 0, false)
    assert.equals(lexer.CLS_QUOTE, cls[0])
    lexer.fill_cls(cls, 0, 0, true)
    assert.equals(lexer.CLS_END, cls[0])
  end)

  it("matches the same comments in length-delimited and packed input", function()
    local long = ("x"):rep(257)
    local comments = lexer.compile_comments({ comment_lines = 1, comments = { "#", "//", "注", long } })
    local buf, count = lexer.pack_comment_prefixes(comments.prefixes)
    assert.equals(4, count)
    local lines = { "header", "# comment", "// another", "/", "", "注記", " 注", long, "x", "a,b" }
    local expected = { true, true, true, false, false, true, false, true, false, false }
    local joined = table.concat(lines, "\0") .. "\0"
    local data = ffi.new("uint8_t[?]", #joined, joined)
    local pos = 0
    for i, line in ipairs(lines) do
      assert.equals(expected[i], lexer.is_comment(comments, i, data + pos, #line))
      assert.equals(expected[i], lexer.is_packed_comment(data, pos, i, comments.lines, buf, count))
      pos = pos + #line + 1
    end
  end)

  it("falls back to sequential parsing for oversized prefixes", function()
    local prefix = ("x"):rep(65536)
    local opts = { comments = { prefix }, max_lookahead = 1 }
    assert.is_nil(Parser.new(1, opts, '"', ","):parallel_config())
    local input = Parser.new({ prefix }, opts, '"', ",")
    assert.is_true((input:parse_line(1)))
  end)
end)
