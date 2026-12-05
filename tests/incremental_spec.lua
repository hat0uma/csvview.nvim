local api = vim.api
local Metrics = require("csvview.metrics")
local Parser = require("csvview.parser")
local config = require("csvview.config")
local csvview = require("csvview")
local scheduler = require("csvview.scheduler")
local strings = require("csvview.strings")
local util = require("csvview.util")
local views = require("csvview.view")

local function snapshot(metrics, lines)
  local state = { rows = {}, columns = {} }
  for lnum = 1, metrics:row_count() do
    local row = assert(metrics:row({ lnum = lnum }))
    local info = { type = row.type, fields = {} }
    if row.type == "multiline_start" or row.type == "multiline_continuation" then
      info.terminated = row.terminated
      info.end_loffset = row.end_loffset
    end
    if row.type == "multiline_continuation" then
      info.start_loffset = row.start_loffset
      info.skipped_ncol = row.skipped_ncol
    end
    local offset = row:col_offset()
    for col = offset + 1, offset + row:field_count() do
      local field = assert(row:field(col))
      local endpos = field.offset + field.len
      assert.equals(strings.display_width(lines[lnum], field.offset, endpos), field.display_width)
      assert.equals(strings.is_number(lines[lnum], field.offset, endpos), field.is_number)
      info.fields[col] = { field.offset, field.len, field.display_width, field.is_number }
    end
    state.rows[lnum] = info
  end
  for col = 1, metrics:column_count() do
    local column = metrics:column(col)
    state.columns[col] = column and column.max_width
  end
  return state
end

