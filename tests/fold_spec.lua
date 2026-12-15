local api = vim.api
local csvview = require("csvview")
local ns = api.nvim_get_namespaces().csv_extmark

describe("csvview rendering with a closed fold", function()
  local buf ---@type integer
  local folded_win ---@type integer

  after_each(function()
    if api.nvim_win_is_valid(folded_win) then
      api.nvim_win_close(folded_win, true)
    end
    if api.nvim_buf_is_valid(buf) then
      api.nvim_buf_delete(buf, { force = true })
    end
  end)

  local function marks(first, last)
    return api.nvim_buf_get_extmarks(buf, ns, { first - 1, 0 }, { last - 1, -1 }, {})
  end

  it("renders visible spans of the window and renders hidden lines when opened", function()
    local current_win = api.nvim_get_current_win()
    vim.cmd("vsplit")
    folded_win = api.nvim_get_current_win()
    buf = api.nvim_create_buf(false, true)
    api.nvim_win_set_buf(folded_win, buf)
    local lines = {}
    for i = 1, 2100 do
      lines[i] = ("row%d,%d"):format(i, i)
    end
    api.nvim_buf_set_lines(buf, 0, -1, false, lines)
    vim.wo[folded_win].foldmethod = "manual"
    vim.wo[folded_win].foldenable = true
    vim.cmd("5,2000fold")
    api.nvim_win_set_cursor(folded_win, { 1, 0 })
    api.nvim_set_current_win(current_win)

    csvview.enable(buf, {
      parser = { delimiter = ",", quote_char = '"' },
      view = { header_lnum = false },
    })
    assert(vim.wait(2000, function()
      return csvview.is_enabled(buf)
    end))
    vim.cmd("redraw!")
    assert.is_true(#marks(1, 4) > 0)
    assert.same({}, marks(6, 2000))
    assert.is_true(#marks(2001, 2003) > 0)

    api.nvim_win_call(folded_win, function()
      vim.cmd("5foldopen")
    end)
    vim.cmd("redraw!")
    assert.is_true(#marks(6, 6) > 0)
  end)
end)
