---@diagnostic disable: invisible, access-invisible
local api = vim.api
local config = require("csvview.config")
local csvview = require("csvview")
local preview = require("csvview.preview")
local testutil = require("tests.testutil")
local views = require("csvview.view")

describe("max_column_width", function()
  local ns = api.nvim_get_namespaces().csv_extmark
  local buf ---@type integer

  ---@param lines string[]
  ---@param view_opts? CsvView.Options.View
  ---@return CsvView.View
  local function enable(lines, view_opts)
    api.nvim_buf_set_lines(buf, 0, -1, false, lines)
    csvview.enable(buf, {
      parser = { delimiter = ",", quote_char = '"' },
      view = vim.tbl_deep_extend("force", {
        header_lnum = false,
        max_column_width = 8,
        sticky_header = { enabled = false },
        sticky_columns = { enabled = false },
      }, view_opts or {}),
    })
    assert(vim.wait(2000, function()
      return csvview.is_enabled(buf)
    end))
    vim.cmd("redraw!")
    return assert(views.get(buf))
  end

  local function rendered()
    vim.cmd("redraw!")
    return testutil.get_lines_with_extmarks(buf, ns)
  end

  before_each(function()
    csvview.setup()
    buf = api.nvim_create_buf(false, true)
    api.nvim_win_set_buf(0, buf)
  end)

  after_each(function()
    preview.close()
    if csvview.is_enabled(buf) then
      csvview.disable(buf)
    end
    api.nvim_buf_delete(buf, { force = true })
  end)

  it("truncates wide fields with a marker and caps the column width", function()
    enable({
      "id,text,num",
      "1,a very long description,123456789012",
      "2,short,42",
    })
    assert.same({
      "id     ,text      ,num       ",
      "      1,a very …  ,  1234567…",
      "      2,short     ,        42",
    }, rendered())
  end)

  it("keeps the cut on a character boundary for double-width characters", function()
    enable({
      "あいうえおかきく,x",
      "abc,y",
    })
    assert.same({
      "あいう…   ,x      ",
      "abc       ,y      ",
    }, rendered())
  end)

  it("truncates quoted fields with the delimiter inside", function()
    enable({ '"quoted, with comma",x' })
    assert.same({ '"quoted…  ,x      ' }, rendered())
  end)

  it("conceals the overflow in border mode as well", function()
    enable({ "abcdefghijkl,x" }, { display_mode = "border" })
    assert.same({ "abcdefg…  │x      " }, rendered())
  end)

  it("does not truncate when disabled", function()
    enable({ "abcdefghijkl,x" }, { max_column_width = false })
    assert.same({ "abcdefghijkl  ,x      " }, rendered())
  end)

  it("lifts the limit for the column being edited in Insert mode", function()
    local view = enable({
      "abcdefghijkl,mnopqrstuvwxyz,1",
      "short,also short,2",
    })
    local function trigger(event, lnum, col)
      api.nvim_win_set_cursor(0, { lnum, col })
      api.nvim_exec_autocmds(event, { buffer = buf })
    end

    trigger("InsertEnter", 1, 3)
    assert.same({
      "abcdefghijkl  ,mnopqrs…  ,      1",
      "short         ,also sh…  ,      2",
    }, rendered())
    -- 12 cells + spacing 2 + delimiter 1
    assert.equals(15, view:pinned_width(1))

    -- Just before the delimiter still edits the first column.
    trigger("CursorMovedI", 2, 5)
    assert.same("short         ,also sh…  ,      2", rendered()[2])

    trigger("CursorMovedI", 1, 14)
    assert.same({
      "abcdefg…  ,mnopqrstuvwxyz  ,      1",
      "short     ,also short      ,      2",
    }, rendered())
    assert.equals(11, view:pinned_width(1))

    trigger("InsertLeave", 1, 14)
    assert.same({
      "abcdefg…  ,mnopqrs…  ,      1",
      "short     ,also sh…  ,      2",
    }, rendered())
  end)

  it("widens multiline continuations with the column being edited", function()
    enable({
      'abcdefghijkl,"line1',
      'line2",z',
    })
    api.nvim_win_set_cursor(0, { 1, 0 })
    api.nvim_exec_autocmds("InsertEnter", { buffer = buf })
    assert.same({
      'abcdefghijkl  ,"line1  ',
      '               line2"  ,z      ',
    }, rendered())
  end)

  it("aligns multiline continuations with the capped width", function()
    enable({
      'abcdefghijkl,"line1',
      'line2",z',
    })
    assert.same({
      'abcdefg…  ,"line1  ',
      '           line2"  ,z      ',
    }, rendered())
  end)

  it("uses the capped width for pinned columns", function()
    local view = enable({ "abcdefghijkl,x" })
    -- 8 cells + spacing 2 + delimiter 1
    assert.equals(11, view:pinned_width(1))
  end)

  it("rejects invalid widths", function()
    for _, value in ipairs({ 0, -1, 1.5, "10" }) do
      assert.has_error(function()
        config.get({
          view = {
            max_column_width = value --[[@as integer]],
          },
        })
      end)
    end
    assert.has_no.errors(function()
      config.get({ view = { max_column_width = false } })
    end)
  end)
end)

describe("preview_field", function()
  local buf ---@type integer

  before_each(function()
    csvview.setup()
    buf = api.nvim_create_buf(false, true)
    api.nvim_win_set_buf(0, buf)
    api.nvim_buf_set_lines(buf, 0, -1, false, {
      "name,memo",
      'a,"say ""hi""',
      'second line",b',
    })
    csvview.enable(buf, {
      parser = { delimiter = ",", quote_char = '"' },
      view = {
        header_lnum = 1,
        max_column_width = 5,
        sticky_header = { enabled = false },
        sticky_columns = { enabled = false },
      },
    })
    assert(vim.wait(2000, function()
      return csvview.is_enabled(buf)
    end))
  end)

  after_each(function()
    preview.close()
    csvview.disable(buf)
    api.nvim_buf_delete(buf, { force = true })
  end)

  local function floats()
    return vim.tbl_filter(function(winid)
      return api.nvim_win_get_config(winid).relative ~= ""
    end, api.nvim_list_wins())
  end

  it("shows the raw field text with the header name", function()
    local source = api.nvim_get_current_win()
    api.nvim_win_set_cursor(0, { 2, 3 })
    preview.field(0)
    local wins = floats()
    assert.equals(1, #wins)
    local float_buf = api.nvim_win_get_buf(wins[1])
    assert.same({ '"say ""hi""', 'second line"' }, api.nvim_buf_get_lines(float_buf, 0, -1, true))
    local title = api.nvim_win_get_config(wins[1]).title
    assert.same(" memo ", type(title) == "table" and title[1][1] or title)
    assert.equals(source, api.nvim_get_current_win())

    -- A second call moves into the preview.
    preview.field(0)
    assert.equals(wins[1], api.nvim_get_current_win())
  end)

  it("closes when the cursor moves in the source buffer", function()
    api.nvim_win_set_cursor(0, { 2, 0 })
    preview.field(0)
    assert.equals(1, #floats())
    api.nvim_exec_autocmds("CursorMoved", { buffer = buf })
    assert.equals(0, #floats())
  end)
end)
