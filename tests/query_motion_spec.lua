local api = vim.api
local csvview = require("csvview")
local motion = require("csvview.motion")
local query = require("csvview.query")
local util = require("csvview.util")
local views = require("csvview.view")

describe("coordinate queries and motions", function()
  local buf, metrics

  local function parse(lines)
    api.nvim_buf_set_lines(buf, 0, -1, false, lines)
    csvview.enable(buf, {
      parser = { delimiter = "||", quote_char = '"', comments = { "#" } },
      view = { header_lnum = false },
    })
    assert(vim.wait(2000, function()
      return csvview.is_enabled(buf)
    end))
    metrics = assert(views.get(buf)).metrics
  end

  before_each(function()
    buf = api.nvim_create_buf(false, true)
    api.nvim_win_set_buf(0, buf)
    parse({
      "# note",
      'id||"alpha',
      "middle",
      'omega"||"b',
      '"||9',
      '||"a""b"||',
      "é||z",
      '"closed"||"unterminated""',
    })
  end)

  after_each(function()
    api.nvim_buf_delete(buf, { force = true })
  end)

  it("resolves physical segments to complete logical fields", function()
    assert.same({ 2, 5 }, { query.record_range(metrics, 3) })
    assert.same({ 1, 1 }, { query.record_range(metrics, 1) })
    assert.is_nil(query.record_range(metrics, 9))
    assert.equals(4, query.record_field_count(metrics, 3))
    assert.equals(0, query.record_field_count(metrics, 1))
    assert.equals(2, query.row_idx(metrics, 5))
    assert.equals(6, query.lnum(metrics, 3))
    assert.same({ 2, 4, 4, 6 }, { query.field_range(metrics, 5, 2) })
    assert.same({ 4, 8, 5, 1 }, { query.field_range(metrics, 2, 3) })
    assert.same({ 5, 3, 5, 4 }, { query.field_range(metrics, 2, 4) })
    assert.is_nil(query.field_range(metrics, 2, 5))
    assert.is_nil(query.field_at(metrics, 1, 0))
    assert.same({ 2, 2, 4, 4, 6 }, { query.field_at(metrics, 4, 7) })
    assert.same({ 3, 4, 8, 5, 1 }, { query.field_at(metrics, 4, 8) })
    assert.same({ 3, 6, 10, 6, 10 }, { query.field_at(metrics, 6, 10) })
  end)

  it("binary-searches wide records and assigns delimiters to their preceding fields", function()
    local line = string.rep("a||", 1000) .. "é"
    api.nvim_buf_set_lines(buf, 6, 7, false, { line })
    metrics:flush()
    assert.same({ 1000, 7, 2997, 7, 2998 }, { query.field_at(metrics, 7, 2999) })
    assert.same({ 1001, 7, 3000, 7, 3002 }, { query.field_at(metrics, 7, 3000) })
  end)

  it("expands delimiters and strips only complete enclosing quotes", function()
    local quote = string.byte('"')
    assert.same({ 2, 4, 4, 8 }, { query.field_outer_range(metrics, 2, 2) })
    assert.same({ 5, 1, 5, 4 }, { query.field_outer_range(metrics, 3, 4) })
    assert.same({ 6, 8, 6, 10 }, { query.field_outer_range(metrics, 6, 3) })
    assert.same({ 2, 5, 4, 5 }, { query.field_inner_range(metrics, buf, 3, 2, quote) })
    assert.same({ 6, 3, 6, 7 }, { query.field_inner_range(metrics, buf, 6, 2, quote) })
    assert.same({ 8, 1, 8, 7 }, { query.field_inner_range(metrics, buf, 8, 1, quote) })
    assert.same({ 8, 10, 8, 25 }, { query.field_inner_range(metrics, buf, 8, 2, quote) })
  end)

  it("iterates physical column segments and traverses logical records both ways", function()
    local segments = {}
    for lnum, sc, ec, width, numeric in query.iter_column(metrics, 2, 2, 4) do
      segments[#segments + 1] = { lnum, sc, ec, width, numeric }
    end
    assert.same({ { 2, 4, 10, 6, false }, { 3, 0, 6, 6, false }, { 4, 0, 6, 6, false } }, segments)

    local forward, backward = {}, {}
    for row, first, last in query.iter_records(metrics, 1, 1) do
      forward[#forward + 1] = { row, first, last }
    end
    for row, first, last in query.iter_records(metrics, 2, -1) do
      backward[#backward + 1] = { row, first, last }
    end
    assert.same({ { 1, 1, 1 }, { 2, 2, 5 }, { 3, 6, 6 }, { 4, 7, 7 }, { 5, 8, 8 } }, forward)
    assert.same({ { 2, 2, 5 }, { 1, 1, 1 } }, backward)
  end)

  it("calculates independent moves and anchors without changing a window cursor", function()
    api.nvim_win_set_cursor(0, { 7, 0 })
    assert.same({ 2, 4 }, { motion.move(metrics, 2, 4, 1, 0, true) })
    assert.same({ 3, 1 }, { motion.move(metrics, 2, 4, 0, 1, true) })
    assert.same({ 2, 1 }, { motion.move(metrics, 1, 1, 1, 0, true) })
    assert.same({ 1, 0 }, { motion.anchor(metrics, 1, 1, "end") })
    assert.same({ 4, 8 }, { motion.anchor(metrics, 2, 3, "start") })
    assert.same({ 5, 0 }, { motion.anchor(metrics, 2, 3, "end") })
    assert.same({ 7, 1 }, { motion.anchor(metrics, 4, 1, "end") })
    assert.same({ 2, 4 }, { motion.prev_field_start(metrics, buf, 3, 1) })
    assert.same({ 4, 5 }, { motion.next_field_end(metrics, buf, 3, 1) })
    assert.same({ 6, 7 }, { motion.prev_field_end(metrics, buf, 7, 0) })
    assert.same({ 7, 4 }, { motion.next_field_start(metrics, buf, 7, 0) })
    assert.same(
      { kind = "field", pos = { 2, 2 }, anchor = "inside", text = '"alpha\nmiddle\nomega"' },
      motion.cursor_info(metrics, buf, 3, 1)
    )
    assert.same({ kind = "comment", pos = { 1 } }, motion.cursor_info(metrics, buf, 1, 1))
    assert.same({ 7, 0 }, api.nvim_win_get_cursor(0))
  end)

  it("selects a field in the resolved window and reads explicit window cursors", function()
    local csv_win = api.nvim_get_current_win()
    api.nvim_win_set_cursor(csv_win, { 6, 3 })
    vim.cmd("new")
    local other_win = api.nvim_get_current_win()
    local other_buf = api.nvim_get_current_buf()
    assert.same({ 3, 2 }, util.get_cursor(buf, csv_win).pos)
    require("csvview.textobject").field(buf)
    assert.same({ 6, 7 }, api.nvim_win_get_cursor(csv_win))
    assert.same({ 1, 0 }, api.nvim_win_get_cursor(other_win))
    assert.equals(csv_win, api.nvim_get_current_win())
    vim.cmd("normal! y")
    assert.equals('"a""b"', vim.fn.getreg("0"))
    api.nvim_buf_delete(other_buf, { force = true })
  end)
end)
