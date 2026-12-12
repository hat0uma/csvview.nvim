local M = {}

local query = require("csvview.query")
local util = require("csvview.util")

--- Selects the current field.
--- @param bufnr integer?
--- @param opts? { include_delimiter?: boolean }
function M.field(bufnr, opts)
  bufnr = util.resolve_bufnr(bufnr)
  local view = require("csvview.view").get(bufnr)
  if not view then
    vim.notify("csvview: not enabled for this buffer.")
    return
  end

  opts = opts or {}

  -- Find the window in which this buffer is displayed
  local winid = util.buf_get_win(bufnr)
  if not winid then
    error("Could not find window for buffer " .. bufnr)
  end

  local metrics = view.metrics
  metrics:flush()
  local mode = vim.fn.mode()
  if mode == "v" or mode == "\22" then
    vim.cmd("normal! " .. mode)
  end

  local lnum, byte_col = unpack(vim.api.nvim_win_get_cursor(winid))
  local col, sr, sc, er, ec = query.field_at(metrics, lnum, byte_col)
  if not col or not sr then
    return
  end
  if opts.include_delimiter then
    local outer_sr, outer_sc, outer_er, outer_ec = query.field_outer_range(metrics, lnum, col)
    if not outer_sr then
      return
    end
    sr, sc, er, ec = outer_sr, outer_sc, outer_er, outer_ec
  end
  if sr == er and sc >= ec then
    return
  end

  -- Visual mode belongs to the active window. Temporarily switching with
  -- nvim_win_call would drop the selection when the callback returns.
  if winid ~= vim.api.nvim_get_current_win() then
    vim.api.nvim_set_current_win(winid)
  end
  vim.api.nvim_win_set_cursor(winid, { sr, sc })
  vim.cmd("normal! " .. (mode == "\22" and "\22" or "v"))
  vim.api.nvim_win_set_cursor(winid, { er, ec - 1 })
end

return M
