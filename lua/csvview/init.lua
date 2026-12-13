local M = {}

local CsvView = require("csvview.view").View
local sticky_columns = require("csvview.sticky_columns")
local sticky_header = require("csvview.sticky_header")
local views = require("csvview.view")
local win_overlay = require("csvview.win_overlay")

local CsvViewMetrics = require("csvview.metrics")
local CsvViewParser = require("csvview.parser")
local config = require("csvview.config")
local keymap = require("csvview.keymap")
local util = require("csvview.util")
local width_mod = require("csvview.width")

M._setup_done = false
local pending_attach = {}

--- What was detected when the buffer was enabled; stored in `b:csvview_info` for `:CsvViewInfo`.
---@class CsvView.Info
---@field quote_char { text: string, auto_detected: boolean }
---@field delimiter { text: string, auto_detected: boolean, scores?: table<string, number> }
---@field header { lnum?: integer, auto_detected: boolean, reason?: string|CsvView.Sniffer.HeaderDetectionReason }
---@field comments { prefixes?: string[], comment_lines?: integer }

--- check if csv table view is enabled
---@param bufnr integer
---@return boolean
function M.is_enabled(bufnr)
  bufnr = util.resolve_bufnr(bufnr)
  return views.get(bufnr) ~= nil
end

--- Apply options to an already attached buffer.
---
--- View options only need the view re-rendered. Parser options decide how the
--- buffer is split into fields, so changing one re-parses it, which is a disable
--- and enable round trip.
---@param bufnr integer
---@param view CsvView.View
---@param opts CsvView.Options|CsvView.InternalOptions
local function reapply(bufnr, view, opts)
  local merged = vim.tbl_deep_extend("force", view.opts, opts) --[[@as CsvView.InternalOptions]]
  if not vim.deep_equal(merged.parser, view.opts.parser) then
    config.validate_comments(merged.parser.comments)
    M.disable(bufnr)
    M.enable(bufnr, merged)
    return
  end

  view.opts = merged
  view:clear()
  for _, winid in ipairs(util.buf_tabpage_win_find(0, bufnr)) do
    view:setup_window(winid) -- `display_mode` decides the conceal options
  end

  vim.b[bufnr].csvview_refresh_requested = true
  sticky_header.redraw()
  sticky_columns.redraw()
end

