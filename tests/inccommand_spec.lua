describe("inccommand", function()
  local chan ---@type integer

  local function eval(code)
    return vim.rpcrequest(chan, "nvim_exec_lua", code, {})
  end

  before_each(function()
    -- Use real typed input with an attached UI so Neovim runs the substitute preview.
    chan = vim.fn.jobstart({ vim.v.progpath, "--clean", "--embed" }, { rpc = true })
    vim.rpcrequest(chan, "nvim_ui_attach", 80, 24, { rgb = true })
    assert(vim.wait(5000, function()
      return eval("return vim.v.vim_did_enter == 1")
    end))
    eval([[
      vim.opt.runtimepath:prepend(vim.fn.getcwd())
      vim.o.inccommand = "nosplit"
      vim.api.nvim_buf_set_lines(0, 0, -1, false, { "a,b", "row,123", "c,d" })
      local csvview = require("csvview")
      csvview.setup()
      csvview.enable(0, { parser = { delimiter = ",", quote_char = '"' }, view = { header_lnum = false } })
    ]])
  end)

  after_each(function()
    vim.fn.jobstop(chan)
  end)

  local function wait_for_view(mode, locked)
    assert(vim.wait(3000, function()
      local state = eval([[
        local view = require("csvview.view").get(vim.api.nvim_get_current_buf())
        if view and not view.metrics:is_dirty() then
          return { vim.fn.mode(), view:is_locked() }
        end
      ]])
      return vim.deep_equal(state, { mode, locked })
    end))
  end

  for _, case in ipairs({
    { action = "cancel", key = "<Esc>", lines = { "a,b", "row,123", "c,d" }, width = 3 },
    { action = "accept", key = "<CR>", lines = { "a,b", "x", "y,123", "c,d" }, width = 1 },
  }) do
    it("keeps preview rows out of metrics and unlocks on " .. case.action, function()
      wait_for_view("n", false)
      local count = [[return #vim.api.nvim_get_autocmds({ event = "CmdlineLeave" })]]
      local before = eval(count)
      vim.rpcrequest(chan, "nvim_input", [[:%s/row/x]])
      wait_for_view("c", true)
      vim.rpcrequest(chan, "nvim_input", [[\ry/]])
      assert(vim.wait(3000, function()
        return eval("return vim.fn.getcmdline()") == [[%s/row/x\ry/]]
      end))
      assert.equals(before + 1, eval(count))
      local metrics = [[
        local m = require("csvview.view").get(vim.api.nvim_get_current_buf()).metrics
        return { m:row_count_logical(), m:column_width(1) }
      ]]
      assert.same({ 3, 3 }, eval(metrics))
      vim.rpcrequest(chan, "nvim_input", case.key)
      wait_for_view("n", false)
      assert.equals(before, eval(count))
      assert.same(case.lines, eval("return vim.api.nvim_buf_get_lines(0, 0, -1, false)"))
      assert.same({ #case.lines, case.width }, eval(metrics))
      assert.equals("", eval("return vim.v.errmsg"))
    end)
  end
end)
