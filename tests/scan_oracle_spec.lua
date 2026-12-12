local ScanOracle = require("csvview.parser.oracle")
local ffi = require("ffi")

local function pack_lines(lines)
  local joined = table.concat(lines, "\0") .. "\0"
  return ffi.cast("const uint8_t *", joined), #lines
end

local function pack_prefixes(prefixes)
  local parts = {}
  for _, pfx in ipairs(prefixes) do
    local len = #pfx
    parts[#parts + 1] = string.char(len % 256, math.floor(len / 256)) .. pfx
  end
  local buf = table.concat(parts)
  return ffi.cast("const uint8_t *", buf), #prefixes
end

local function make_cls(delim, quote)
  local cls = ffi.new("uint8_t[256]")
  ScanOracle.fill_cls(cls, string.byte(delim), string.byte(quote))
  return cls
end

describe("parser.oracle", function()
  it("classifies bytes with quote taking priority over delimiter", function()
    local cls = make_cls(",", '"')
    assert.equals(ScanOracle.CLS_END, cls[0])
    assert.equals(ScanOracle.CLS_DELIM, cls[string.byte(",")])
    assert.equals(ScanOracle.CLS_QUOTE, cls[string.byte('"')])
    assert.equals(ScanOracle.CLS_ASCII, cls[string.byte("a")])
    assert.equals(ScanOracle.CLS_WIDE, cls[0x09])
    assert.equals(ScanOracle.CLS_WIDE, cls[0xE6])

    local same = make_cls('"', '"')
    assert.equals(ScanOracle.CLS_QUOTE, same[string.byte('"')])
  end)

  it("matches packed comment prefixes accurately", function()
    local cbuf, nc = pack_prefixes({ "#", "//" })
    local data = pack_lines({ "# comment", "// another", "/ not comment", "a,b,c" })
    assert.is_true(ScanOracle.match_comment_prefixes(data, 0, cbuf, nc))
    assert.is_true(ScanOracle.match_comment_prefixes(data, 10, cbuf, nc))
    assert.is_false(ScanOracle.match_comment_prefixes(data, 21, cbuf, nc))
    assert.is_false(ScanOracle.match_comment_prefixes(data, 35, cbuf, nc))
  end)

  it("probes line structure across empty lines, escaped quotes, and open quotes", function()
    local cls = make_cls(",", '"')
    local q = string.byte('"')
    local data = pack_lines({ "", 'a,"b""c",d', 'a,"open' })

    local nf, inq, np = ScanOracle.probe_line_struct(cls, data, 0, q, false)
    assert.equals(0, nf)
    assert.is_false(inq)

    -- Empty line while inside quote still contributes 1 continuation segment and stays open
    local nf_in, inq_in = ScanOracle.probe_line_struct(cls, data, 0, q, true)
    assert.equals(1, nf_in)
    assert.is_true(inq_in)

    nf, inq, np = ScanOracle.probe_line_struct(cls, data, np, q, false)
    assert.equals(3, nf)
    assert.is_false(inq)

    nf, inq = ScanOracle.probe_line_struct(cls, data, np, q, false)
    assert.equals(2, nf)
    assert.is_true(inq)
  end)

  it("speculates outside quote for start_lnum == 1 and clean blocks", function()
    local cls = make_cls(",", '"')
    local q = string.byte('"')
    local data, nrows = pack_lines({
      "a,b,c",
      "d,e,f",
      "g,h,i",
    })
    local spec, row, pos = ScanOracle.speculate_start(cls, data, nrows, 1, 0, nil, 0, q, 50, 3)
    assert.equals(0, spec)
    assert.equals(0, row)
    assert.equals(0, pos)

    spec, row, pos = ScanOracle.speculate_start(cls, data, nrows, 1025, 0, nil, 0, q, 50, 3)
    assert.equals(0, spec)
    assert.equals(0, row)
    assert.equals(0, pos)
  end)

  it("speculates inside quote when block starts mid-multiline field", function()
    local cls = make_cls(",", '"')
    local q = string.byte('"')
    local lines = {
      "still inside quoted description",
      'closing line",col3',
      "r1c1,r1c2,r1c3",
      "r2c1,r2c2,r2c3",
      "r3c1,r3c2,r3c3",
    }
    local data, nrows = pack_lines(lines)
    local expected_pos = (#lines[1] + 1) + (#lines[2] + 1)

    local spec, row, pos = ScanOracle.speculate_start(cls, data, nrows, 1025, 0, nil, 0, q, 50, 3)
    assert.equals(1, spec)
    assert.equals(2, row)
    assert.equals(expected_pos, pos)
  end)
end)