--- enable csv table view
---
--- On a buffer that is already enabled, `opts` is applied to it instead: the
--- options are merged over the ones the buffer currently uses, view options are
--- re-applied to the attached view, and parser options, which decide how the
--- buffer is split into fields, re-parse it.
---@param bufnr integer?
---@param user_opts CsvView.Options|CsvView.InternalOptions|nil Merged options are accepted too
function M.enable(bufnr, user_opts)
  if not M._setup_done then
    M.setup()
  end

  bufnr = util.resolve_bufnr(bufnr)

  local attached = views.get(bufnr)
  if attached then
    return reapply(bufnr, attached, user_opts or {})
  end
  local opts = config.get(user_opts)
  if pending_attach[bufnr] then
    pending_attach[bufnr].cancel()
  end

  local quote_char = util.resolve_quote_char(opts)
  local delimiter, delimiter_detected, delimiter_scores = util.resolve_delimiter(bufnr, opts, quote_char)
  local header_lnum, header_detected, header_reason = util.resolve_header_lnum(bufnr, opts, delimiter, quote_char)
  ---@type CsvView.Info
  local info = {
    quote_char = {
      text = quote_char,
      auto_detected = false,
    },
    delimiter = {
      text = delimiter,
      auto_detected = delimiter_detected,
      scores = delimiter_scores,
    },
    header = {
      lnum = header_lnum,
      auto_detected = header_detected,
      reason = header_reason,
    },
    comments = {
      prefixes = opts.parser.comments,
      comment_lines = opts.parser.comment_lines,
    },
  }
  vim.b[bufnr].csvview_info = info

  -- Create a new CsvView instance
  local on_detach --- @type fun()
  local parser = CsvViewParser.new(bufnr, opts.parser, quote_char, delimiter)
  local metrics = CsvViewMetrics:new(bufnr, opts, parser)
  local view = CsvView:new(bufnr, metrics, opts, header_lnum, function() -- on detach
    on_detach()
  end, delimiter)
  local pending = { view = view }
  local update_pending = false
  local min_edit_first ---@type integer?
  local bytes_tick, bytes_end_row, bytes_end_col, bytes_row_delta
  -- Lines whose invalidation waits for extmark splices; both set or both nil.
  local deferred_first ---@type integer?
  local deferred_last ---@type integer?

  local function resume_view()
    view:unlock()
    if not vim.b[bufnr].csvview_refresh_requested and vim.api.nvim_win_get_buf(0) == bufnr then
      view:render_window(vim.api.nvim_get_current_win(), vim.fn.line("w0"), vim.fn.line("w$"))
    end
  end

  ---@param err? string
  ---@param flags CsvView.Metrics.UpdateFlags
  local function on_update_end(err, flags)
    update_pending = false
    -- on_lines records the edit before starting the update that calls back here.
    local edited_from = min_edit_first --[[@as integer]]
    min_edit_first = nil
    if err == "cancelled" then
      return
    elseif err then
      vim.notify("csvview: failed to update metrics: " .. err, vim.log.levels.ERROR)
      M.disable(bufnr)
      return
    end

    if flags.widths_changed or (view.header_lnum and edited_from < view.header_lnum) then
      vim.b[bufnr].csvview_refresh_requested = true
    else
      for _, range in ipairs(flags.changed) do
        if deferred_first and deferred_last then
          deferred_first = math.min(deferred_first, range.s)
          deferred_last = math.max(deferred_last, range.e)
        else
          view:invalidate_range(range.s, range.e)
        end
      end
    end
    if not deferred_first then
      resume_view()
    end
  end

  -- Register buffer-update events.
  local detach_bufevent_handle = util.buf_attach(bufnr, {
    on_bytes = function(_, _, tick, row, col, _, old_rows, old_cols, _, new_rows)
      bytes_tick, bytes_end_row = tick, row + old_rows
      bytes_end_col = old_cols + (old_rows == 0 and col or 0)
      bytes_row_delta = new_rows - old_rows
    end,
    on_lines = function(_, _, changedtick, first, last, last_updated)
      if pending_attach[bufnr] == pending then
        if changedtick ~= vim.NIL then
          metrics:update(first, last, last_updated)
        end
      elseif changedtick == vim.NIL then
        -- Handle update preview with inccommand
        -- Temporarily disable tabular view when updates are made with `inccommand`
        bytes_tick, bytes_row_delta = nil, nil
        view:clear()
        view:lock()

        -- Resume table view when `inccommand` ends
        -- NOTE: A normal buffer update event occurs if the preview changes are accepted,
        -- but if canceled, no buffer update event occurs, so unlock on CmdlineLeave event
        vim.api.nvim_create_autocmd("CmdlineLeave", {
          callback = function()
            if views.get(bufnr) == view then
              view:unlock()
              vim.b[bufnr].csvview_refresh_requested = true
            end
          end,
          once = true,
        })
      else
        -- Handle normal buffer update events
        view:lock()
        -- Assumption for this optimization: current Neovim Lua buf_attach
        -- callbacks report on_bytes before on_lines, with the previous tick
        -- followed by the incremented tick. Also require a matching row delta
        -- before treating the extmark splice as already applied. The API does
        -- not provide a shared event ID, so this is only a hint; any mismatch
        -- takes the conservative deferred-clear path below.
        local splice_applied = bytes_tick == changedtick - 1 and bytes_row_delta == last_updated - last
        bytes_tick, bytes_row_delta = nil, nil
        local at_column_zero = not splice_applied or (bytes_end_row == last and bytes_end_col == 0)
        local defer_clear = deferred_first ~= nil or not splice_applied
        local invalid_end = view:on_lines(first, last, last_updated, at_column_zero, defer_clear)
        if deferred_first and deferred_last then
          local delta = last_updated - last
          if deferred_last > last then
            deferred_last = deferred_last + delta
          end
          deferred_first = math.min(deferred_first, first + 1)
          deferred_last = math.max(deferred_last, invalid_end)
        elseif defer_clear then
          -- Undo/redo and joins can report line changes before applying all extmark splices.
          deferred_first, deferred_last = first + 1, invalid_end
          vim.schedule(function()
            local start_line, end_line = deferred_first, deferred_last
            deferred_first, deferred_last = nil, nil
            bytes_tick, bytes_row_delta = nil, nil
            if start_line and end_line and views.get(bufnr) == view then
              view:invalidate_range(start_line, end_line)
              if not metrics:is_dirty() then
                resume_view()
              end
            end
          end)
        end
        min_edit_first = math.min(min_edit_first or first, first)
        local callback = not update_pending and on_update_end or nil
        update_pending = true
        metrics:update(first, last, last_updated, callback)
      end
    end,
    on_reload = function()
      if pending_attach[bufnr] == pending then
        return metrics:compute_buffer()
      end
      -- Clear and recompute metrics when buffer is reloaded
      view:clear()
      view:lock()
      metrics:compute_buffer(function(err)
        if err == "cancelled" then
          return
        elseif err then
          vim.notify("csvview: failed to compute metrics: " .. err, vim.log.levels.ERROR)
          M.disable(bufnr)
          return
        end

        view:unlock()
        vim.b[bufnr].csvview_refresh_requested = true
      end)
    end,
  })

  local orig_syntax = vim.bo[bufnr].syntax

  pending.cancel = function()
    pending_attach[bufnr] = nil
    detach_bufevent_handle()
    metrics:dispose()
    vim.b[bufnr].csvview_info = nil
  end
  pending_attach[bufnr] = pending

  -- Register detach callback
  on_detach = function()
    detach_bufevent_handle()
    metrics:dispose()
    keymap.unregister(opts)
    sticky_header.redraw()
    sticky_columns.redraw()
    if orig_syntax ~= "" then
      vim.bo[bufnr].syntax = orig_syntax
    end
    vim.b[bufnr].csvview_info = nil
    vim.api.nvim_exec_autocmds("User", { pattern = "CsvViewDetach", data = bufnr })
  end

  -- Calculate metrics and attach view.
  local function attach_view(err)
    if pending_attach[bufnr] ~= pending or err == "cancelled" then
      return
    end
    if err then
      pending.cancel()
      vim.notify("csvview: failed to compute metrics: " .. err, vim.log.levels.ERROR)
      return
    end
    pending_attach[bufnr] = nil

    -- disable builtin syntax highlighting.
    -- NOTE: This is necessary to prevent syntax highlighting from interfering with the custom highlighting of the view.
    if orig_syntax ~= "" then
      vim.bo[bufnr].syntax = ""
    end

    if next(opts.keymaps) ~= nil then
      keymap.register(opts)
    end
    views.attach(bufnr, view)
    sticky_header.redraw()
    sticky_columns.redraw()
    vim.cmd([[redraw!]])
    vim.api.nvim_exec_autocmds("User", { pattern = "CsvViewAttach", data = bufnr })
  end
  metrics:compute_buffer(attach_view)
