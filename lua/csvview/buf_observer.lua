local views = require("csvview.view")

local M = {}

--- Coordinate incremental parsing and extmark updates for one view.
--- The callbacks share state for the lifetime of the buffer subscription.
---@param view CsvView.View
function M.new(view)
  local bufnr, metrics = view.bufnr, view.metrics
  local observer = {}
  local preview_pending = false
  local min_edit_first ---@type integer?
  local bytes_tick, bytes_end_row, bytes_end_col, bytes_row_delta
  -- Lines whose invalidation waits for extmark splices; both set or both nil.
  local deferred_first ---@type integer?
  local deferred_last ---@type integer?

  local function resume_view()
    if preview_pending then
      return
    end
    view:unlock()
    if not vim.b[bufnr].csvview_refresh_requested and vim.api.nvim_win_get_buf(0) == bufnr then
      view:render_window(vim.api.nvim_get_current_win(), vim.fn.line("w0"), vim.fn.line("w$"))
    end
  end

  ---@param err? string
  ---@param flags CsvView.Metrics.UpdateFlags
  local function on_update_end(err, flags)
    -- on_lines records the edit before starting the update that calls back here.
    local edited_from = min_edit_first --[[@as integer]]
    min_edit_first = nil
    if err == "cancelled" then
      return
    elseif err then
      vim.notify("csvview: failed to update metrics: " .. err, vim.log.levels.ERROR)
      views.detach(bufnr)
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

  local function flush_deferred()
    local first, last = deferred_first, deferred_last
    deferred_first, deferred_last = nil, nil
    bytes_tick, bytes_row_delta = nil, nil
    if first and last and views.get(bufnr) == view then
      view:invalidate_range(first, last)
      if not metrics:is_dirty() then
        resume_view()
      end
    end
  end

  ---@param tick integer
  ---@param first integer
  ---@param last integer
  ---@param updated integer
  local function invalidate(tick, first, last, updated)
    -- Assumption for this optimization: current Neovim Lua buf_attach
    -- callbacks report on_bytes before on_lines, with the previous tick
    -- followed by the incremented tick. Also require a matching row delta
    -- before treating the extmark splice as already applied. The API does
    -- not provide a shared event ID, so this is only a hint; any mismatch
    -- takes the conservative deferred-clear path below.
    local delta = updated - last
    local applied = bytes_tick == tick - 1 and bytes_row_delta == delta
    bytes_tick, bytes_row_delta = nil, nil
    local at_column_zero = not applied or (bytes_end_row == last and bytes_end_col == 0)
    local defer = deferred_first ~= nil or not applied
    local invalid_end = view:on_lines(first, last, updated, at_column_zero, defer)
    if deferred_first and deferred_last then
      -- Shift the pending range into the new buffer coordinates before merging.
      if deferred_last > last then
        deferred_last = deferred_last + delta
      end
      deferred_first = math.min(deferred_first, first + 1)
      deferred_last = math.max(deferred_last, invalid_end)
    elseif defer then
      -- Undo/redo and joins can report line changes before applying all extmark splices.
      deferred_first, deferred_last = first + 1, invalid_end
      vim.schedule(flush_deferred)
    end
  end

  function observer.on_bytes(_, _, tick, row, col, _, old_rows, old_cols, _, new_rows)
    bytes_tick, bytes_end_row = tick, row + old_rows
    bytes_end_col = old_cols + (old_rows == 0 and col or 0)
    bytes_row_delta = new_rows - old_rows
  end

  function observer.preview()
    -- Temporarily disable tabular view when updates are made with `inccommand`
    bytes_tick, bytes_row_delta = nil, nil
    if preview_pending then
      return
    end
    preview_pending = true
    view:clear()
    view:lock()

    -- Resume table view when `inccommand` ends
    -- NOTE: A normal buffer update event occurs if the preview changes are accepted,
    -- but if canceled, no buffer update event occurs, so unlock on CmdlineLeave event
    vim.api.nvim_create_autocmd("CmdlineLeave", {
      callback = function()
        preview_pending = false
        if views.get(bufnr) == view then
          vim.b[bufnr].csvview_refresh_requested = true
          -- Otherwise the pending update or extmark flush will resume the view.
          if not deferred_first and not metrics:is_dirty() then
            resume_view()
          end
        end
      end,
      once = true,
    })
  end

  ---@param tick integer
  ---@param first integer
  ---@param last integer
  ---@param updated integer
  function observer.on_lines(tick, first, last, updated)
    view:lock()
    invalidate(tick, first, last, updated)
    -- Register one completion callback for all edits in the pending batch.
    local callback = not min_edit_first and on_update_end or nil
    min_edit_first = math.min(min_edit_first or first, first)
    metrics:update(first, last, updated, callback)
  end

  return observer
end

return M
