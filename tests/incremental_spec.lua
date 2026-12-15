local api = vim.api
local Metrics = require("csvview.metrics")
local Parser = require("csvview.parser")
local config = require("csvview.config")
local csvview = require("csvview")
local scheduler = require("csvview.scheduler")
local snapshot = require("tests.metrics_snapshot")
local views = require("csvview.view")

describe("incremental metrics", function()
  local buf ---@type integer
  local run ---@type fun(task: CsvView.Scheduler.Task, opts: table): CsvView.Scheduler.Job
  local attach_observer ---@type integer?
  local opts ---@type CsvView.InternalOptions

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
    return assert(views.get(buf))
  end

  local function compare(view, message)
    assert(vim.wait(2000, function()
      return not view:is_locked()
    end))
    local lines = api.nvim_buf_get_lines(buf, 0, -1, false)
    local parser = Parser.new(lines, opts.parser, '"', ",")
    local fresh = Metrics:new(buf, opts, parser)
    local parsed = false
    fresh:compute_buffer(function(err)
      assert.is_nil(err)
      parsed = true
    end)
    assert(vim.wait(2000, function()
      return parsed
    end))
    assert.same(snapshot(fresh), snapshot(view.metrics), message)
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
    ---@param limit integer
    ---@return integer
    local function random(limit)
      seed = seed * 48271 % 2147483647
      return seed % limit + 1
    end
    for edit = 1, 90 do
      local count = api.nvim_buf_line_count(buf)
      local first = random(count) - 1
      local action = random(3)
      local last = action == 1 and first or math.min(first + random(3), count) --[[@as integer]]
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

  it("stores uniform blocks finished by the sequential scanner without per-line arrays", function()
    local lines = {}
    for i = 1, 3000 do
      lines[i] = ("row%d,%d"):format(i, i)
    end
    lines[2000], lines[2001] = 'quoted,"multi', 'line",x'
    local view = enable(lines)
    compare(view, "initial parse")
    local store = view.metrics._store
    local function block_at(lnum)
      return (assert(store:locate(lnum)))
    end
    -- Lines 1-2 are comments (`comment_lines = 2`) and lines 2000-2001 form one record.
    assert.is_not_nil(block_at(1).lines)
    assert.is_not_nil(block_at(2000).lines)
    assert.is_nil(block_at(2500).lines)
    assert.equals(2, block_at(2500).uniform_nf)

    -- Re-parsing an edit inside a compact block compacts it again.
    api.nvim_buf_set_lines(buf, 2499, 2500, false, { "edited,1" })
    compare(view, "same field count")
    assert.is_nil(block_at(2500).lines)

    -- A row with another field count keeps the per-line array.
    api.nvim_buf_set_lines(buf, 2599, 2600, false, { "a,b,c" })
    compare(view, "different field count")
    assert.is_not_nil(block_at(2600).lines)
  end)

  local function one_step_per_slice()
    opts.parser.async_chunksize = 1
    ---@diagnostic disable-next-line: duplicate-set-field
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

  for _, workers in ipairs({ 0, 2 }) do
    it("measures the rightmost cell without wrapping before attach (workers=" .. workers .. ")", function()
      vim.wo.wrap = true
      opts.parser.workers = workers
      local line = string.rep("a", api.nvim_win_get_width(0) - 2) .. ",😀"
      local lines = { "# first", "# second" }
      for i = 3, 5000 do
        lines[i] = line
      end
      local view = enable(lines)
      assert.is_false(vim.wo.wrap)
      assert.equals(2, view.metrics:column_width(2))
      assert.equals(2, view.metrics:_segments(3)[1].display_width)
    end)
  end

  it("restores wrap before reporting a scan failure", function()
    vim.wo.wrap = true
    local parser = Parser.new(buf, opts.parser, '"', ",")
    local metrics = Metrics:new(buf, opts, parser)
    ---@diagnostic disable-next-line: duplicate-set-field
    parser.scan_record = function()
      assert.is_false(vim.wo.wrap)
      error("simulated scan failure")
    end
    local failure ---@type string?
    metrics:compute_buffer(function(err)
      assert.is_true(vim.wo.wrap)
      failure = err
    end)
    metrics:flush()
    metrics:dispose()
    assert.matches("simulated scan failure", tostring(failure))
  end)

  it("uses the CSV window's tab stops after switching windows during a scan", function()
    one_step_per_slice()
    vim.wo.wrap = true
    vim.bo[buf].tabstop = 4
    api.nvim_buf_set_lines(buf, 0, -1, false, { "# first", "# second", "a,\tX" })
    csvview.enable(buf, opts)
    assert.is_false(csvview.is_enabled(buf))
    local other = api.nvim_create_buf(false, true)
    local win = api.nvim_open_win(other, true, { relative = "editor", width = 30, height = 3, row = 0, col = 0 })
    vim.wo[win].wrap = true
    vim.bo[other].tabstop = 8
    local ok, err = pcall(function()
      assert(vim.wait(2000, function()
        return csvview.is_enabled(buf)
      end))
      local metrics = assert(views.get(buf)).metrics
      assert.equals(3, metrics:column_width(2))
      assert.equals(3, metrics:_segments(3)[1].display_width)
      assert.equals(win, api.nvim_get_current_win())
      assert.is_true(vim.wo[win].wrap)
    end)
    api.nvim_buf_delete(other, { force = true })
    assert(ok, err)
  end)

  it("measures a hidden CSV without changing the active window's wrap", function()
    one_step_per_slice()
    local line = string.rep("a", api.nvim_win_get_width(0) - 2) .. ",😀"
    api.nvim_buf_set_lines(buf, 0, -1, false, { "# first", "# second", line })
    csvview.enable(buf, opts)
    assert.is_false(csvview.is_enabled(buf))
    vim.cmd("enew")
    vim.wo.wrap = true
    assert(vim.wait(2000, function()
      return csvview.is_enabled(buf)
    end))
    local metrics = assert(views.get(buf)).metrics
    assert.equals(2, metrics:column_width(2))
    assert.equals(2, metrics:_segments(3)[1].display_width)
    assert.is_true(vim.wo.wrap)
    api.nvim_win_set_buf(0, buf)
    assert.is_false(vim.wo.wrap)
  end)

  for _, change in ipairs({ "insertion", "deletion" }) do
    it("restarts a pending scan after a missed " .. change .. " without losing callbacks", function()
      one_step_per_slice()
      api.nvim_buf_set_lines(buf, 0, -1, false, numbered_lines())
      -- No buffer attachment: simulate a splice that never reached Metrics:update.
      local metrics = Metrics:new(buf, opts, Parser.new(buf, opts.parser, '"', ","))
      local calls = 0
      local function done(err, flags)
        assert.is_nil(err)
        assert.same({ { s = 1, e = api.nvim_buf_line_count(buf) } }, flags.changed)
        calls = calls + 1
      end
      metrics:compute_buffer(done)
      local job = metrics._job
      api.nvim_buf_set_lines(buf, 9, 10, false, { "new,10" })
      metrics:update(9, 10, 10, done)
      assert.is_true(metrics:is_dirty())
      if change == "insertion" then
        api.nvim_buf_set_lines(buf, 2, 2, false, { 'id,"two', 'lines",new' })
      else
        api.nvim_buf_set_lines(buf, 2, -1, false, { "last,field" })
      end
      metrics:flush()
      assert.equals(job, metrics._job)
      assert.equals(2, calls)
      assert.is_false(metrics:is_dirty())
      local lines = api.nvim_buf_get_lines(buf, 0, -1, false)
      local fresh = Metrics:new(buf, opts, Parser.new(lines, opts.parser, '"', ","))
      fresh:compute_buffer()
      fresh:flush()
      assert.same(snapshot(fresh), snapshot(metrics))
      fresh:dispose()
      metrics:dispose()
    end)
  end

  it("ignores removed lines in standalone queries even when their segments are cached", function()
    api.nvim_buf_set_lines(buf, 0, -1, false, numbered_lines())
    local metrics = Metrics:new(buf, opts, Parser.new(buf, opts.parser, '"', ","))
    metrics:compute_buffer()
    metrics:flush()
    assert.equals(2, select(2, metrics:_segments(300)))
    api.nvim_buf_set_lines(buf, 2, -1, false, {})
    assert.equals(0, select(2, metrics:_segments(300)))
    assert.equals(0, select(2, metrics:_segments(299)))
    metrics:dispose()
  end)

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
    local version = view.metrics:layout_version()
    api.nvim_buf_set_lines(buf, 2, 3, false, {})
    compare(view, "delete the widest trailing cell")
    assert.equals(0, view.metrics:column_width(3))
    api.nvim_buf_set_lines(buf, 2, 3, false, { "a,y" })
    compare(view, "shorten the widest remaining first cell and drop the empty column")
    assert.equals(4, view.metrics:column_width(1))
    assert.is_nil(view.metrics:column_width(3))
    assert.is_true(view.metrics:layout_version() > version)
  end)

  it("reports one set of changed intervals to all pending callbacks", function()
    one_step_per_slice()
    api.nvim_buf_set_lines(buf, 0, -1, false, numbered_lines())
    local metrics = Metrics:new(buf, opts, Parser.new(buf, opts.parser, '"', ","))
    metrics:compute_buffer()
    metrics:flush()
    local flags ---@type CsvView.Metrics.UpdateFlags
    api.nvim_buf_set_lines(buf, 9, 12, false, { "row10,99", "row11,99", "row12,99" })
    metrics:update(9, 12, 12, function(err, result)
      assert.is_nil(err)
      assert.is_false(metrics:is_dirty())
      flags = result
      metrics:flush()
    end)
    api.nvim_buf_set_lines(buf, 199, 200, false, { "row200,999" })
    local second_flags ---@type CsvView.Metrics.UpdateFlags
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
    local metrics = Metrics:new(buf, opts, Parser.new(buf, opts.parser, '"', ","))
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
    assert.equals(4, metrics._store.nlines)
    assert.equals(6, metrics:column_width(1))
    metrics:dispose()
  end)

  it("keeps parser field bounds across the 16-bit offset limit", function()
    local line = ("x"):rep(65535) .. "|||7" .. ("|||"):rep(300)
    local parser = Parser.new({ line }, { max_lookahead = 3 }, '"', "|||")
    local metrics = Metrics:new(buf, opts, parser)
    metrics:compute_buffer()
    metrics:flush()
    local fields = snapshot(metrics).rows[1].fields
    assert.same({ 0, 65535, 65535, false }, fields[1])
    assert.same({ 65538, 65539, 1, true }, fields[2])
    assert.same({ #line, #line, 0, false }, fields[302])
    assert.equals(302, metrics:column_count())
    metrics:dispose()
  end)

  it("matches a fresh parse after batches of overlapping and disjoint splices", function()
    one_step_per_slice()
    local corpus = { 'a,"open', 'end",b', "# comment", '""', "one,two", "", 'a,"b","c' }
    local seed = 370819
    ---@param limit integer
    ---@return integer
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
        local last = math.min(first + random(5) - 1, count) --[[@as integer]]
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
    local job ---@type CsvView.Scheduler.Job
    local function run_one_step(task, options)
      options.budget_ns = 0
      job = run(task, options)
      return job
    end

    local lines = vim.split(("row,123\n"):rep(300), "\n", { trimempty = true })
    api.nvim_buf_set_lines(buf, 0, -1, false, lines)
    scheduler.run = run_one_step
    vim.wo.wrap = true
    csvview.enable(buf, opts)
    assert.is_false(csvview.is_enabled(buf))
    csvview.disable(buf)
    assert.is_true(vim.wo.wrap)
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
      return view.metrics._store.nlines > 0
    end)
    assert.equals(0, view.metrics._store.nlines)
  end)
end)