end

--- disable csv table view
---@param bufnr integer?
function M.disable(bufnr)
  if not M._setup_done then
    M.setup()
  end

  bufnr = util.resolve_bufnr(bufnr)
  if pending_attach[bufnr] then
    pending_attach[bufnr].cancel()
  elseif M.is_enabled(bufnr) then
    views.detach(bufnr)
  else
    vim.notify("csvview: not enabled for this buffer.")
  end
end

--- toggle csv table view
---@param bufnr integer?
---@param opts CsvView.Options|CsvView.InternalOptions|nil
function M.toggle(bufnr, opts)
  bufnr = util.resolve_bufnr(bufnr)
  if M.is_enabled(bufnr) then
    M.disable(bufnr)
  else
    M.enable(bufnr, opts)
  end
end

--- Recalculate field widths and refresh delimiter padding after a display option changes.
---@param bufnr integer
local function recompute_widths(bufnr)
  local pending = pending_attach[bufnr]
  if pending then
    -- As on reload, keep the original attach callback.
    pending.view:clear()
    pending.view.metrics:compute_buffer()
    return
  end
  local view = views.get(bufnr)
  if not view then
    return
  end
  view:clear()
  view:lock()
  view.metrics:compute_buffer(function(err)
    if views.get(bufnr) ~= view or err == "cancelled" then
      return
    elseif err then
      vim.notify("csvview: failed to recompute metrics: " .. err, vim.log.levels.ERROR)
      M.disable(bufnr)
      return
    end
    view:unlock()
    vim.b[bufnr].csvview_refresh_requested = true
    sticky_header.redraw()
    sticky_columns.redraw()
  end)
