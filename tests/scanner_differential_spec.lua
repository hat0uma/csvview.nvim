local api = vim.api
local Metrics = require("csvview.metrics")
local Parser = require("csvview.parser")
local buf_reader = require("csvview.buf_reader")
local config = require("csvview.config")
local parallel = require("csvview.parser.parallel")
local snapshot_metrics = require("tests.metrics_snapshot")

describe("differential parser verification", function()
  local buf ---@type integer
  local saved_ambiwidth ---@type "single"|"double"
  local saved_fillchars ---@type string
  local saved_listchars ---@type string
  local saved_wrap ---@type boolean
  local saved_display ---@type string

  before_each(function()
    config.setup()
    saved_wrap = vim.wo.wrap
    saved_display = vim.o.display
    saved_ambiwidth = vim.o.ambiwidth
    saved_fillchars = vim.o.fillchars
    saved_listchars = vim.o.listchars
    buf = api.nvim_create_buf(false, true)
  end)

  after_each(function()
    vim.wo.wrap = saved_wrap
    vim.o.display = saved_display
    vim.o.ambiwidth = saved_ambiwidth
    vim.o.fillchars = saved_fillchars
    vim.o.listchars = saved_listchars
    if api.nvim_buf_is_valid(buf) then
      api.nvim_buf_delete(buf, { force = true })
    end
  end)

  local function scan_lines(lines, opts, quote, delim)
    local parser = Parser.new(lines, opts.parser, quote, delim)
    local metrics = Metrics:new(buf, opts, parser)
    metrics:compute_buffer()
    metrics:flush()
    local result = snapshot_metrics(metrics)
    metrics:dispose()
    return result
  end

  local function verify_all_engines(lines, raw_opts, label)
    local opts = config.get(raw_opts or {})
    local quote = opts.parser.quote_char
    local delim = (type(opts.parser.delimiter) == "string" and opts.parser.delimiter or ",") --[[@as string]]
    api.nvim_buf_set_lines(buf, 0, -1, false, lines)
    local expected = scan_lines(lines, opts, quote, delim)

    -- Main-thread only via config (`parser.workers = 0`)
    local opts_w0 = vim.deepcopy(opts)
    opts_w0.parser.workers = 0
    local p_lua = Parser.new(buf, opts_w0.parser, quote, delim)
    local m_lua = Metrics:new(buf, opts_w0, p_lua)
    m_lua:compute_buffer()
    m_lua:flush()
    assert.same(expected, snapshot_metrics(m_lua), label .. " (workers=0 main-thread)")
    m_lua:dispose()

    -- Pure LuaJIT parallel uv.new_thread engine (default auto workers, forced on all sizes)
    if parallel.available then
      local saved_min = parallel.min_lines
      parallel.min_lines = 1
      local p_par = Parser.new(buf, opts.parser, quote, delim)
      local m_par = Metrics:new(buf, opts, p_par)
      m_par:compute_buffer()
      m_par:flush()
      assert.same(expected, snapshot_metrics(m_par), label .. " (parallel auto workers)")
      m_par:dispose()

      -- Single worker thread via config (`parser.workers = 1`)
      local opts_w1 = vim.deepcopy(opts)
      opts_w1.parser.workers = 1
      local p_w1 = Parser.new(buf, opts_w1.parser, quote, delim)
      local m_w1 = Metrics:new(buf, opts_w1, p_w1)
      m_w1:compute_buffer()
      m_w1:flush()
      assert.same(expected, snapshot_metrics(m_w1), label .. " (workers=1)")
      m_w1:dispose()

      -- Pure LuaJIT parallel uv.new_thread engine (public nvim_buf_get_lines fallback)
      local saved_br = buf_reader.available
      buf_reader.available = false
      local p_pub = Parser.new(buf, opts.parser, quote, delim)
      local m_pub = Metrics:new(buf, opts, p_pub)
      m_pub:compute_buffer()
      m_pub:flush()
      buf_reader.available = saved_br
      parallel.min_lines = saved_min
      assert.same(expected, snapshot_metrics(m_pub), label .. " (parallel public API)")
      m_pub:dispose()
    end
    return expected
  end

  it("rereads public API chunks after a splice across the cache boundary", function()
    local lines = {} ---@type string[]
    for i = 1, 1002 do
      lines[i] = "a,b"
    end
    lines[1000], lines[1001] = 'a,"first', 'last",c'
    api.nvim_buf_set_lines(buf, 0, -1, false, lines)
    local opts = config.get({ parser = { delimiter = ",", workers = 0 } })
    local parser = Parser.new(buf, opts.parser, '"', ",")
    local metrics = Metrics:new(buf, opts, parser)
    local saved = buf_reader.available
    buf_reader.available = false
    local ok, err = pcall(function()
      metrics:compute_buffer()
      metrics:flush()
      assert.same(scan_lines(lines, opts, '"', ","), snapshot_metrics(metrics))
      api.nvim_buf_set_lines(buf, 999, 1001, false, { "changed,after,splice,4" })
      metrics:update(999, 1001, 1000)
      metrics:flush()
      local edited = api.nvim_buf_get_lines(buf, 0, -1, false)
      assert.same(scan_lines(edited, opts, '"', ","), snapshot_metrics(metrics))
    end)
    buf_reader.available = saved
    metrics:dispose()
    assert(ok, err)
  end)

  it("matches in-memory input on Unicode, tabs, controls, combining marks, and quotes", function()
    local lines = {
      "# header comment",
      "// second comment",
      'plain,123,-45.6e2,"quoted,comma","escaped""quote"',
      'ab"cd,ef"gh,"日本語",東京,∞,é',
      "emoji,😀,👨‍👩‍👧,⚠️,e\204\129,か\227\130\153",
      "tabs,\t,a\tb,ab\tc,\t123\t",
      "controls,DEL\127,SOH\1,NUL\0after,C1\194\133",
      "",
      ",,,",
      'open,"line1',
      "# not a comment inside multiline",
      "",
      'line4",tail',
      'unclosed,"a',
      "b",
      "c",
      "d",
      "e",
      "after_lookahead,99",
    }
    verify_all_engines(lines, {
      parser = {
        delimiter = ",",
        quote_char = '"',
        comments = { "#", "//" },
        comment_lines = 1,
        max_lookahead = 3,
      },
    }, "edge-case corpus")
  end)

  it("matches in-memory input with ambiwidth=double", function()
    vim.o.fillchars = ""
    vim.o.listchars = ""
    vim.o.ambiwidth = "double"
    local lines = {
      "col1,col2,col3",
      "─,①,日本語",
      "abc,def,123",
    }
    verify_all_engines(lines, { parser = { delimiter = "," } }, "ambiwidth=double")
  end)

  it("matches in-memory input with multi-byte and special delimiters", function()
    local lines = {
      "a|||b|||c",
      '"x|||y"|||123|||日本語',
      'open|||"m1',
      'm2"|||end',
    }
    verify_all_engines(lines, { parser = { delimiter = "|||", max_lookahead = 5 } }, "multi-char delim")

    local mb_lines = {
      "あ・い・う",
      '"え・お"・100・か',
    }
    verify_all_engines(mb_lines, { parser = { delimiter = "・" } }, "utf8 delim")

    local eq_lines = {
      'a"b"c',
      'd""e',
    }
    verify_all_engines(eq_lines, { parser = { delimiter = '"', quote_char = '"' } }, "delim == quote")
  end)

  it("matches in-memory input across multi-block pipelined threshold (> 4096 lines)", function()
    local lines = {} ---@type string[]
    -- 5000 lines exercises 5 Store blocks + native pipelined worker pool (> 4096 rows).
    for i = 1, 5000 do
      if i == 1 then
        lines[i] = "# comment line 1"
      elseif i == 1024 then
        -- Wide line (> 256 bytes, > 32 cols) crossing block 1 boundary -> triggers slow-row repair
        local wide = {}
        for c = 1, 40 do
          wide[c] = "col" .. c .. "_" .. string.rep("x", 8)
        end
        lines[i] = table.concat(wide, ",")
      elseif i == 2500 then
        -- Unseen Unicode (Hangul/Greek/combining) appearing deep in file after prewarm window
        lines[i] = "한글,Ελληνικά,e\204\129,\t123,plain"
      elseif i == 3500 then
        -- Empty line
        lines[i] = ""
      else
        lines[i] = string.format('"Q %d",日本語%d,,Long_%d,%d', i, i, i, i * 3)
      end
    end
    verify_all_engines(lines, {
      parser = { delimiter = ",", quote_char = '"', comments = { "#" }, max_lookahead = 10 },
    }, "5000-line multi-block pipeline")

    -- Now add a multiline record crossing a 1024-line block boundary (lines 1023..1026)
    lines[1023] = 'before,"cross_block_start'
    lines[1024] = "middle_line_1,with,commas"
    lines[1025] = ""
    lines[1026] = 'cross_block_end",after_col'
    verify_all_engines(lines, {
      parser = { delimiter = ",", quote_char = '"', comments = { "#" }, max_lookahead = 10 },
    }, "5000-line cross-block multiline seam")
  end)

  it("matches in-memory input on wide lines (>500B, >40 cols) and scattered multiline across blocks", function()
    local parts = {}
    for c = 1, 45 do
      parts[c] = string.format("col_%02d_value_123", c)
    end
    local wide_row = table.concat(parts, ",")
    local lines = {} ---@type string[]
    for i = 1, 5000 do
      lines[i] = wide_row
    end
    lines[100] = 'a,"ml_block0_start'
    lines[101] = 'ml_block0_end",b'
    lines[2048] = 'x,"ml_cross_block2_start'
    lines[2049] = "ml_middle,with,commas"
    lines[2050] = 'ml_cross_block2_end",y'
    lines[4095] = 'p,"ml_block4_start'
    lines[4096] = 'ml_block4_end",q'
    verify_all_engines(lines, {
      parser = { delimiter = ",", quote_char = '"', max_lookahead = 10 },
    }, "5000-line wide + scattered multiline")
  end)

  local function generate_fuzz_lines(seed, nlines, max_cols)
    local tokens = {
      "abc",
      "123",
      "12345",
      "-4.5e+2",
      "",
      '"a,b"',
      '"x""y"',
      '"open',
      'close"',
      "日本語",
      "a\tb",
      "e\204\129",
      "DEL\127",
      "ctrl\001\007",
      "😀",
      "👨‍👩‍👧‍👦",
      "#cmt",
    }
    local function rand(n)
      seed = (seed * 48271) % 2147483647
      return (seed % n) + 1
    end
    local lines = {} ---@type string[]
    for i = 1, nlines do
      local row = {}
      for c = 1, rand(max_cols + 1) - 1 do
        row[c] = tokens[rand(#tokens)]
      end
      lines[i] = table.concat(row, ",")
    end
    return lines
  end

  local function verify_fuzz(seed, nlines, max_cols, lookahead)
    vim.wo.wrap = false
    local lines = generate_fuzz_lines(seed, nlines, max_cols)
    local label = ("fuzz seed=%d lines=%d"):format(seed, nlines)
    local snapshot = verify_all_engines(lines, {
      parser = { delimiter = ",", quote_char = '"', comments = { "#" }, comment_lines = 2, max_lookahead = lookahead },
    }, label)

    -- Reuse only the field boundaries. Measure the original bytes independently
    -- so a width bug shared by all parser paths cannot pass the comparison.
    local columns = {}
    for lnum, row in ipairs(snapshot.rows) do
      for i, field in ipairs(row.fields) do
        local start, stop, actual = unpack(field, 1, 3)
        local text = lines[lnum]:sub(start + 1, stop)
        local expected = vim.fn.strdisplaywidth(text, start)
        local col = row.skipped + i
        if actual ~= expected then
          error(
            ("%s line=%d column=%d field=%q expected=%d actual=%d"):format(label, lnum, col, text, expected, actual)
          )
        end
        columns[col] = math.max(columns[col] or 0, expected)
      end
    end
    assert.same(columns, snapshot.columns, label)
  end

  it("matches Neovim display widths on seeded random fuzz inputs", function()
    verify_fuzz(918273, 200, 5, 4)
  end)

  it("handles mid-file inserts, splits, deletes, and coalescing across > 1024-line lazy blocks", function()
    local csvview = require("csvview")
    local views = require("csvview.view")
    local lines = {} ---@type string[]
    for i = 1, 2500 do
      lines[i] = string.format("row_%d,val_%d,%d", i, i, i * 2)
    end
    local opts = config.get({
      parser = { delimiter = ",", quote_char = '"', comments = { "#" }, max_lookahead = 5 },
      view = { header_lnum = false },
    })
    api.nvim_buf_set_lines(buf, 0, -1, false, lines)
    api.nvim_win_set_buf(0, buf)
    csvview.enable(buf, opts)
    assert(vim.wait(2000, function()
      return csvview.is_enabled(buf)
    end))
    local view = assert(views.get(buf))

    -- Insert lines in the middle of full block 1 (triggers split_lazy_block!)
    api.nvim_buf_set_lines(buf, 500, 500, false, { "inserted_very_wide_cell_1234567890,a,1", "# cmt" })
    view.metrics:flush()
    -- Delete across block boundary (triggers lazy remove + block coalescing!)
    api.nvim_buf_set_lines(buf, 1020, 1040, false, {})
    view.metrics:flush()
    -- Delete the wide inserted line (triggers holder stale rescan!)
    api.nvim_buf_set_lines(buf, 500, 501, false, {})
    view.metrics:flush()

    local current = api.nvim_buf_get_lines(buf, 0, -1, false)
    local expected = scan_lines(current, opts, '"', ",")
    assert.same(expected, snapshot_metrics(view.metrics), "multi-block lazy edits")
    csvview.disable(buf)
  end)

  it("reads unsigned UTF-8 bytes from buf_reader even if ml_get_buf was declared as signed char *", function()
    api.nvim_buf_set_lines(buf, 0, -1, false, { '1,検索結果,"## Summary / 概要' })
    local bptr = buf_reader.get_buf_ptr(buf)
    if bptr ~= nil then
      local p, n = buf_reader.get_line(bptr, 1)
      assert.is_true(n > 4)
      -- '検' is E6 A4 9C; must be unsigned 230, never signed -26
      assert.equals(0xE6, p[2])
      for i = 0, n - 1 do
        assert.is_true(p[i] >= 0 and p[i] <= 255)
      end
    end
  end)

  it("matches in-memory input on heavy multi-block multiline CSV with emoji, combining marks, and comments", function()
    local lines = { "id,title,desc,assignee,status" }
    for rec = 1, 350 do
      lines[#lines + 1] = string.format('%d,日本語タイトル%d,"## Summary / 概要', rec, rec)
      lines[#lines + 1] = 'Line 2 with escaped ""quotes"" and commas, a, b'
      lines[#lines + 1] = ""
      lines[#lines + 1] = "## Not a comment inside multiline quote"
      lines[#lines + 1] = "// Also not a comment"
      if rec % 5 == 0 then
        lines[#lines + 1] = "Unicode: café, cafe\204\129, 😀, 👨‍👩‍👧, ⚠️, ｶﾀｶﾅ"
      else
        lines[#lines + 1] = "Normal continuation line " .. rec
      end
      lines[#lines + 1] = 'Closing line",佐藤 / user' .. rec .. ",open"
    end
    -- Insert an actual comment outside quotes between records
    table.insert(lines, 1002, "# real comment line")
    verify_all_engines(lines, {
      parser = { delimiter = ",", quote_char = '"', comments = { "#", "//" }, max_lookahead = 20 },
    }, "heavy multi-block multiline + emoji + comments")
  end)

  it("recovers cleanly from max_lookahead truncation across a 1024-line block boundary", function()
    local lines = { "a,b,c" } ---@type string[]
    for i = 2, 2500 do
      lines[i] = string.format("r%d,v%d,%d", i, i, i)
    end
    -- Open quote at line 1020, close at line 1030, with max_lookahead=6 -> truncates at 1026 inside block 2!
    lines[1020] = 'x,"open_before_boundary'
    for i = 1021, 1029 do
      lines[i] = "cont_" .. i
    end
    lines[1030] = 'late_close",z'
    verify_all_engines(lines, {
      parser = { delimiter = ",", quote_char = '"', max_lookahead = 6 },
    }, "cross-block max_lookahead truncation")
  end)

  it("matches in-memory input on a multiline record spanning 3+ blocks", function()
    local lines = { "c1,c2,c3" } ---@type string[]
    for i = 2, 4500 do
      lines[i] = string.format("r%d,v%d,%d", i, i, i)
    end
    -- Open in block 1 (line 1020), span completely across blocks 2 and 3, close in block 4 (line 3200).
    lines[1020] = 'start,"long_multiline'
    for i = 1021, 3199 do
      if i % 100 == 0 then
        lines[i] = "# looks like comment inside multiline " .. i
      elseif i % 50 == 0 then
        lines[i] = ""
      else
        lines[i] = string.format("body_%d,with,commas,日本語%d", i, i)
      end
    end
    lines[3200] = 'end_multiline",tail_col'
    verify_all_engines(lines, {
      parser = { delimiter = ",", quote_char = '"', comments = { "#" }, max_lookahead = 2500 },
    }, "3+ block spanning multiline")
  end)

  it("matches in-memory input under consecutive boundary prediction misses across many blocks", function()
    -- 10 blocks (10,240 lines): keep a multiline quote open across nearly every block boundary
    -- with continuation lines that resemble normal 3-column CSV rows so the predictor guesses the wrong quote state.
    local lines = { "a,b,c" } ---@type string[]
    for i = 2, 10240 do
      lines[i] = string.format("x%d,y%d,z%d", i, i, i)
    end
    for blk = 1, 9 do
      local seam = blk * 1024
      lines[seam - 1] = 'before,"open_across_seam_' .. blk
      -- Continuation lines right after the block boundary look like clean 3-column rows.
      for off = 0, 12 do
        lines[seam + off] = string.format("fake_col1_%d,fake_col2_%d,fake_col3_%d", blk, off, off)
      end
      lines[seam + 13] = "close_after_seam_" .. blk .. '",after'
    end
    verify_all_engines(lines, {
      parser = { delimiter = ",", quote_char = '"', max_lookahead = 30 },
    }, "consecutive boundary prediction misses")
  end)

  it("matches buffer display widths for embedded NUL with and without uhex", function()
    local lines = { "abc\0def", "\0", "a\0\0b", "a\0\tbc", "東京\0😀" }
    for _, display in ipairs({ "lastline", "lastline,uhex" }) do
      vim.o.display = display
      local snapshot = verify_all_engines(lines, { parser = { delimiter = "," } }, display)
      local widest = 0 ---@type integer
      api.nvim_buf_call(buf, function()
        for i, row in ipairs(snapshot.rows) do
          local cells = vim.fn.virtcol({ i, "$" }) - 1
          assert.equals(cells, row.fields[1][3])
          widest = math.max(widest, cells) --[[@as integer]]
        end
      end)
      assert.equals(widest, snapshot.columns[1])
    end
  end)

  it("matches in-memory input when force_repair (embedded NUL) mixes with cross-block multiline", function()
    local lines = { "a,b,c" } ---@type string[]
    for i = 2, 3500 do
      lines[i] = string.format("row%d,val%d,%d", i, i, i)
    end
    -- Block 1 -> Block 2 multiline seam
    lines[1023] = 'p,"seam_1_2_open'
    lines[1024] = "seam_1_2_mid,with,commas"
    -- Embedded NUL inside block 2 forces `force_repair[1] = true` on the public API path
    lines[1500] = "has\0nul,mid,end"
    lines[1026] = 'seam_1_2_close",q'
    -- Multiline seam starting in the force_repair block 2 and closing in block 3
    lines[2047] = 'u,"seam_2_3_open'
    lines[2048] = "seam_2_3_mid"
    lines[2050] = 'seam_2_3_close",v'
    verify_all_engines(lines, {
      parser = { delimiter = ",", quote_char = '"', max_lookahead = 20 },
    }, "force_repair mixed with multiline")
  end)

  it("matches in-memory input when an unclosed quote crosses a block boundary to EOF", function()
    local lines = { "a,b,c" } ---@type string[]
    for i = 2, 2100 do
      lines[i] = string.format("r%d,v%d,%d", i, i, i)
    end
    lines[2045] = 'open_to_eof,"unterminated'
    for i = 2046, 2100 do
      lines[i] = "eof_cont_" .. i .. ",extra"
    end
    verify_all_engines(lines, {
      parser = { delimiter = ",", quote_char = '"', max_lookahead = 200 },
    }, "unclosed quote crossing block to EOF")
  end)

  it("matches in-memory input across parallel slice boundaries with cross-slice multiline records", function()
    local Store = require("csvview.store")
    local saved_slice = Metrics._parallel_slice_lines
    Metrics._parallel_slice_lines = Store.CAP * 2 -- 2048 lines per slice -> 3 slices for 5000 lines
    local ok, err = pcall(function()
      local lines = { "c1,c2,c3" } ---@type string[]
      for i = 2, 5000 do
        lines[i] = string.format("r%d,日本語%d,%d", i, i, i)
      end
      -- Cross slice 1 -> slice 2 boundary (2048 -> 2049)
      lines[2047] = 's1,"cross_slice_1_2'
      lines[2048] = "slice_1_last_line"
      lines[2049] = "slice_2_first_line,with,comma"
      lines[2050] = 'close_slice_1_2",ok'
      -- Cross slice 2 -> slice 3 boundary (4096 -> 4097)
      lines[4096] = 's2,"cross_slice_2_3'
      lines[4097] = 'close_slice_2_3",ok'
      verify_all_engines(lines, {
        parser = { delimiter = ",", quote_char = '"', max_lookahead = 20 },
      }, "cross-slice multiline boundaries")
    end)
    Metrics._parallel_slice_lines = saved_slice
    assert(ok, err)
  end)

  it("matches Neovim display widths on multi-block fuzz inputs across multiple seeds", function()
    for _, seed in ipairs({ 104729, 551783, 991231 }) do
      verify_fuzz(seed, 3500, 6, 12)
    end
  end)

  local function check_field_width(field, quote, delimiter)
    api.nvim_win_set_buf(0, buf)
    vim.bo[buf].tabstop = 8
    local expected = vim.fn.strdisplaywidth(field)
    api.nvim_buf_set_lines(buf, 0, -1, false, vim.fn["repeat"]({ field .. delimiter .. "x" }, 8192))
    for _, workers in ipairs({ 0, 2 }) do
      local opts = config.get({ parser = { delimiter = delimiter, quote_char = quote, workers = workers } })
      local metrics = Metrics:new(buf, opts, Parser.new(buf, opts.parser, quote, delimiter))
      metrics:compute_buffer()
      metrics:flush()
      local width = metrics:column_width(1)
      local segment = metrics:_segments(1)[0].display_width
      metrics:dispose()
      assert.equals(expected, width)
      assert.equals(expected, segment)
    end
  end

  it("measures quoted TSV tabs using display cells in both scanners", function()
    check_field_width('"a\tb"', '"', "\t")
  end)

  it("measures control-byte quotes and escaped quotes in both scanners", function()
    for _, quote in ipairs({ "\t", "\1", "\127" }) do
      check_field_width(quote .. "a" .. quote, quote, ",")
      check_field_width(quote .. "a" .. quote .. quote .. ",b" .. quote, quote, ",")
    end
  end)

  local function enable_pending()
    local csvview = require("csvview")
    local scheduler = require("csvview.scheduler")
    -- Force a yield after the first row independently of machine speed.
    local run = scheduler.run
    scheduler.run = function(task, opts)
      opts.budget_ns = 1
      return run(task, opts)
    end
    local ok, err = pcall(csvview.enable, buf, { parser = { delimiter = ",", workers = 0, async_chunksize = 1 } })
    scheduler.run = run
    assert(ok, err)
    assert.is_false(csvview.is_enabled(buf))
  end

  it("remeasures tabs during attach and after local tab option changes", function()
    local csvview = require("csvview")
    local views = require("csvview.view")
    api.nvim_win_set_buf(0, buf)
    vim.bo[buf].tabstop = 8
    vim.bo[buf].vartabstop = ""
    local field = '"a\tb"'
    local lines = vim.fn["repeat"]({ "a,x" }, 128)
    lines[1] = field .. ",x"
    api.nvim_buf_set_lines(buf, 0, -1, false, lines)
    enable_pending()
    vim.bo[buf].tabstop = 4
    api.nvim_exec_autocmds("OptionSet", { pattern = "tabstop" })
    assert(vim.wait(2000, function()
      return csvview.is_enabled(buf)
    end))
    local metrics = assert(views.get(buf)).metrics
    local function check_width()
      metrics:flush()
      local expected = vim.fn.strdisplaywidth(field)
      assert.equals(expected, metrics:column_width(1))
      assert.equals(expected, metrics:_segments(1)[0].display_width)
    end
    check_width()
    vim.bo[buf].vartabstop = "12"
    api.nvim_exec_autocmds("OptionSet", { pattern = "vartabstop" })
    check_width()
    csvview.disable(buf)
  end)

  it("recomputes earlier rows when ambiwidth changes during initial attach", function()
    local csvview = require("csvview")
    vim.o.fillchars = ""
    vim.o.listchars = ""
    vim.o.ambiwidth = "single"
    api.nvim_win_set_buf(0, buf)
    local lines = vim.fn["repeat"]({ "a,x" }, 128)
    lines[1] = "ΩΩΩ,x"
    api.nvim_buf_set_lines(buf, 0, -1, false, lines)
    enable_pending()
    vim.o.ambiwidth = "double"
    api.nvim_exec_autocmds("OptionSet", { pattern = "ambiwidth" })
    assert(vim.wait(2000, function()
      return csvview.is_enabled(buf)
    end))
    local view = assert(require("csvview.view").get(buf))
    local width = view.metrics:column_width(1)
    csvview.disable(buf)
    assert.equals(vim.fn.strdisplaywidth("ΩΩΩ"), width)
  end)

  it("invalidates segment cache and recomputes active view on ambiwidth OptionSet", function()
    local csvview = require("csvview")
    local views = require("csvview.view")
    vim.o.fillchars = ""
    vim.o.listchars = ""
    vim.o.ambiwidth = "single"
    api.nvim_buf_set_lines(buf, 0, -1, false, {
      "sym,val",
      "ΩΩΩ,123",
    })
    api.nvim_win_set_buf(0, buf)
    local opts = config.get({
      parser = { delimiter = ",", quote_char = '"' },
      view = { header_lnum = false },
    })
    csvview.enable(buf, opts)
    assert(vim.wait(2000, function()
      return csvview.is_enabled(buf)
    end))
    local view = assert(views.get(buf))
    local w_single = view.metrics:_segments(2)[0].display_width
    assert.equals(3, w_single)
    assert.equals(3, view.metrics:column_width(1))

    -- Changing ambiwidth without OptionSet must still invalidate the segment cache on demand.
    vim.o.ambiwidth = "double"
    local w_double = view.metrics:_segments(2)[0].display_width
    assert.equals(6, w_double)

    -- Firing OptionSet (normal interactive Neovim behavior after VimEnter) recomputes Store column widths.
    api.nvim_exec_autocmds("OptionSet", { pattern = "ambiwidth" })
    view.metrics:flush()
    assert.equals(6, view.metrics:column_width(1))

    csvview.disable(buf)
  end)

  it("does not start parallel scanning for the tail of a small buffer", function()
    local lines = {} ---@type string[]
    for i = 1, 1500 do
      lines[i] = "a,b,c"
    end
    api.nvim_buf_set_lines(buf, 0, -1, false, lines)
    local opts = config.get({ parser = { delimiter = "," } })
    local metrics = Metrics:new(buf, opts, Parser.new(buf, opts.parser, '"', ","))
    local saved = parallel.scan_range
    local attempts = 0
    ---@diagnostic disable-next-line: duplicate-set-field
    parallel.scan_range = function()
      attempts = attempts + 1
      return nil
    end
    local ok, err = pcall(function()
      metrics:compute_buffer()
      metrics:flush()
    end)
    parallel.scan_range = saved
    metrics:dispose()
    assert(ok, err)
    assert.equals(0, attempts)
  end)

  it("learns unseen BMP widths before submitting the whole range", function()
    if not parallel.available then
      return
    end
    local cap = require("csvview.store").CAP
    local lines = {} ---@type string[]
    for i = 1, cap * 5 do
      lines[i] = i <= cap and "a,b" or "abc,京都"
    end
    api.nvim_buf_set_lines(buf, 0, -1, false, lines)
    local opts = config.get({ parser = { delimiter = ",", workers = 1 } })
    local metrics = Metrics:new(buf, opts, Parser.new(buf, opts.parser, '"', ","))
    require("csvview.width").reset()
    metrics._store:reset(#lines)
    metrics._queue = { { s = 1, e = #lines } }
    metrics._bulk = true
    assert.is_false(metrics:step(50, math.huge))
    assert.equals(2 * cap + 1, metrics._queue[1].s)
    assert.is_true(metrics:step(50, math.huge))
    metrics:finish()
    assert.equals(4, metrics:column_width(2))
    metrics:dispose()
  end)

  it("yields early on tight budget_ns during parallel scan and still matches in-memory input", function()
    if not parallel.available then
      return
    end
    local lines = { "c1,c2,c3" } ---@type string[]
    for i = 2, 5000 do
      lines[i] = string.format("row_%d,日本語_%d,%d", i, i, i * 2)
    end
    -- Include a cross-block multiline seam so early-budget yielding exercises boundary handoff too.
    lines[1024] = 'a,"open_at_block1_end'
    lines[1025] = 'close_in_block2",99'

    api.nvim_buf_set_lines(buf, 0, -1, false, lines)
    local opts = config.get({ parser = { delimiter = ",", quote_char = '"', max_lookahead = 10 } })
    local parser = Parser.new(buf, opts.parser, '"', ",")
    local metrics = Metrics:new(buf, opts, parser)
    metrics._store:reset(#lines)
    metrics._queue = { { s = 1, e = #lines } }
    metrics._bulk = true

    -- Step repeatedly with a 1 ns budget: first step must yield before scanning all 5000 lines.
    local first_done = metrics:step(50, 1)
    assert.is_false(first_done)
    assert.is_true(metrics._queue[1].s > 1 and metrics._queue[1].s <= #lines)

    local steps = 1
    while not metrics:step(50, 1) do
      steps = steps + 1
      assert.is_true(steps < 200, "parallel budgeted scan did not make progress")
    end
    metrics:finish()

    local expected = scan_lines(lines, opts, '"', ",")
    assert.same(expected, snapshot_metrics(metrics))
    metrics:dispose()
  end)
end)
