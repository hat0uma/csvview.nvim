local ffi = require("ffi")
local lexer = require("csvview.parser.lexer")
local predictor = require("csvview.parser.boundary_predictor")

local function pack_lines(lines)
  local joined = table.concat(lines, "\0") .. "\0"
  return ffi.new("uint8_t[?]", #joined, joined), #lines
end

local function make_cls(delim, quote)
  local cls = ffi.new("uint8_t[256]")
  lexer.fill_cls(cls, string.byte(delim), string.byte(quote), true)
  return cls
end

describe("parser.boundary_predictor", function()
  it("probes line structure across empty lines, escaped quotes, and open quotes", function()
    local cls = make_cls(",", '"')
    local q = string.byte('"')
    local data = pack_lines({ "", 'a,"b""c",d', 'a,"open' })

    local nf, inq, np = predictor.probe_line_struct(cls, data, 0, q, false)
    assert.equals(0, nf)
    assert.is_false(inq)

    -- Empty line while inside quote still contributes 1 continuation segment and stays open
    local nf_in, inq_in = predictor.probe_line_struct(cls, data, 0, q, true)
    assert.equals(1, nf_in)
    assert.is_true(inq_in)

    nf, inq, np = predictor.probe_line_struct(cls, data, np, q, false)
    assert.equals(3, nf)
    assert.is_false(inq)

    nf, inq = predictor.probe_line_struct(cls, data, np, q, false)
    assert.equals(2, nf)
    assert.is_true(inq)
  end)

  it("predicts outside quote for start_lnum == 1 and clean blocks", function()
    local cls = make_cls(",", '"')
    local q = string.byte('"')
    local data, nrows = pack_lines({
      "a,b,c",
      "d,e,f",
      "g,h,i",
    })
    local spec, row, pos = predictor.predict_start(cls, data, nrows, 1, 0, nil, 0, q, 50, 3)
    assert.equals(0, spec)
    assert.equals(0, row)
    assert.equals(0, pos)

    spec, row, pos = predictor.predict_start(cls, data, nrows, 1025, 0, nil, 0, q, 50, 3)
    assert.equals(0, spec)
    assert.equals(0, row)
    assert.equals(0, pos)
  end)

  it("predicts inside quote when block starts mid-multiline field", function()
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

    local spec, row, pos = predictor.predict_start(cls, data, nrows, 1025, 0, nil, 0, q, 50, 3)
    assert.equals(1, spec)
    assert.equals(2, row)
    assert.equals(expected_pos, pos)
  end)
end)
