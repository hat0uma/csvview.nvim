-- These cases inspect the view's private render counter directly.
---@diagnostic disable: invisible, access-invisible
local api = vim.api
local csvview = require("csvview")
local sticky_columns = require("csvview.sticky_columns")
local sticky_header = require("csvview.sticky_header")
local views = require("csvview.view")
local win_overlay = require("csvview.win_overlay")
local ns = api.nvim_get_namespaces().csv_extmark

describe("view invalidation and eviction", function()
  local buf ---@type integer
  local view ---@type CsvView.View

  local function enable(lines, opts)
    api.nvim_buf_set_lines(buf, 0, -1, false, lines)
    csvview.enable(buf, {
      parser = { delimiter = ",", quote_char = '"', comments = { "#" } },
      view = vim.tbl_deep_extend("force", {
        header_lnum = false,
        sticky_header = { enabled = false },
        sticky_columns = { enabled = false },
      }, opts or {}),
    })
    assert(vim.wait(2000, function()
      return csvview.is_enabled(buf)
    end))
    view = assert(views.get(buf))
    vim.cmd("redraw!")
  end

  local function marks_at(lnum)
    return api.nvim_buf_get_extmarks(buf, ns, { lnum - 1, 0 }, { lnum - 1, -1 }, {})
  end

  local function mark_id(lnum)
    ---@diagnostic disable-next-line: unnecessary-assert
    return assert(marks_at(lnum)[1])[1]
  end

  local function rendered_snapshot()
    local marks = api.nvim_buf_get_extmarks(buf, ns, 0, -1, { details = true })
    for _, mark in ipairs(marks) do
      mark[1] = 0
    end
    return marks
  end

  local function assert_matches_fresh_redraw(edit)
    assert(vim.wait(1000, function()
      return not view:is_locked()
    end))
    vim.cmd("redraw!")
    local incremental = rendered_snapshot()
    view:clear()
    vim.cmd("redraw!")
    assert.same(rendered_snapshot(), incremental, edit)
  end

  before_each(function()
    buf = api.nvim_create_buf(false, true)
    api.nvim_win_set_buf(0, buf)
  end)

  after_each(function()
    api.nvim_buf_delete(buf, { force = true })
  end)

  it("rerenders same-width changes in place and preserves untouched mark IDs", function()
    enable({ "name,value", "1,xx", "2,yy", "3,zz" })
    local first, edited, tail = mark_id(1), mark_id(2), mark_id(3)
    api.nvim_buf_set_text(buf, 1, 2, 1, 3, { "X" })
    vim.cmd("redraw!")
    assert.equals(first, mark_id(1))
    assert.not_equals(edited, mark_id(2))
    assert.equals(tail, mark_id(3))
    assert.equals(4, view._rendered_n)
  end)

  it("shifts rendered lines through splices and repairs boundary padding on undo", function()
    enable({ "name,value", "1,xx", "2,yy", "3,zz", "4,ww" })
    -- Put the two splices in an undo block of their own.
    vim.bo[buf].undolevels = vim.bo[buf].undolevels
    local tail = mark_id(5)
    api.nvim_buf_set_lines(buf, 1, 1, false, { "0,aa" })
    vim.cmd("redraw!")
    assert.equals(tail, mark_id(6))
    assert.equals(6, view._rendered_n)
    api.nvim_buf_set_lines(buf, 2, 4, false, {})
    vim.cmd("redraw!")
    assert.equals(tail, mark_id(4))
    assert.equals(4, view._rendered_n)

    vim.cmd("undo")
    assert(vim.wait(1000, function()
      return not view:is_locked()
    end))
    vim.cmd("redraw!")
    assert.equals(tail, mark_id(5))
    assert.equals(5, view._rendered_n)
    local incremental = rendered_snapshot()
    view:clear()
    vim.cmd("redraw!")
    assert.same(rendered_snapshot(), incremental)
  end)

  for _, command in ipairs({ "normal! J", "normal! gJ", "2,3join" }) do
    it("clears stale extmarks after " .. command .. " joins two lines", function()
      enable({ "a,b,c", "", 'c",d', "b", "b", ",", "b" })
      api.nvim_win_set_cursor(0, { 2, 0 })
      vim.cmd(command)
      assert.equals(6, api.nvim_buf_line_count(buf))
      assert_matches_fresh_redraw(command)
    end)
  end

  it("matches a fresh redraw through mixed normal-mode and API edits", function()
    enable({ "name,value", "1,xx", "2,yy", "3,zz", "# comment", '4,"aa', 'bb"', "5,ww" })
    local function normal(lnum, keys)
      api.nvim_win_set_cursor(0, { lnum, 0 })
      vim.cmd.normal({ args = { keys }, bang = true })
      assert_matches_fresh_redraw(vim.fn.keytrans(keys))
    end

    vim.bo[buf].undolevels = vim.bo[buf].undolevels
    normal(2, "dd")
    normal(2, "yyp")
    normal(3, "J")
    vim.bo[buf].undolevels = vim.bo[buf].undolevels
    local before_join = api.nvim_buf_get_lines(buf, 0, -1, false)
    normal(5, "gJ")
    local after_join = api.nvim_buf_get_lines(buf, 0, -1, false)
    assert.equals(#before_join - 1, #after_join)
    normal(2, "u")
    assert.same(before_join, api.nvim_buf_get_lines(buf, 0, -1, false))
    normal(2, "\18") -- CTRL-R
    assert.same(after_join, api.nvim_buf_get_lines(buf, 0, -1, false))

    api.nvim_buf_set_lines(buf, 1, 2, false, { "6,qq", "7,rr" })
    assert_matches_fresh_redraw("nvim_buf_set_lines")
    api.nvim_buf_set_text(buf, 2, 2, 3, 0, { "ss", "8,tt", "" })
    assert_matches_fresh_redraw("nvim_buf_set_text")
  end)

  it("clears pending metrics and rebuilds them on the next edit", function()
    enable({ "name,value", "1,xx", "2,yy", "3,zz" })
    local metrics = view.metrics
    local job = assert(metrics._job)
    job._granularity = 1
    job._budget_ns = 0
    api.nvim_buf_set_lines(buf, 1, 3, false, { "4,aa", "5,bb" })
    assert.is_true(metrics:is_dirty())

    metrics:clear()
    assert.is_false(metrics:is_dirty())
    assert.equals(0, metrics._store.nlines)
    assert.equals(0, metrics:column_count())

    api.nvim_buf_set_text(buf, 2, 2, 2, 3, { "C" })
    assert_matches_fresh_redraw("edit after clearing metrics")
    assert.equals(4, metrics._store.nlines)
    assert.equals(2, metrics:column_count())
  end)

  it("preserves a preceding comment and clears marks collapsed onto EOF", function()
    enable({ "# comment", "1,aa", "2,bb", "3,cc" })
    api.nvim_buf_set_lines(buf, 1, 2, false, { "4,dd" })
    api.nvim_buf_set_lines(buf, 3, 4, false, { "5,ee", "6,ff" })
    vim.cmd("redraw!")
    assert.equals(1, #marks_at(1))
    assert.same({}, marks_at(6))
    local incremental = rendered_snapshot()
    view:clear()
    vim.cmd("redraw!")
    assert.same(rendered_snapshot(), incremental)
  end)

  it("requests full refresh when widths change or an edit touches a fixed header", function()
    enable({ "aa,bb", "cc,dd", "ee,ff", "gg,hh" }, { header_lnum = 2 })
    local full_refreshes = 0
    function view:clear()
      full_refreshes = full_refreshes + 1
      return views.View.clear(self)
    end
    api.nvim_buf_set_text(buf, 2, 0, 2, 2, { "much wider" })
    assert.is_true(vim.b[buf].csvview_refresh_requested)
    vim.cmd("redraw!")
    assert.equals(1, full_refreshes)
    api.nvim_buf_set_text(buf, 0, 0, 0, 2, { "AA" })
    assert.is_true(vim.b[buf].csvview_refresh_requested)
    vim.cmd("redraw!")
    assert.equals(2, full_refreshes)
  end)

  it("tracks edits above the header while an earlier edit is still being parsed", function()
    enable({ "aa,bb", "cc,dd", "ee,ff", "gg,hh", "ii,jj", "kk,ll" }, { header_lnum = 2 })
    local job = assert(view.metrics._job)
    job._granularity = 1
    job._budget_ns = 0
    api.nvim_buf_set_lines(buf, 3, 5, false, { "GG,HH", "II,JJ" })
    assert.is_true(view.metrics:is_dirty())
    api.nvim_buf_set_text(buf, 0, 0, 0, 2, { "AA" })
    view.metrics:flush()
    assert.is_false(view:is_locked())
    assert.is_true(vim.b[buf].csvview_refresh_requested)
  end)

  it("evicts offscreen marks while retaining viewport bands and the header", function()
    local lines = {}
    for i = 1, 2600 do
      lines[i] = "row,value"
    end
    enable(lines, { header_lnum = 1000 })
    local float = api.nvim_open_win(buf, false, {
      relative = "editor",
      row = 0,
      col = 0,
      width = 20,
      height = 4,
      style = "minimal",
    })
    api.nvim_win_set_cursor(float, { 2100, 0 })
    vim.cmd("redraw!")
    view:render_lines(1, #lines)
    local header, visible, floating = mark_id(1000), mark_id(10), mark_id(2100)
    assert.has_no.errors(function()
      view:render_window(api.nvim_get_current_win(), 1, 10)
    end)
    assert.is_true(view._evict_scheduled)
    assert(vim.wait(1000, function()
      return not view._evict_scheduled
    end))
    assert.same({}, marks_at(500))
    assert.equals(header, mark_id(1000))
    assert.equals(visible, mark_id(10))
    assert.equals(floating, mark_id(2100))
    assert.is_true(view._rendered_n < 200)
    api.nvim_win_close(float, true)
  end)

  it("skips repeated overlay writes and reapplies changed options and geometry", function()
    local lines = {}
    for i = 1, 40 do
      lines[i] = "row," .. string.rep("x", 180)
    end
    enable(lines, { header_lnum = 1, sticky_header = { enabled = true }, sticky_columns = { enabled = true } })
    vim.fn.winrestview({ topline = 10, lnum = 15, leftcol = 20, col = 60 })
    local parent = api.nvim_get_current_win()
    sticky_header.redraw()
    sticky_columns.redraw()
    -- Window maps are keyed by window id and may be missing an entry.
    ---@diagnostic disable-next-line: unnecessary-assert
    local header = assert(sticky_header._sticky_header_wins[parent])
    ---@diagnostic disable-next-line: unnecessary-assert
    local columns = assert(sticky_columns._sticky_columns_wins[parent])
    ---@diagnostic disable-next-line: unnecessary-assert
    assert(sticky_columns._corner_wins[parent])

    local configure = api.nvim_win_set_config
    local setup_header = win_overlay.setup_overlay_win_options
    local setup_view = view.setup_window
    local configs, header_setups, view_setups = 0, 0, 0
    ---@diagnostic disable-next-line: duplicate-set-field
    api.nvim_win_set_config = function(...)
      configs = configs + 1
      return configure(...)
    end
    ---@diagnostic disable-next-line: duplicate-set-field
    win_overlay.setup_overlay_win_options = function(...)
      header_setups = header_setups + 1
      return setup_header(...)
    end
    function view:setup_window(...)
      view_setups = view_setups + 1
      return setup_view(self, ...)
    end
    local ok, err = pcall(function()
      sticky_header.redraw()
      sticky_columns.redraw()
      assert.same({ 0, 0, 0 }, { configs, header_setups, view_setups })
      vim.wo[parent].relativenumber = true
      sticky_header.redraw()
      assert.is_true(vim.wo[header].relativenumber)
      assert.equals(1, header_setups)
      local wanted = assert(view:pinned_width(1)) + 4
      view.opts.view.spacing = (view.opts.view.spacing + 4) --[[@as integer]]
      sticky_columns.redraw()
      assert.equals(wanted, api.nvim_win_get_width(columns))
      assert.equals(0, view_setups)
    end)
    api.nvim_win_set_config = configure
    win_overlay.setup_overlay_win_options = setup_header
    view.setup_window = setup_view
    assert(ok, err)
  end)
end)
