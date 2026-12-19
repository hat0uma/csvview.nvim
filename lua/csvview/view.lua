local Store = require("csvview.store")
local api = vim.api
local ffi = require("ffi")
local width_mod = require("csvview.width")
local EXTMARK_NS = api.nvim_create_namespace("csv_extmark")
local BORDER_CHAR = "│"
local TRUNCATION_MARKER = "…"
local RENDERED_PAGE_SIZE = 256
local RENDERED_PAGE = ffi.typeof("uint8_t[?]")
local RENDERED, LEADING_PAD, COMMENT = 1, 2, 3
local EVICTION_FLOOR = 2000

local HL, PAD = {}, {}
for i = 0, 8 do
  HL[i] = "CsvViewCol" .. i
end
local function padding_text(width)
  local pad = PAD[width]
  if not pad then
    pad = { { string.rep(" ", width) } }
    if width <= 256 then
      PAD[width] = pad
    end
  end
  return pad
end

-- The view regenerates decorations after undo. Neovim must not restore
-- obsolete positions for IDs that may have been reused by a later render.
---@type vim.api.keyset.set_extmark
local FIELD_OPTS = { strict = false, undo_restore = false }
---@type vim.api.keyset.set_extmark
local FIELD_BEFORE_OPTS = { strict = false, undo_restore = false, virt_text_pos = "inline", right_gravity = false }
---@type vim.api.keyset.set_extmark
local BEFORE_OPTS = { strict = false, undo_restore = false, virt_text_pos = "inline", right_gravity = false }
---@type vim.api.keyset.set_extmark
local AFTER_OPTS = { strict = false, undo_restore = false, virt_text_pos = "inline", right_gravity = true }
---@type vim.api.keyset.set_extmark
local DELIMITER_OPTS = { strict = false, undo_restore = false, hl_group = "CsvViewDelimiter" }
---@type vim.api.keyset.set_extmark
local AFTER_DELIMITER_OPTS = {
  strict = false,
  undo_restore = false,
  hl_group = "CsvViewDelimiter",
  virt_text_pos = "inline",
  right_gravity = true,
}
---@type vim.api.keyset.set_extmark
local HEADER_OPTS = { strict = false, undo_restore = false, line_hl_group = "CsvViewHeaderLine" }
---@type vim.api.keyset.set_extmark
local TRUNCATE_OPTS = {
  strict = false,
  undo_restore = false,
  conceal = TRUNCATION_MARKER,
  hl_group = "CsvViewTruncated", -- colors the marker; the concealed text is hidden
}
---@type vim.api.keyset.set_extmark
local COMMENT_OPTS = { strict = false, undo_restore = false, hl_group = "CsvViewComment", hl_eol = true }

local util = require("csvview.util")

--- Display width a column is laid out with.
---@param column integer? widest field in the column
---@param retained integer? width kept while a multiline record is being edited
---@param min_width integer
---@param max_width integer|false|nil
---@return integer
local function effective_width(column, retained, min_width, max_width)
  local width = math.max(column or 0, min_width, retained or 0)
  if max_width and width > max_width then
    width = max_width
  end
  return width
end

local strdisplaywidth = vim.fn.strdisplaywidth
local str_utf_pos = vim.str_utf_pos
-- Enough bytes for `keep` cells even when every cell is a 4-byte sequence plus combining marks.
local TRUNCATE_WINDOW_BYTES_PER_CELL = 16

