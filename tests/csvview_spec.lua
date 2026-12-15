---@diagnostic disable: await-in-sync
local config = require("csvview.config")
local csvview = require("csvview")
local testutil = require("tests.testutil")

describe("csvview", function()
  describe("enable should align correctly even if it contains multibyte characters", function()
    config.setup()
    csvview.setup()
    local ns = vim.api.nvim_get_namespaces()["csv_extmark"]
    local cases = require("tests.cases.enable")
    for _, case in ipairs(cases) do
      it(case.name, function()
        -- create buffer and set lines
        local bufnr = vim.api.nvim_create_buf(false, true)
        local opts = config.get(case.opts)
        local lines = case.lines
        local expected = case.expected
        vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, lines)

        -- set buffer to current window
        local winid = vim.api.nvim_get_current_win()
        vim.api.nvim_win_set_buf(winid, bufnr)

        -- compute metrics
        local co = coroutine.running()
        csvview.enable(bufnr, opts)

        -- wait for the completion of the metrics computation
        testutil.yield_next_loop(co)

        -- check the result
        local actual = testutil.get_lines_with_extmarks(bufnr, ns)
        for i, line in ipairs(actual) do
          assert.are.same(expected[i], line)
        end
      end)
    end
  end)

  --- Run update tests for csvview.
  ---@param tests { describe: string, cases: CsvView.Tests.UpdateCase[] }[]
  local function run_update_tests(tests)
    describe("when updating the buffer", function()
      csvview.setup({ parser = { comments = { "#" } } })
      local ns = vim.api.nvim_get_namespaces()["csv_extmark"]

      for _, section in ipairs(tests) do
        describe(section.describe, function()
          for _, case in ipairs(section.cases) do
            it(case.name, function()
              -- create buffer and set lines
              local bufnr = vim.api.nvim_create_buf(false, true)
              local opts = config.get(case.opts)
              local lines = case.lines
              local expected = case.expected
              vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, lines)

              -- set buffer to current window
              local winid = vim.api.nvim_get_current_win()
              vim.api.nvim_win_set_buf(winid, bufnr)

              -- compute metrics
              local co = coroutine.running()
              csvview.enable(bufnr, opts)

              -- wait for the completion of the metrics computation
              testutil.yield_next_loop(co)

              -- change line
              for _, change in ipairs(case.changes) do
                if change.type == "modify" then
                  vim.api.nvim_buf_set_lines(bufnr, change.line - 1, change.line, false, { assert(change.after) })
                elseif change.type == "delete" then
                  vim.api.nvim_buf_set_lines(bufnr, change.line - 1, change.line, true, {})
                elseif change.type == "insert" then
                  vim.api.nvim_buf_set_lines(bufnr, change.line - 1, change.line - 1, false, { assert(change.after) })
                end
                testutil.yield_next_loop(co)
              end

              vim.cmd([[ redraw! ]])

              -- check the result
              local actual = testutil.get_lines_with_extmarks(bufnr, ns)
              -- for i, line in ipairs(actual) do
              --   print(line)
              -- end
              for i, line in ipairs(actual) do
                assert.are.same(expected[i], line)
              end
            end)
          end
        end)
      end
    end)
  end
  run_update_tests(require("tests.cases.buffer_update"))
  run_update_tests(require("tests.cases.buffer_update_multiline"))

  describe("enable on an attached buffer", function()
    config.setup()
    csvview.setup()

    --- Enable csvview on a fresh buffer and return it.
    ---@param opts CsvView.Options?
    ---@return integer bufnr
    local function enabled_buf(opts)
      local bufnr = vim.api.nvim_create_buf(false, true)
      vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, {
        "name,age,city",
        "John,25,New York",
        "Jane,30,Los Angeles",
      })
      vim.api.nvim_win_set_buf(vim.api.nvim_get_current_win(), bufnr)
      csvview.enable(bufnr, opts)
      vim.wait(50)
      return bufnr
    end

    it("rejects an empty prefix during setup without replacing the current settings", function()
      local previous = config.options
      assert.has_error(function()
        csvview.setup({ parser = { comments = { "#", "" } } })
      end, "csvview: parser.comments[2] must be a non-empty string")
      assert.equals(previous, config.options)
    end)

    it("allows an empty comment list and keeps the view on invalid reconfiguration", function()
      local bufnr = enabled_buf({ parser = { comments = {} } })
      local view = assert(require("csvview.view").get(bufnr))
      assert.same({}, view.opts.parser.comments)
      assert.has_error(function()
        csvview.enable(bufnr, { parser = { comments = { "" } } })
      end, "csvview: parser.comments[1] must be a non-empty string")
      assert.equals(view, require("csvview.view").get(bufnr))
      csvview.disable(bufnr)
    end)

    it("should apply view options to the attached view", function()
      local bufnr = enabled_buf({ view = { display_mode = "highlight" } })
      csvview.enable(bufnr, { view = { display_mode = "border" } })
      vim.wait(50)

      local view = require("csvview.view").get(bufnr)
      assert(view)
      assert.equals("border", view.opts.view.display_mode)
      assert.equals(2, vim.api.nvim_get_option_value("conceallevel", { win = 0, scope = "local" }))

      csvview.disable(bufnr)
    end)

    it("should re-parse when a parser option changes", function()
      local bufnr = enabled_buf({ parser = { delimiter = "," } })
      csvview.enable(bufnr, { parser = { delimiter = ";" } })
      vim.wait(50)

      assert.is_true(csvview.is_enabled(bufnr))
      assert.equals(";", vim.b[bufnr].csvview_info.delimiter.text)

      -- The whole line is one field with the new delimiter.
      local view = require("csvview.view").get(bufnr)
      assert(view)
      assert.equals(1, (select(2, view.metrics:line_info(1))))

      csvview.disable(bufnr)
    end)

    it("should keep the view when enabling again without options", function()
      local bufnr = enabled_buf()
      local view = require("csvview.view").get(bufnr)

      local notified = false
      local notify = vim.notify
      vim.notify = function() ---@diagnostic disable-line: duplicate-set-field
        notified = true
      end

      csvview.enable(bufnr)
      vim.wait(50)
      vim.notify = notify ---@diagnostic disable-line: duplicate-set-field

      assert.is_false(notified)
      assert.are.equal(view, require("csvview.view").get(bufnr))

      csvview.disable(bufnr)
    end)
  end)

  describe("file reload", function()
    local path ---@type string
    local buf ---@type integer

    after_each(function()
      if buf and vim.api.nvim_buf_is_valid(buf) then
        if csvview.is_enabled(buf) then
          csvview.disable(buf)
        end
        vim.api.nvim_buf_delete(buf, { force = true })
      end
      vim.fn.delete(path)
    end)

    it("realigns the existing view after an external file change and subsequent edits", function()
      path = vim.fn.tempname() .. ".csv"
      vim.fn.writefile({ "a,x", "short,y" }, path)
      -- Make the second write visible to :checktime even on coarse filesystem clocks.
      local earlier = os.time() - 10
      assert(vim.uv.fs_utime(path, earlier, earlier))
      vim.cmd("edit " .. vim.fn.fnameescape(path))
      buf = vim.api.nvim_get_current_buf()
      vim.bo[buf].autoread = true
      local ns = vim.api.nvim_get_namespaces()["csv_extmark"]
      csvview.enable(buf, {
        parser = { delimiter = "," },
        view = { display_mode = "highlight", spacing = 2, min_column_width = 5, header_lnum = false },
      })
      local function check_row(expected)
        assert(vim.wait(2000, function()
          vim.cmd("redraw!")
          return csvview.is_enabled(buf) and testutil.get_lines_with_extmarks(buf, ns)[1] == expected
        end))
      end
      check_row("a      ,x      ")
      local view = assert(require("csvview.view").get(buf))
      vim.fn.writefile({ "a,x", "short,y", "longername,z" }, path)
      vim.cmd("checktime " .. buf)
      check_row("a           ,x      ")
      assert.are.equal(view, require("csvview.view").get(buf))
      vim.api.nvim_buf_set_lines(buf, 2, 3, false, {})
      check_row("a      ,x      ")
    end)
  end)

  describe("multiple buffers enabled simultaneously", function()
    config.setup()
    csvview.setup()
    local ns = vim.api.nvim_get_namespaces()["csv_extmark"]
    local saved_ambiwidth ---@type "single"|"double"
    local saved_fillchars ---@type string
    local saved_listchars ---@type string
    local saved_cellwidths ---@type any[]
    local bufs ---@type integer[]
    local extra_wins ---@type integer[]

    before_each(function()
      saved_ambiwidth = vim.o.ambiwidth
      saved_fillchars = vim.o.fillchars
      saved_listchars = vim.o.listchars
      saved_cellwidths = vim.fn.getcellwidths()
      vim.fn.setcellwidths({})
      bufs = {}
      extra_wins = {}
    end)

    after_each(function()
      for _, b in ipairs(bufs) do
        if vim.api.nvim_buf_is_valid(b) then
          if csvview.is_enabled(b) then
            csvview.disable(b)
          end
          pcall(vim.api.nvim_buf_delete, b, { force = true })
        end
      end
      for _, w in ipairs(extra_wins) do
        if vim.api.nvim_win_is_valid(w) then
          pcall(vim.api.nvim_win_close, w, true)
        end
      end
      vim.o.ambiwidth = saved_ambiwidth
      vim.o.fillchars = saved_fillchars
      vim.o.listchars = saved_listchars
      vim.fn.setcellwidths(saved_cellwidths)
    end)

    it("uses the target buffer's filetype for delimiter lookup", function()
      local csv = vim.api.nvim_create_buf(false, true)
      local tsv = vim.api.nvim_create_buf(false, true)
      bufs = { csv, tsv }
      vim.api.nvim_win_set_buf(0, csv)
      vim.bo[csv].filetype = "csv"
      vim.bo[tsv].filetype = "tsv"
      vim.api.nvim_buf_set_lines(tsv, 0, -1, false, { "a\tb", "x\ty" })
      csvview.enable(tsv)
      assert.equals("\t", vim.b[tsv].csvview_info.delimiter.text)
      assert.is_false(vim.b[tsv].csvview_info.delimiter.auto_detected)
    end)

    it("renders both buffers accurately when enabled concurrently with different options", function()
      local buf1 = vim.api.nvim_create_buf(false, true)
      local buf2 = vim.api.nvim_create_buf(false, true)
      bufs = { buf1, buf2 }

      -- Build 5,000-row buffers so multi-block bulk parsing naturally runs for both.
      local lines1 = {
        "name,note,num",
        "日本語,a,1",
        'bob,"multi',
        'line",25',
      }
      for i = 5, 5000 do
        lines1[i] = string.format("r%d,x,%d", i, i)
      end

      local lines2 = {
        "id;label;val",
        "1;東京;ok",
        "2;ab;longval",
      }
      for i = 4, 5000 do
        lines2[i] = string.format("%d;c%d;v%d", i, i, i)
      end

      vim.api.nvim_buf_set_lines(buf1, 0, -1, false, lines1)
      vim.api.nvim_buf_set_lines(buf2, 0, -1, false, lines2)

      local win1 = vim.api.nvim_get_current_win()
      vim.api.nvim_win_set_buf(win1, buf1)
      vim.cmd("vsplit")
      local win2 = vim.api.nvim_get_current_win()
      extra_wins = { win2 }
      vim.api.nvim_win_set_buf(win2, buf2)

      -- Enable both buffers back-to-back without waiting in between.
      csvview.enable(buf1, {
        parser = { delimiter = "," },
        view = { display_mode = "highlight", spacing = 2, min_column_width = 5, header_lnum = false },
      })
      csvview.enable(buf2, {
        parser = { delimiter = ";" },
        view = { display_mode = "border", spacing = 2, min_column_width = 5, header_lnum = false },
      })

      assert.is_true(vim.wait(5000, function()
        return csvview.is_enabled(buf1) and csvview.is_enabled(buf2)
      end))
      vim.cmd("redraw!")

      -- Verify top visible rendered lines on both buffers.
      local actual1 = testutil.get_lines_with_extmarks(buf1, ns)
      -- buf1 widths: col1 max = 6 ("日本語"), col2 max = 6 ("\"multi"), col3 max = 5 (min_column_width)
      assert.are.same("name    ,note    ,num    ", actual1[1])
      assert.are.same("日本語  ,a       ,      1", actual1[2])
      assert.are.same('bob     ,"multi  ', actual1[3])
      assert.are.same('         line"   ,     25', actual1[4])

      local actual2 = testutil.get_lines_with_extmarks(buf2, ns)
      -- buf2 widths: col1 max = 5 (min=5, "5000"=4), col2 max = 5 (min=5, "c5000"=5), col3 max = 7 ("longval")
      assert.are.same("id     │label  │val      ", actual2[1])
      assert.are.same("      1│東京   │ok       ", actual2[2])
      assert.are.same("      2│ab     │longval  ", actual2[3])

      -- Disabling buf1 must not affect buf2's view or rendering.
      csvview.disable(buf1)
      assert.is_false(csvview.is_enabled(buf1))
      assert.is_true(csvview.is_enabled(buf2))
      vim.cmd("redraw!")
      local actual2_after = testutil.get_lines_with_extmarks(buf2, ns)
      assert.are.same("id     │label  │val      ", actual2_after[1])
      assert.are.same("      1│東京   │ok       ", actual2_after[2])
      assert.are.same("      2│ab     │longval  ", actual2_after[3])
    end)

    it("updates quoted TSV tab padding only in the buffer whose tabstop changed", function()
      local win = vim.api.nvim_get_current_win()
      for i = 1, 2 do
        if i == 2 then
          vim.cmd("vsplit")
          extra_wins[1] = vim.api.nvim_get_current_win()
        end
        local buf = vim.api.nvim_create_buf(false, true)
        bufs[i] = buf
        vim.api.nvim_win_set_buf(0, buf)
        vim.bo[buf].tabstop = 8
        vim.bo[buf].vartabstop = ""
        vim.api.nvim_buf_set_lines(buf, 0, -1, false, { '"a\tb"\tx', "a\ty" })
        csvview.enable(buf, {
          parser = { delimiter = "\t" },
          view = { display_mode = "border", spacing = 2, min_column_width = 5, header_lnum = false },
        })
      end
      assert(vim.wait(2000, function()
        return csvview.is_enabled(bufs[1]) and csvview.is_enabled(bufs[2])
      end))
      vim.api.nvim_set_current_win(win)
      vim.cmd("redraw!")
      local function second_row(buf)
        return testutil.get_lines_with_extmarks(buf, ns)[2]
      end
      assert.equals("a           │y      ", second_row(bufs[1]))
      vim.bo[bufs[1]].tabstop = 4
      vim.api.nvim_exec_autocmds("OptionSet", { pattern = "tabstop" })
      vim.cmd("redraw!")
      assert.equals("a       │y      ", second_row(bufs[1]))
      assert.equals("a           │y      ", second_row(bufs[2]))
    end)

    it("re-renders all enabled buffers when ambiwidth OptionSet fires", function()
      vim.o.fillchars = ""
      vim.o.listchars = ""
      vim.o.ambiwidth = "single"

      local buf1 = vim.api.nvim_create_buf(false, true)
      local buf2 = vim.api.nvim_create_buf(false, true)
      bufs = { buf1, buf2 }

      vim.api.nvim_buf_set_lines(buf1, 0, -1, false, {
        "sym,val",
        "ΩΩΩΩ,1",
        "abcdef,2",
      })
      vim.api.nvim_buf_set_lines(buf2, 0, -1, false, {
        "k,v",
        "①②③④,x",
        "abcdef,y",
      })

      local win1 = vim.api.nvim_get_current_win()
      vim.api.nvim_win_set_buf(win1, buf1)
      vim.cmd("vsplit")
      local win2 = vim.api.nvim_get_current_win()
      extra_wins = { win2 }
      vim.api.nvim_win_set_buf(win2, buf2)

      csvview.enable(buf1, {
        view = { display_mode = "highlight", spacing = 2, min_column_width = 5, header_lnum = false },
      })
      csvview.enable(buf2, {
        view = { display_mode = "border", spacing = 2, min_column_width = 5, header_lnum = false },
      })

      assert.is_true(vim.wait(2000, function()
        return csvview.is_enabled(buf1) and csvview.is_enabled(buf2)
      end))
      vim.cmd("redraw!")

      -- Under ambiwidth=single: "ΩΩΩΩ" and "①②③④" have width 4, so "abcdef" (width 6) sets col1 = 6.
      assert.are.same({
        "sym     ,val    ",
        "ΩΩΩΩ    ,      1",
        "abcdef  ,      2",
      }, testutil.get_lines_with_extmarks(buf1, ns))
      assert.are.same({
        "k       │v      ",
        "①②③④    │x      ",
        "abcdef  │y      ",
      }, testutil.get_lines_with_extmarks(buf2, ns))

      -- Switch to ambiwidth=double and trigger OptionSet (as interactive Neovim does after VimEnter).
      vim.o.ambiwidth = "double"
      vim.api.nvim_exec_autocmds("OptionSet", { pattern = "ambiwidth" })

      local views = require("csvview.view")
      assert.is_true(vim.wait(2000, function()
        local v1, v2 = views.get(buf1), views.get(buf2)
        return v1 ~= nil and v2 ~= nil and not v1:is_locked() and not v2:is_locked()
      end))
      vim.cmd("redraw!")

      -- Under ambiwidth=double: "ΩΩΩΩ" and "①②③④" have width 8, expanding col1 to 8 on BOTH buffers.
      assert.are.same({
        "sym       ,val    ",
        "ΩΩΩΩ  ,      1",
        "abcdef    ,      2",
      }, testutil.get_lines_with_extmarks(buf1, ns))
      assert.are.same({
        "k         │v      ",
        "①②③④  │x      ",
        "abcdef    │y      ",
      }, testutil.get_lines_with_extmarks(buf2, ns))
    end)
  end)
end)
