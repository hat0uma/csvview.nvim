local M = {}

local motion = require("csvview.motion")
local util = require("csvview.util")

---@param bufnr? integer
---@param cursor_required boolean
---@return integer? winid nil when csvview is not enabled
---@return integer bufnr
---@return CsvView.Metrics metrics
local function resolve(bufnr, cursor_required)
  bufnr = util.resolve_bufnr(bufnr)
  local view = require("csvview.view").get(bufnr)
  if not view then
    if cursor_required then
      error("CsvView is not enabled for this buffer.")
    end
    vim.notify("csvview: not enabled for this buffer.")
    ---@diagnostic disable-next-line: missing-return-value
    return nil
  end

  local winid = util.buf_get_win(bufnr)
  if not winid then
    if cursor_required then
      error("Could not find window for buffer " .. bufnr)
    end
    error("Window not found for buffer " .. bufnr)
  end

  view.metrics:flush()
  return winid, bufnr, view.metrics
end

---
--- @alias CsvView.JumpMode "relative" | "absolute"
--- @alias CsvView.JumpAnchor "start" | "end"

--- @class CsvView.JumpOpts
---
--- Coordinates for jumping, specified as {row, col}.
--- - If `mode` is `"relative"`, `pos` represents offsets from the current position (can be negative).
--- - If `mode` is `"absolute"`, `pos` is 1-based coordinates {row, col}.
---
--- (default: `{0, 1}` (which moves to the next column)).
--- @field pos? integer[]
---
--- Determines how `pos` is interpreted.
--- - `"relative"`: interprets `pos` as offsets from the current position.
--- - `"absolute"`: interprets `pos` as absolute row and column numbers (1-based).
---
--- (default: `"relative"`).
--- @field mode? CsvView.JumpMode
---
--- Determines where the cursor will be placed within the target field.
--- - `"start"`: places the cursor at the beginning of the field.
--- - `"end"`: places the cursor at the end of the field.
---
--- (default: `"start"`).
--- @field anchor? CsvView.JumpAnchor
---
--- If `true`, wraps around columns when moving beyond the last column
--- (or before the first column if using negative offsets).
--- Valid only when `mode` is `"relative"`.
---
--- (default: `true`).
---
--- For example with a CSV like(* indicates the cursor position):
---
--- 1: A1,B1,C1*
--- 2: A2,B2,C2
--- 3: A3,B3,C3
--- ```lua
--- jump(0, { pos = {0, 1}, col_wrap = true }) -- jump to A2
--- jump(0, { pos = {0, 1}, col_wrap = false }) -- no jump
--- ```
--- @field col_wrap? boolean

--- Moves the cursor to a field according to the specified options.
---
--- ### Basic Usage Examples
--- ```lua
--- -- 1) Simply move to the next column (relative)
--- jump()
---
--- -- 2) Move 2 rows down, 1 column left
--- jump(0, { pos = {2, -1} })
---
--- -- 3) Jump to (row=10, col=3) absolutely
--- jump(0, { pos = {10, 3}, mode = "absolute" })
--- ```
---@param bufnr? integer
---@param opts? CsvView.JumpOpts
function M.field(bufnr, opts)
  -- Set default options
  ---@type CsvView.JumpOpts
  opts = vim.tbl_extend("force", {
    pos = { 0, 1 },
    mode = "relative",
    anchor = "start",
    col_wrap = true,
  }, opts or {})

  -- Check validity of options
  assert(opts.mode == "relative" or opts.mode == "absolute", "Mode must be 'relative' or 'absolute'")
  assert(opts.anchor == "start" or opts.anchor == "end", "Mode must be 'start' or 'end'")
  assert(type(opts.pos) == "table", "Position must be a table of two integers")
  assert(type(opts.pos[1]) == "number", "Position[1] must be a number")
  assert(type(opts.pos[2]) == "number", "Position[2] must be a number")
  assert(type(opts.col_wrap) == "boolean", "col_wrap must be a boolean")

  local winid, target_buf, metrics = resolve(bufnr, false)
  if not winid then
    return
  end

  local row_idx, col_idx = opts.pos[1], opts.pos[2]
  if opts.mode == "relative" then
    local lnum, byte_col = unpack(vim.api.nvim_win_get_cursor(winid))
    local cursor = motion.cursor_info(metrics, target_buf, lnum, byte_col)
    row_idx, col_idx = motion.move(metrics, cursor.pos[1], cursor.pos[2] or 1, row_idx, col_idx, opts.col_wrap)
  end

  local lnum, byte_col = motion.anchor(metrics, row_idx, col_idx, opts.anchor, opts)
  if not lnum then
    error("Invalid lnum or row_idx: lnum=nil, row_idx=nil")
  end
  vim.api.nvim_win_set_cursor(winid, { lnum, byte_col })
end

---@param bufnr? integer
---@param move fun(metrics: CsvView.Metrics, bufnr: integer, lnum: integer, byte_col: integer): integer?, integer?
---@param cursor_required boolean
local function jump_with(bufnr, move, cursor_required)
  local winid, target_buf, metrics = resolve(bufnr, cursor_required)
  if winid then
    local cur_lnum, cur_col = unpack(vim.api.nvim_win_get_cursor(winid))
    local lnum, byte_col = move(metrics, target_buf, cur_lnum, cur_col)
    if lnum and byte_col then
      vim.api.nvim_win_set_cursor(winid, { lnum, byte_col })
    end
  end
end

--- Moves the cursor to the next end of the field, like `e`.
---@param bufnr integer?
function M.next_field_end(bufnr)
  jump_with(bufnr, motion.next_field_end, true)
end

--- Moves the cursor to the previous end of the field, like `ge`.
---@param bufnr integer?
function M.prev_field_end(bufnr)
  jump_with(bufnr, motion.prev_field_end, true)
end

--- Moves the cursor to the next start of the field, like `w`.
---@param bufnr integer?
function M.next_field_start(bufnr)
  jump_with(bufnr, motion.next_field_start, false)
end

--- Moves the cursor to the previous start of the field, like `b`.
---@param bufnr integer?
function M.prev_field_start(bufnr)
  jump_with(bufnr, motion.prev_field_start, true)
end

return M
