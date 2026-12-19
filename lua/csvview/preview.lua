--- Floating preview of the raw text of the field under the cursor.
local M = {}

local api = vim.api
local query = require("csvview.query")
local util = require("csvview.util")
local win_overlay = require("csvview.win_overlay")

local MAX_WIDTH = 80
local MAX_HEIGHT = 20
-- Above the sticky header and columns overlays.
local ZINDEX = 60

local group = api.nvim_create_augroup("csvview.preview", {})

---@class CsvView.Preview
---@field winid integer preview window
---@field bufnr integer preview buffer
---@field source_bufnr integer
---@field source_winid integer
---@field autocmds integer[]

--- Open previews keyed by the window they were opened from.
---@type table<integer, CsvView.Preview>
local previews = {}

---@param source_winid integer
local function close(source_winid)
  local preview = previews[source_winid]
  if not preview then
    return
  end
  previews[source_winid] = nil
  for _, id in ipairs(preview.autocmds) do
    pcall(api.nvim_del_autocmd, id)
  end
  if api.nvim_win_is_valid(preview.winid) then
    pcall(api.nvim_win_close, preview.winid, true)
  end
end

--- Text of the header field in column `col`, or nil when there is no header to show.
---@param view CsvView.View
---@param col integer
---@param record_first integer
---@return string?
local function header_name(view, col, record_first)
  local header_lnum = view.header_lnum
  if not header_lnum or header_lnum == record_first then
    return nil
  end
  local sr, sc, er, ec = query.field_range(view.metrics, header_lnum, col)
  if not sr then
    return nil
  end
  local text = table.concat(api.nvim_buf_get_text(view.bufnr, sr - 1, sc, er - 1, ec, {}), " ")
  return text ~= "" and text or nil
end

---@param lines string[]
---@param title string
---@return integer width
---@return integer height
local function float_size(lines, title)
  local max_width = math.max(1, math.min(MAX_WIDTH, vim.o.columns - 4))
  local width = api.nvim_strwidth(title)
  for _, line in ipairs(lines) do
    width = math.max(width, vim.fn.strdisplaywidth(line))
  end
  width = math.max(1, math.min(width, max_width))

  local height = 0
  for _, line in ipairs(lines) do
    height = height + math.max(1, math.ceil(vim.fn.strdisplaywidth(line) / width))
  end
  height = math.max(1, math.min(height, MAX_HEIGHT, vim.o.lines - 4))
  return width, height
end

--- Show the raw text of the field under the cursor in a floating window.
--- When the preview is already open, move the cursor into it instead.
---@param bufnr integer?
function M.field(bufnr)
  bufnr = util.resolve_bufnr(bufnr)
  local view = require("csvview.view").get(bufnr)
  if not view then
    vim.notify("csvview: not enabled for this buffer.")
    return
  end

  local source_winid = api.nvim_get_current_win()
  if api.nvim_win_get_buf(source_winid) ~= bufnr then
    source_winid = util.buf_get_win(bufnr) or source_winid
  end
  local existing = previews[source_winid]
  if existing and api.nvim_win_is_valid(existing.winid) then
    api.nvim_set_current_win(existing.winid)
    return
  end
  close(source_winid)

  local metrics = view.metrics
  metrics:flush()
  local lnum, byte_col = unpack(api.nvim_win_get_cursor(source_winid))
  local col, sr, sc, er, ec = query.field_at(metrics, lnum, byte_col)
  if not col or not sr then
    return
  end

  local lines = api.nvim_buf_get_text(bufnr, sr - 1, sc, er - 1, ec, {})
  local title = header_name(view, col, sr) or ("Column " .. col)
  title = " " .. title .. " "
  local width, height = float_size(lines, title)

  local preview_bufnr = api.nvim_create_buf(false, true)
  api.nvim_buf_set_lines(preview_bufnr, 0, -1, false, lines)
  vim.bo[preview_bufnr].bufhidden = "wipe"
  vim.bo[preview_bufnr].modifiable = false

  ---@type vim.api.keyset.win_config
  local config = {
    relative = "win",
    win = source_winid,
    -- Anchor to the field start so the preview lines up with the cell.
    bufpos = { lnum - 1, sr == lnum and sc or byte_col },
    row = 1,
    col = 0,
    width = width,
    height = height,
    style = "minimal",
    focusable = true,
    zindex = ZINDEX,
    title = title,
    title_pos = "left",
  }
  -- The title needs a border; follow 'winborder' (Neovim 0.11+) when it draws one.
  local border = win_overlay.default_border()
  config.border = border == "none" and "rounded" or border
  local winid = api.nvim_win_call(source_winid, function()
    return api.nvim_open_win(preview_bufnr, false, config)
  end)
  vim.wo[winid].wrap = true
  vim.wo[winid].conceallevel = 0

  local autocmds = {}
  previews[source_winid] = {
    winid = winid,
    bufnr = preview_bufnr,
    source_bufnr = bufnr,
    source_winid = source_winid,
    autocmds = autocmds,
  }

  vim.keymap.set("n", "q", function()
    close(source_winid)
  end, { buffer = preview_bufnr, nowait = true, desc = "[csvview] Close the field preview" })

  autocmds[#autocmds + 1] = api.nvim_create_autocmd({ "CursorMoved", "CursorMovedI", "InsertEnter", "BufHidden" }, {
    group = group,
    buffer = bufnr,
    callback = function()
      close(source_winid)
    end,
  })
  -- Close when another buffer is entered, but not when the cursor moves into the preview.
  autocmds[#autocmds + 1] = api.nvim_create_autocmd("BufEnter", {
    group = group,
    callback = function(args)
      if args.buf ~= bufnr and args.buf ~= preview_bufnr then
        close(source_winid)
      end
    end,
  })
  autocmds[#autocmds + 1] = api.nvim_create_autocmd("WinClosed", {
    group = group,
    pattern = { tostring(winid), tostring(source_winid) },
    callback = function()
      vim.schedule(function()
        close(source_winid)
      end)
    end,
  })
end

--- Close the preview opened from `winid`, or the preview `winid` itself (the current window by default).
---@param winid integer?
function M.close(winid)
  winid = winid or api.nvim_get_current_win()
  for source_winid, preview in pairs(previews) do
    if source_winid == winid or preview.winid == winid then
      close(source_winid)
      return
    end
  end
end

return M