end

--- Register autocmds
---@param autocmds { event: vim.api.keyset.events|vim.api.keyset.events[], pattern?: string|string[], callback: fun(args: vim.api.keyset.create_autocmd.callback_args) }[]
---@param group string|integer
local function register_autocmds(autocmds, group)
  for _, au in ipairs(autocmds) do
    vim.api.nvim_create_autocmd(au.event, { group = group, pattern = au.pattern, callback = au.callback })
  end
end

--- setup
---@param opts CsvView.Options?
function M.setup(opts)
  -- Set default options
  config.setup(opts)

  if M._setup_done then
    return
  end
  M._setup_done = true

  -- Register view rendering trigger
  local ns = vim.api.nvim_create_namespace("csvview.view")
  vim.api.nvim_set_decoration_provider(ns, {
    on_win = function(_, winid, bufnr, toprow, botrow)
      local view = views.get(bufnr)
      if not view or view:is_locked() then
        return false
      end

      -- When refresh is requested, redraw the entire view instead of just the diff.
      if vim.b[bufnr].csvview_refresh_requested then
        vim.b[bufnr].csvview_refresh_requested = false
        view:clear()
      end

      local ok, err = xpcall(view.render_window, util.wrap_stacktrace, view, winid, toprow + 1, botrow + 1)
      if not ok then
        util.print_structured_error("CsvView Rendering Stopped with Error", err)
        views.detach(view.bufnr)
      end
      return false
    end,
  })

  -- Register autocmds
  local group = vim.api.nvim_create_augroup("csvview", {})
  register_autocmds({
    { -- A buffer can finish parsing while it has no window.
      event = "BufWinEnter",
      callback = function(args)
        local view = views.get(args.buf)
        if view and vim.api.nvim_get_current_buf() == args.buf then
          view:setup_window(0)
        end
      end,
    },
    { -- `CursorMoved` is necessary to hide the overlays when the cursor is underneath them.
      event = { "WinEnter", "WinScrolled", "WinResized", "VimResized", "CursorMoved" },
      callback = function()
        sticky_header.redraw()
        sticky_columns.redraw()
      end,
    },
    {
      event = "OptionSet",
      pattern = { "number", "relativenumber", "numberwidth", "signcolumn", "foldcolumn" },
      callback = function()
        sticky_header.redraw()
        sticky_columns.redraw()
      end,
    },
    {
      event = "OptionSet",
      pattern = { "tabstop", "vartabstop" },
      callback = function()
        if vim.v.option_command ~= "setglobal" then
          recompute_widths(vim.api.nvim_get_current_buf())
        end
      end,
    },
    {
      event = "OptionSet",
      pattern = { "ambiwidth", "isprint", "emoji" },
      callback = function()
        width_mod.reset()
        for _, bufnr in ipairs(vim.tbl_keys(pending_attach)) do
          recompute_widths(bufnr)
        end
        for _, bufnr in ipairs(vim.tbl_keys(views._views)) do
          recompute_widths(bufnr)
        end
      end,
    },
    {
      event = "WinClosed",
      callback = function(args)
        local winid = assert(tonumber(args.match))
        win_overlay.forget(winid)
        sticky_header.close_header_win_for(winid)
        sticky_columns.close_columns_win_for(winid)
      end,
    },
    { -- Detach view when the buffer is deleted
      event = "BufUnload",
      callback = function(args)
        local bufnr = assert(tonumber(args.buf))
        local view = views.get(bufnr)
        if view then
          views.detach(bufnr)
        elseif pending_attach[bufnr] then
          pending_attach[bufnr].cancel()
        end
      end,
    },
  }, group)
end

--- Show csvview info
---@param bufnr integer?
---@param show_debug boolean?
function M.info(bufnr, show_debug)
  require("csvview.info").show(bufnr, show_debug)
end

return M