describe("incremental metrics", function()
  local buf, run, attach_observer
  local opts

  before_each(function()
    run = scheduler.run
    config.setup()
    opts = config.get({
      parser = { delimiter = ",", quote_char = '"', comment_lines = 2, comments = { "#" }, max_lookahead = 3 },
      view = { header_lnum = false },
    })
    buf = api.nvim_create_buf(false, true)
    api.nvim_win_set_buf(0, buf)
  end)

  after_each(function()
    scheduler.run = run
    if attach_observer then
      api.nvim_del_autocmd(attach_observer)
      attach_observer = nil
    end
    if api.nvim_buf_is_valid(buf) then
      api.nvim_buf_delete(buf, { force = true })
    end
  end)

  local function enable(lines)
    api.nvim_buf_set_lines(buf, 0, -1, false, lines)
    csvview.enable(buf, opts)
    assert(vim.wait(2000, function()
      return csvview.is_enabled(buf)
    end))
    return views.get(buf)
  end

  local function compare(view, message)
    assert(vim.wait(2000, function()
      return not view:is_locked()
    end))
    local lines = api.nvim_buf_get_lines(buf, 0, -1, false)
    local parser = Parser:new_with_source(
      string.byte('"'),
      ",",
      util.create_is_comment(opts),
      opts.parser.max_lookahead,
      Parser.LinesSource:new(lines)
    )
    local fresh = Metrics:new(buf, opts, parser)
    local parsed = false
    fresh:compute_buffer(function(err)
      assert.is_nil(err)
      parsed = true
    end)
    assert(vim.wait(2000, function()
      return parsed
    end))
    assert.same(snapshot(fresh, lines), snapshot(view.metrics, lines), message)
  end

  it("matches a fresh parse after seeded line splices and quote splits and joins", function()
    local common = { "alpha,123", "beta,\t-2e3", "東京,∞", "# comment", "", ",", "DEL\127,0", "plain,  .2 " }
    local lines = { "comment,first", "comment,second", 'id,"joined quote",7', "tail,2" }
    for _, line in ipairs(common) do
      lines[#lines + 1] = line
    end
    local view = enable(lines)
    api.nvim_buf_set_lines(buf, 2, 3, false, { 'id,"joined', ' quote",7' })
    compare(view, "split quoted field")
    api.nvim_buf_set_lines(buf, 2, 4, false, { 'id,"joined quote",7' })
    compare(view, "join quoted field")
    api.nvim_buf_set_lines(buf, 2, 3, false, { 'id,"open', "one", "two", "three", "four" })
    compare(view, "reach the quote lookahead limit")

    local seed = 57241
    local function random(limit)
      seed = seed * 48271 % 2147483647
      return seed % limit + 1
    end
    for edit = 1, 90 do
      local count = api.nvim_buf_line_count(buf)
      local first = random(count) - 1
      local action = random(3)
      local last = action == 1 and first or math.min(first + random(3), count)
      local replacement = {}
      if action ~= 2 then
        for _ = 1, random(3) do
          replacement[#replacement + 1] = common[random(#common)]
        end
      end
      api.nvim_buf_set_lines(buf, first, last, false, replacement)
      compare(view, ("edit %d, lines %d..%d"):format(edit, first + 1, last))
    end

    api.nvim_buf_set_lines(buf, 0, -1, false, {
      "first",
      "second",
      "ID,Name,Address",
      '1,"open',
      "one",
      "two",
      "three",
      '2,"Jane Smith","456 Oak Ave"',
    })
    api.nvim_buf_set_lines(buf, 6, 7, false, {})
    compare(view, "absorb the final record at the lookahead limit")
  end)

  local function one_step_per_slice()
    opts.parser.async_chunksize = 1
    scheduler.run = function(task, options)
      options.budget_ns = 0
      return run(task, options)
    end
  end

  local function numbered_lines()
    local lines = {}
    for i = 1, 300 do
      lines[i] = ("row%d,%d"):format(i, i)
    end
    return lines
  end

  it("handles two edits without yielding during an async parse", function()
    one_step_per_slice()
    local view = enable(numbered_lines())
    api.nvim_buf_set_lines(buf, 9, 13, false, { "new,10", "new,11", "new,12", "new,13" })
    assert(view:is_locked())
    api.nvim_buf_set_lines(buf, 199, 200, false, { "second,200" })
    compare(view, "both edits should be included")
  end)

  it("attaches once after a splice during the initial parse", function()
    one_step_per_slice()
    api.nvim_buf_set_lines(buf, 0, -1, false, numbered_lines())
    local attaches = 0
    attach_observer = api.nvim_create_autocmd("User", {
      pattern = "CsvViewAttach",
      callback = function(event)
        assert.equals(buf, event.data)
        attaches = attaches + 1
      end,
    })
    csvview.enable(buf, opts)
    assert.is_false(csvview.is_enabled(buf))
    api.nvim_buf_set_lines(buf, 0, 1, false, { "# added", 'spill,"two', 'lines",1' })
    api.nvim_buf_set_lines(buf, 201, 203, false, {})
    assert(vim.wait(2000, function()
      return csvview.is_enabled(buf)
    end))
    assert.is_not_nil(vim.b[buf].csvview_info)
    compare(views.get(buf), "initial parse should include both splices")
    assert.equals(1, attaches)
  end)

  it("flushes pending records and reuses the scheduler for later edits", function()
    one_step_per_slice()
    local view = enable(numbered_lines())
    local metrics = view.metrics
    local job = metrics._job
    api.nvim_buf_set_lines(buf, 9, 13, false, { 'id,"one', "two", 'three",1', "id,3" })
    api.nvim_buf_set_lines(buf, 200, 201, false, { "second,200" })
    assert.is_true(metrics:is_dirty())
    metrics:flush()
    assert.is_false(metrics:is_dirty())
    assert.is_false(view:is_locked())
    assert.equals(job, metrics._job)
    compare(view, "flushed metrics should match a fresh parse")
  end)

  it("shrinks column widths and removes empty trailing columns", function()
    local view = enable({ "# first", "# second", "widest,large,tail", "smaller,value,", "next,xx" })
    local column = view.metrics:column(1)
    local version = view.metrics:layout_version()
    api.nvim_buf_set_lines(buf, 2, 3, false, {})
    compare(view, "delete the widest trailing cell")
    assert.equals(0, view.metrics:column_width(3))
    api.nvim_buf_set_lines(buf, 2, 3, false, { "a,y" })
    compare(view, "shorten the widest remaining first cell and drop the empty column")
    assert.equals(4, column.max_width)
    assert.equals(4, column.max_row)
    assert.is_nil(view.metrics:column(3))
    assert.is_true(view.metrics:layout_version() > version)
  end)

  it("reports one set of changed intervals to all pending callbacks", function()
    one_step_per_slice()
    api.nvim_buf_set_lines(buf, 0, -1, false, numbered_lines())
    local metrics = Metrics:new(buf, opts, Parser:new(buf, opts, '"', ","))
    metrics:compute_buffer()
    metrics:flush()
    local flags
    api.nvim_buf_set_lines(buf, 9, 12, false, { "row10,99", "row11,99", "row12,99" })
    metrics:update(9, 12, 12, function(err, result)
      assert.is_nil(err)
      assert.is_false(metrics:is_dirty())
      flags = result
      metrics:flush()
    end)
    api.nvim_buf_set_lines(buf, 199, 200, false, { "row200,999" })
    local second_flags
    metrics:update(199, 200, 200, function(err, result)
      assert.is_nil(err)
      second_flags = result
    end)
    metrics:flush()
    assert.equals(flags, second_flags)
    assert.same({
      widths_changed = false,
      changed = { { s = 10, e = 12 }, { s = 200, e = 200 } },
    }, flags)
    metrics:dispose()
  end)

  it("rebuilds from the current buffer size when a reload replaces pending work", function()
    one_step_per_slice()
    api.nvim_buf_set_lines(buf, 0, -1, false, numbered_lines())
    local metrics = Metrics:new(buf, opts, Parser:new(buf, opts, '"', ","))
    local completed = 0
    local function done(err)
      assert.is_nil(err)
      completed = completed + 1
    end
    metrics:compute_buffer(done)
    assert.is_true(metrics:is_dirty())
    api.nvim_buf_set_lines(buf, 0, -1, false, { "# first", "# second", "reload,1", "tail,2" })
    metrics:compute_buffer(done)
    metrics:flush()
    assert.equals(2, completed)
    assert.equals(4, metrics:row_count())
    assert.equals(6, metrics:column_width(1))
    metrics:dispose()
  end)

  it("keeps parser field bounds across the 16-bit offset limit", function()
    local line = ("x"):rep(65535) .. "|||7" .. ("|||"):rep(300)
    local parser = Parser:new_with_source(string.byte('"'), "|||", function()
      return false
    end, 3, Parser.LinesSource:new({ line }))
    local metrics = Metrics:new(buf, opts, parser)
    metrics:compute_buffer()
    metrics:flush()
    assert.same({ 0, 65535, 65535, false }, { metrics:field_bounds(1, 1) })
    assert.same({ 65538, 65539, 1, true }, { metrics:field_bounds(1, 2) })
    assert.same({ #line, #line, 0, false }, { metrics:field_bounds(1, 302) })
    assert.equals(302, metrics:column_count())
    metrics:dispose()
  end)

  it("matches a fresh parse after batches of overlapping and disjoint splices", function()
    one_step_per_slice()
    local corpus = { 'a,"open', 'end",b', "# comment", '""', "one,two", "", 'a,"b","c' }
    local seed = 370819
    local function random(limit)
      seed = seed * 48271 % 2147483647
      return seed % limit + 1
    end
    local lines = {}
    for i = 1, 75 do
      lines[i] = corpus[random(#corpus)]
    end
    local view = enable(lines)
    for batch = 1, 100 do
      for _ = 1, 5 do
        local count = api.nvim_buf_line_count(buf)
        local first = random(count + 1) - 1
        local last = math.min(first + random(5) - 1, count)
        local replacement = {}
        for i = 1, random(5) - 1 do
          replacement[i] = corpus[random(#corpus)]
        end
        api.nvim_buf_set_lines(buf, first, last, false, replacement)
      end
      view.metrics:flush()
      compare(view, ("batched splices %d"):format(batch))
    end
  end)

  it("cancels parse work on disable and unload", function()
    opts.parser.async_chunksize = 1
    local job
    local function run_one_step(task, options)
      options.budget_ns = 0
      job = run(task, options)
      return job
    end

    local lines = vim.split(("row,123\n"):rep(300), "\n", { trimempty = true })
    api.nvim_buf_set_lines(buf, 0, -1, false, lines)
    scheduler.run = run_one_step
    csvview.enable(buf, opts)
    assert.is_false(csvview.is_enabled(buf))
    csvview.disable(buf)
    assert.is_true(job:is_idle())
    vim.wait(30, function()
      return csvview.is_enabled(buf)
    end)
    assert.is_false(csvview.is_enabled(buf))
    assert.is_nil(vim.b[buf].csvview_info)

    csvview.enable(buf, opts)
    api.nvim_buf_delete(buf, { force = true })
    assert.is_true(job:is_idle())
    vim.wait(30, function()
      return views.get(buf) ~= nil
    end)
    assert.is_nil(views.get(buf))

    buf = api.nvim_create_buf(false, true)
    api.nvim_win_set_buf(0, buf)
    local view = enable(lines)
    api.nvim_buf_set_lines(buf, 9, 12, false, { "new,10", "new,11", "new,12" })
    assert.is_true(view:is_locked())
    assert.is_false(job:is_idle())
    csvview.disable(buf)
    assert.is_true(job:is_idle())
    vim.wait(30, function()
      return view.metrics:row_count() > 0
    end)
    assert.equals(0, view.metrics:row_count())
  end)
end)