--- Find where a field must be cut so that its first part fits in `keep` cells.
---@param ptr ffi.cdata* const uint8_t* of the physical line
---@param offset integer 0-based start of the field
---@param end_col integer 0-based exclusive end of the field
---@param keep integer cells to keep
---@return integer cut 0-based byte column where the concealed part starts
---@return integer kept display width of the kept part
local function truncation_point(ptr, offset, end_col, keep)
  if keep <= 0 then
    return offset, 0
  end
  -- Printable ASCII is one cell per byte.
  local ascii_end = math.min(end_col, offset + keep)
  local i = offset
  while i < ascii_end do
    local byte = ptr[i]
    if byte < 0x20 or byte >= 0x7F then
      break
    end
    i = i + 1
  end
  if i == offset + keep then
    return i, keep
  end

  local window_end = math.min(end_col, offset + (keep + 1) * TRUNCATE_WINDOW_BYTES_PER_CELL)
  local text = ffi.string(ptr + offset, window_end - offset)
  local starts = str_utf_pos(text)
  local function prefix_end(k) -- exclusive 1-based end of the first `k` characters
    return (starts[k + 1] or #text + 1) - 1
  end
  -- Largest number of characters whose prefix fits in `keep` cells.
  local lo, hi = 0, #starts
  while lo < hi do
    local mid = math.floor((lo + hi + 1) / 2)
    if strdisplaywidth(text:sub(1, prefix_end(mid))) <= keep then
      lo = mid
    else
      hi = mid - 1
    end
  end
  local cut = prefix_end(lo)
  return offset + cut, strdisplaywidth(text:sub(1, cut))
end

--- Set local option for window
---@param winid integer
---@param key string
---@param value any
local function set_local(winid, key, value)
  local opts = { scope = "local", win = winid }
  if vim.api.nvim_get_option_value(key, opts) ~= value then
    vim.api.nvim_set_option_value(key, value, opts)
  end
end

--- @class CsvView.View
--- @field public bufnr integer
--- @field public metrics CsvView.Metrics
--- @field public opts CsvView.InternalOptions
--- @field public header_lnum integer? 1-indexed line number of header
--- @field private _rendered table<integer, ffi.cdata*> sparse pages of rendered-line flags
--- @field private _rendered_n integer
--- @field private _render_context { lnum: integer?, column_index: integer? }
--- @field private _delimiter string?
--- @field private _delim_width integer?
--- @field private _on_dispose function? called when view is disposed
--- @field private _locked boolean
--- @field private _expanded_col integer? column shown in full despite `max_column_width`
local View = {}

--- create new view
---@param bufnr integer
---@param metrics CsvView.Metrics
---@param opts CsvView.InternalOptions
---@param header_lnum integer?
---@param on_dispose? fun()
---@param delimiter? string
---@return CsvView.View
function View:new(bufnr, metrics, opts, header_lnum, on_dispose, delimiter)
  self.__index = self

  ---@type CsvView.View
  local obj = setmetatable({
    bufnr = bufnr,
    metrics = metrics,
    opts = opts,
    header_lnum = header_lnum,
    _rendered = {},
    _rendered_n = 0,
    _render_context = {},
    _delimiter = delimiter or ((vim.b[bufnr].csvview_info or {}).delimiter or {}).text,
    _on_dispose = on_dispose,
    _locked = false,
  }, self)
  obj:_refresh_delimiter_width()
  return obj
end

local function render_lines(self, top_lnum, bot_lnum, context)
  local retained_widths = self.metrics:retained_widths()
  local opts = self.opts.view
  local spacing, min_width = opts.spacing, opts.min_column_width
  local max_width = opts.max_column_width or nil
  local expanded_col = self._expanded_col
  local marker_width = max_width and api.nvim_strwidth(TRUNCATION_MARKER) or 0
  local border = opts.display_mode == "border"
  local left, right, fixed_spacing = 0, 0, nil
  if type(spacing) == "table" then
    left, right = spacing.left or 0, spacing.right or 0
  else
    assert(type(spacing) == "number", "`view.spacing` expected integer or table.")
    local n = spacing --[[@as integer]]
    left, right, fixed_spacing = 0, n, n
  end
  local metrics = self.metrics
  local delim_len = metrics._store.delim_len
  local col_max = metrics._col_max
  local reader = metrics._parser.reader
  local bptr = reader:buf_ptr()
  width_mod.sync_options()
  local buf = self.bufnr
  local set_extmark = api.nvim_buf_set_extmark
  local max = math.max
  local min = math.min

  for lnum = top_lnum, min(bot_lnum, metrics._parser.reader:line_count()) do
    context.lnum, context.column_index = lnum, nil
    if not self:_already_rendered(lnum) then
      local kind, nf, skipped, terminated = metrics:line_info(lnum)
      if kind then
        local rendered = self:_render_line_start(lnum, kind, nf, skipped, min_width, left, right, retained_widths)
        local leading_pad = kind == Store.ML_CONT
        if nf > 0 then
          local unterminated_col = self:_unterminated_column(lnum, kind, terminated)
          local segs, seg_count = metrics:_segments(lnum, kind, bptr)
          local limit = min(nf, seg_count)
          local row = lnum - 1
          for i = 1, limit do
            local col = skipped + i
            context.column_index = col
            local column = col_max[col]
            local retained = retained_widths and retained_widths[col]
            if column or retained then
              local seg = segs[i - 1]
              local offset = seg.offset
              local end_col = seg.end_offset
              local next_offset = (i < limit and end_col + delim_len or nil) --[[@as integer?]]
              local col_terminated = col ~= unterminated_col

              local col_max_width = col ~= expanded_col and max_width or nil
              local width = effective_width(column, retained, min_width, col_max_width)
              local display_width = seg.display_width --[[@as integer]]
              local cut ---@type integer?
              if col_max_width and display_width > width then
                local line_ptr = reader:line_ptr(lnum, bptr)
                local kept
                cut, kept = truncation_point(line_ptr, offset, end_col, width - marker_width)
                display_width = kept + marker_width
              end
              local alignment = max(width - display_width, 0)
              local before = offset == 0 and 0 or left
              local after = right
              if seg.is_number ~= 0 then
                if fixed_spacing then
                  before, after = fixed_spacing, 0
                end
                before = before + alignment
              else
                after = after + alignment
              end

              local has_hl = col_terminated and end_col > offset
              if has_hl and before > 0 then
                FIELD_BEFORE_OPTS.hl_group = HL[(col - 1) % 9]
                FIELD_BEFORE_OPTS.end_col = end_col
                FIELD_BEFORE_OPTS.virt_text = padding_text(before)
                set_extmark(buf, EXTMARK_NS, row, offset, FIELD_BEFORE_OPTS)
              else
                if has_hl then
                  FIELD_OPTS.hl_group = HL[(col - 1) % 9]
                  FIELD_OPTS.end_col = end_col
                  set_extmark(buf, EXTMARK_NS, row, offset, FIELD_OPTS)
                end
                if before > 0 then
                  BEFORE_OPTS.virt_text = padding_text(before)
                  set_extmark(buf, EXTMARK_NS, row, offset, BEFORE_OPTS)
                end
              end

              if after > 0 and next_offset and not border then
                AFTER_DELIMITER_OPTS.end_col = next_offset
                AFTER_DELIMITER_OPTS.virt_text = padding_text(after)
                set_extmark(buf, EXTMARK_NS, row, end_col, AFTER_DELIMITER_OPTS)
              else
                if after > 0 then
                  AFTER_OPTS.virt_text = padding_text(after)
                  set_extmark(buf, EXTMARK_NS, row, end_col, AFTER_OPTS)
                end
                if next_offset then
                  DELIMITER_OPTS.end_col = next_offset
                  DELIMITER_OPTS.conceal = border and BORDER_CHAR or nil
                  set_extmark(buf, EXTMARK_NS, row, end_col, DELIMITER_OPTS)
                end
              end

              if cut and cut < end_col then
                TRUNCATE_OPTS.end_col = end_col
                set_extmark(buf, EXTMARK_NS, row, cut, TRUNCATE_OPTS)
                rendered = true
              end

              if has_hl or before > 0 or after > 0 or next_offset ~= nil then
                rendered = true
              end
              if i == 1 and before > 0 then
                leading_pad = true
              end
            end
          end
        end
        if rendered then
          local flag = kind == Store.COMMENT and COMMENT or (leading_pad and LEADING_PAD or RENDERED)
          self:_mark_rendered(lnum, flag)
        end
      end
    end
  end
end

--- Render lines in the specified range unless they are already rendered.
---@param top_lnum integer 1-indexed
---@param bot_lnum integer 1-indexed
function View:render_lines(top_lnum, bot_lnum)
  local context = self._render_context
  context.lnum, context.column_index = nil, nil
  local ok, err = xpcall(render_lines, util.wrap_stacktrace, self, top_lnum, bot_lnum, context)
  FIELD_BEFORE_OPTS.virt_text = nil
  BEFORE_OPTS.virt_text = nil
  AFTER_OPTS.virt_text = nil
  AFTER_DELIMITER_OPTS.virt_text = nil
  if not ok then
    util.error_with_context(err, context)
  end
end

--- Render visible spans in the current window, skipping closed folds.
local function render_visible(self, top, bot)
  local height = api.nvim_win_get_height(0)
  if bot - top <= height or not vim.wo.foldenable then
    self:render_lines(top, bot)
    return
  end

  local lnum, span_start = top, top
  for _ = 1, height do
    if lnum > bot then
      break
    end
    local fold_end = vim.fn.foldclosedend(lnum)
    if fold_end == -1 then
      lnum = lnum + 1
    else
      if span_start < lnum then
        self:render_lines(span_start, lnum - 1)
      end
      lnum = fold_end + 1
      span_start = lnum
    end
  end
  if span_start < lnum then
    self:render_lines(span_start, lnum - 1)
  end
end

function View:render_window(winid, top, bot)
  -- Decoration callbacks can run with another window's wrap and tab stops.
  if api.nvim_get_current_win() == winid then
    render_visible(self, top, bot)
  else
    api.nvim_win_call(winid, function()
      render_visible(self, top, bot)
    end)
  end
  self:_schedule_eviction()
end

function View:_refresh_delimiter_width()
  if not self._delimiter then
    self._delim_width = nil
  elseif self.opts.view.display_mode == "border" then
    self._delim_width = 1
  elseif self._delimiter == "\t" then
    self._delim_width = vim.bo[self.bufnr].tabstop
  else
    self._delim_width = vim.fn.strdisplaywidth(self._delimiter)
  end
end

function View:has_tab_delimiter()
  return self._delimiter ~= nil and self._delimiter:find("\t", 1, true) ~= nil
end

--- Display width of the first `count` columns, delimiters included.
---
--- Mirrors the padding rules of `render_lines`: each column occupies its width
--- plus the configured spacing, and every column is followed by a delimiter.
--- Returns nil while the metrics for those columns are still being computed.
---@param count integer number of columns, counted from the left
---@return integer? width
function View:pinned_width(count)
  local delimiter_width = self._delim_width
  if not delimiter_width then
    return nil
  end

  local opts, metrics = self.opts.view, self.metrics
  local spacing = opts.spacing
  local left, right = 0, 0
  if type(spacing) == "table" then
    left, right = spacing.left or 0, spacing.right or 0
  else
    right = spacing --[[@as integer]]
  end
  local version = metrics:layout_version()
  local retained_widths = self.metrics:retained_widths()
  local cache = self._pinned_width
  if
    cache
    and cache.version == version
    and cache.count == count
    and cache.left == left
    and cache.right == right
    and cache.mode == opts.display_mode
    and cache.min_width == opts.min_column_width
    and cache.max_width == opts.max_column_width
    and cache.expanded_col == self._expanded_col
    and cache.delim_width == delimiter_width
    and cache.retained == retained_widths
  then
    return cache.width
  end
  local width = 0
  for column_index = 1, count do
    local column = self.metrics:column_width(column_index)
    local retained = retained_widths and retained_widths[column_index]
    if not column and not retained then
      return nil -- not computed yet, or fewer columns than requested
    end

    local column_width = effective_width(column, retained, opts.min_column_width, self:_max_width(column_index))
    width = width + column_width + (column_index == 1 and 0 or left) + right + delimiter_width
  end
  if not metrics:is_dirty() then
    self._pinned_width = {
      version = version,
      count = count,
      left = left,
      right = right,
      mode = opts.display_mode,
      min_width = opts.min_column_width,
      max_width = opts.max_column_width,
      expanded_col = self._expanded_col,
      delim_width = delimiter_width,
      retained = retained_widths,
      width = width,
    }
  end
  return width
end

--- Setup window options
--- @param winid integer
function View:setup_window(winid)
  -- Conceal delimiter-char if display_mode is border, and truncated fields.
  if self.opts.view.display_mode == "border" or self.opts.view.max_column_width then
    set_local(winid, "concealcursor", "nvic")
    set_local(winid, "conceallevel", 2)
  end

  set_local(winid, "wrap", false)
end

--- Width limit of column `col`, or nil when its fields are shown in full.
---@param col integer
---@return integer?
function View:_max_width(col)
  if col == self._expanded_col then
    return nil
  end
  return self.opts.view.max_column_width or nil
end

--- Whether `max_column_width` narrows column `col`.
---@param col integer?
---@return boolean
function View:_is_capped(col)
  local max_width = self.opts.view.max_column_width
  if not col or not max_width then
    return false
  end
  local retained_widths = self.metrics:retained_widths()
  local retained = retained_widths and retained_widths[col]
  return effective_width(self.metrics:column_width(col), retained, self.opts.view.min_column_width, nil) > max_width
end

--- Show every field of column `col` in full, or apply `max_column_width` to every column again with nil.
--- The whole column is widened so that all rows stay aligned.
---@param col integer?
---@return boolean relayout true when the layout changed
function View:set_expanded_column(col)
  if not self.opts.view.max_column_width then
    col = nil
  end
  local old = self._expanded_col
  if col == old then
    return false
  end
  self._expanded_col = col
  if not self:_is_capped(old) and not self:_is_capped(col) then
    return false
  end
  self:clear()
  return true
end

--- Lock view rendering
function View:lock()
  self._locked = true
end

--- Unlock view rendering
function View:unlock()
  self._locked = false
end

--- check if view rendering is locked
---@return boolean
function View:is_locked()
  return self._locked
end

--- Clear all extmarks
function View:clear()
  api.nvim_buf_clear_namespace(self.bufnr, EXTMARK_NS, 0, -1)
  self._rendered = {}
  self._rendered_n = 0
  self:_refresh_delimiter_width()
end

--- Forget the rendered flags in an inclusive range, returning whether any were set.
---@param first integer
---@param last integer
---@return boolean
function View:_forget_rendered(first, last)
  local removed = 0
  local from, to = first - 1, last - 1
  for page_idx = math.floor(from / RENDERED_PAGE_SIZE), math.floor(to / RENDERED_PAGE_SIZE) do
    local page = self._rendered[page_idx]
    if page then
      local base = page_idx * RENDERED_PAGE_SIZE
      local lo, hi = math.max(0, from - base), math.min(RENDERED_PAGE_SIZE - 1, to - base)
      for i = lo, hi do
        if page[i] ~= 0 then
          page[i] = 0
          removed = removed + 1
        end
      end
      if lo == 0 and hi == RENDERED_PAGE_SIZE - 1 then
        self._rendered[page_idx] = nil
      end
    end
  end
  self._rendered_n = self._rendered_n - removed
  return removed > 0
end

---@param first integer
---@param last integer
function View:_clear_namespace(first, last)
  api.nvim_buf_clear_namespace(self.bufnr, EXTMARK_NS, first - 1, last)
  if self:_rendered_flag(first - 1) == COMMENT then
    -- A comment's hl_eol mark ends on the following line, so clearing
    -- that endpoint also removes the preceding line's highlight.
    COMMENT_OPTS.end_row = first - 1
    api.nvim_buf_set_extmark(self.bufnr, EXTMARK_NS, first - 2, 0, COMMENT_OPTS)
  end
end

--- Clear the extmarks and flags in an inclusive, 1-based line range.
---@param first integer
---@param last integer
function View:invalidate_range(first, last)
  self:_clear_namespace(first, last)
  self:_forget_rendered(first, last)
end

--- Shift rendered flags for an nvim_buf_attach on_lines event and invalidate the edited lines.
---@param first integer 0-based first changed line
---@param prev_last integer exclusive end before the change
---@param last integer exclusive end after the change
---@param splice_at_column_zero boolean
---@param defer_clear boolean Only forget flags; the caller clears extmarks later
---@return integer invalid_end Last 1-based line that needs re-rendering
function View:on_lines(first, prev_last, last, splice_at_column_zero, defer_clear)
  local replaced_marks = prev_last > first and self:_forget_rendered(first + 1, prev_last)
  local delta = last - prev_last
  if delta ~= 0 and self._rendered_n > 0 then
    local old_pages = self._rendered
    self._rendered = {}
    for page_idx, page in pairs(old_pages) do
      local start = page_idx * RENDERED_PAGE_SIZE + 1
      if start + RENDERED_PAGE_SIZE - 1 <= first then
        self._rendered[page_idx] = page
      else
        for i = 0, RENDERED_PAGE_SIZE - 1 do
          local lnum, flag = start + i, page[i]
          if flag ~= 0 then
            self:_set_rendered_flag(lnum <= first and lnum or lnum + delta, flag)
          end
        end
      end
    end
  end

  -- Deleted marks can collapse onto the next line (or the EOF sentinel).
  local invalid_end = math.max(last, first + 1)
  if splice_at_column_zero then
    -- Right-gravity marks on replaced rows can land on the next line.
    -- Left-gravity padding on that line can move in the opposite direction.
    if
      replaced_marks
      or last >= api.nvim_buf_line_count(self.bufnr)
      or self:_rendered_flag(last + 1) == LEADING_PAD
    then
      invalid_end = math.max(invalid_end, last + 1)
    end
  end
  if defer_clear then
    self:_forget_rendered(first + 1, invalid_end)
  else
    self:invalidate_range(first + 1, invalid_end)
  end
  return invalid_end
end

function View:_schedule_eviction()
  if self._rendered_n <= EVICTION_FLOOR or self._evict_scheduled then
    return
  end
  local total_height = 0
  for _, winid in ipairs(vim.fn.win_findbuf(self.bufnr)) do
    total_height = total_height + api.nvim_win_get_height(winid)
  end
  if self._rendered_n <= 6 * total_height then
    return
  end
  self._evict_scheduled = true
  vim.schedule(function()
    self:evict_outside_viewports()
  end)
end

function View:evict_outside_viewports()
  self._evict_scheduled = false
  if self._disposed or self._locked or not api.nvim_buf_is_valid(self.bufnr) then
    return
  end

  local nlines = api.nvim_buf_line_count(self.bufnr)
  local keep = {}
  for _, win in ipairs(vim.fn.getwininfo()) do
    if win.bufnr == self.bufnr then
      local height = win.height
      keep[#keep + 1] = { math.max(1, win.topline - height), math.min(nlines, win.botline + height) }
    end
  end
  if self.header_lnum then
    keep[#keep + 1] = { self.header_lnum, self.header_lnum }
  end
  table.sort(keep, function(a, b)
    return a[1] < b[1]
  end)

  local first = 1
  local function evict_gap(last)
    if first <= last and self:_forget_rendered(first, last) then
      self:_clear_namespace(first, last)
    end
  end
  for _, interval in ipairs(keep) do
    evict_gap(interval[1] - 1)
    first = math.max(first, interval[2] + 1)
  end
  evict_gap(nlines)
end

--- Dispose view
function View:dispose()
  self._disposed = true
  self:clear()
  if self._on_dispose then
    self._on_dispose()
  end
end

-------------------------------------------------------
-- private methods
-------------------------------------------------------

---@param lnum integer
---@return integer flag 0 when not rendered
function View:_rendered_flag(lnum)
  local index = lnum - 1
  local page = self._rendered[math.floor(index / RENDERED_PAGE_SIZE)]
  return page and page[index % RENDERED_PAGE_SIZE] or 0
end

---@param lnum integer
---@return boolean
function View:_already_rendered(lnum)
  return self:_rendered_flag(lnum) ~= 0
end

---@param lnum integer
---@param flag integer
function View:_mark_rendered(lnum, flag)
  self:_set_rendered_flag(lnum, flag)
  self._rendered_n = self._rendered_n + 1
end

---@param lnum integer
---@param flag integer
function View:_set_rendered_flag(lnum, flag)
  local index = lnum - 1
  local page_index = math.floor(index / RENDERED_PAGE_SIZE)
  local page = self._rendered[page_index]
  if not page then
    page = RENDERED_PAGE(RENDERED_PAGE_SIZE)
    self._rendered[page_index] = page
  end
  page[index % RENDERED_PAGE_SIZE] = flag
end

--- Add row-level highlights and any leading multiline padding before the field marks.
---@param lnum integer
---@param kind integer
---@param nf integer
---@param skipped integer
---@param min_width integer
---@param left integer
---@param right integer
---@param retained_widths? table<integer, integer>
---@return boolean has_marks
function View:_render_line_start(lnum, kind, nf, skipped, min_width, left, right, retained_widths)
  if kind == Store.COMMENT then
    COMMENT_OPTS.end_row = lnum
    api.nvim_buf_set_extmark(self.bufnr, EXTMARK_NS, lnum - 1, 0, COMMENT_OPTS)
    return true
  end
  if lnum == self.header_lnum then
    api.nvim_buf_set_extmark(self.bufnr, EXTMARK_NS, lnum - 1, 0, HEADER_OPTS)
  end
  if kind == Store.ML_CONT then
    BEFORE_OPTS.virt_text =
      padding_text(self:_calculate_padding_for_multiline(nf, skipped, min_width, left, right, retained_widths))
    api.nvim_buf_set_extmark(self.bufnr, EXTMARK_NS, lnum - 1, 0, BEFORE_OPTS)
    return true
  end
  return lnum == self.header_lnum
end

---@param lnum integer
---@param kind integer
---@param terminated boolean
---@return integer? col Last column of an unterminated multiline record
function View:_unterminated_column(lnum, kind, terminated)
  if (kind == Store.ML_START or kind == Store.ML_CONT) and not terminated then
    local _, end_lnum = self.metrics._store:record_range(lnum)
    local end_kind, nf, skipped = self.metrics:line_info(end_lnum)
    assert(end_kind == Store.ML_CONT)
    return skipped + nf
  end
end

--- Align continuation segments with the first line of the record.
---@param nf integer
---@param skipped integer
---@param min_width integer
---@param left integer
---@param right integer
---@param retained_widths? table<integer, integer>
---@return integer
function View:_calculate_padding_for_multiline(nf, skipped, min_width, left, right, retained_widths)
  local padding = 0
  for i = skipped, 1, -1 do
    local width = self.metrics:column_width(i)
    local retained = retained_widths and retained_widths[i]
    if width or retained then
      padding = padding + effective_width(width, retained, min_width, self:_max_width(i)) + right
    end
  end
  -- A continuation with fields follows every skipped column's delimiter.
  if nf > 0 then
    padding = padding + skipped * ((self._delim_width or 0) + left)
  end
  return padding
end

-------------------------------------------------------
-- module exports
-------------------------------------------------------

local M = {}

--- @type CsvView.View[]
M._views = {}

--- attach view for buffer
---@param bufnr integer
---@param view CsvView.View
function M.attach(bufnr, view)
  bufnr = util.resolve_bufnr(bufnr)
  if M._views[bufnr] then
    vim.notify("csvview: already attached for this buffer.")
    return
  end
  M._views[bufnr] = view

  -- Setup window options
  for _, winid in ipairs(vim.fn.win_findbuf(bufnr)) do
    view:setup_window(winid)
  end
end

--- detach view for buffer
---@param bufnr integer
function M.detach(bufnr)
  bufnr = util.resolve_bufnr(bufnr)
  if not M._views[bufnr] then
    return
  end

  -- Dispose view
  local view = M._views[bufnr]
  M._views[bufnr] = nil
  view:dispose()
end

--- Get view for buffer
---@param bufnr integer
---@return CsvView.View?
function M.get(bufnr)
  bufnr = util.resolve_bufnr(bufnr)
  return M._views[bufnr]
end

M.View = View
return M
