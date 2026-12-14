local Store = require("csvview.store")

-- Verify fixed ABI constants used inside the upvalue-free worker factory match Store.
---@diagnostic disable-next-line: unnecessary-assert
assert(Store.COMMENT == 0 and Store.SINGLE == 1 and Store.ML_START == 2 and Store.ML_CONT == 3)
---@diagnostic disable-next-line: unnecessary-assert
assert(Store.TERMINATED == 1 and Store.CAP == 1024)

---@class CsvView.ScanJob : ffi.cdata*
---@field cw_ptr ffi.cdata*|integer
---@field data_ptr ffi.cdata*|integer
---@field bmax_ptr ffi.cdata*|integer
---@field comment_ptr ffi.cdata*|integer
---@field bmax_cap integer
---@field nrows integer
---@field start_lnum integer
---@field comment_lines integer
---@field ncomments integer
---@field block_idx integer
---@field max_lookahead integer
---@field expected_ncols integer
---@field delim integer
---@field quote integer
---@field uniform integer
---@field oom integer
---@field spec_inq integer
---@field end_inq integer
---@field prefix_rows integer
---@field suffix_start integer
---@field uniform_nf integer
---@field nc integer
---@field slow_count integer
---@field cache_misses integer
---@field holders ffi.cdata*
---@field slow_rows ffi.cdata*
---@field nf ffi.cdata*
---@field aux ffi.cdata*
---@field skipped ffi.cdata*
---@field kind ffi.cdata*
---@field flags ffi.cdata*

---@class CsvView.ScanWorker
local M = {}

---@type string
M.JOB_TYPE = "CsvViewScanJob"

--- Shared C payload layout exchanged between `parallel.lua` and `worker.lua`.
--- Contains only CSV scan inputs and per-block aggregated outputs (no thread/OS sync fields).
---@type string
M.JOB_CDEF = [[
  typedef struct {
    uint64_t cw_ptr;
    uint64_t data_ptr;
    uint64_t bmax_ptr;
    uint64_t comment_ptr;
    uint32_t bmax_cap;
    uint32_t nrows;
    uint32_t start_lnum;
    uint32_t comment_lines;
    uint32_t ncomments;
    uint32_t block_idx;
    uint32_t max_lookahead;
    uint32_t expected_ncols;
    uint8_t delim;
    uint8_t quote;
    uint8_t uniform;
    uint8_t oom;
    uint8_t spec_inq;
    uint8_t end_inq;
    uint32_t prefix_rows;
    uint32_t suffix_start;
    uint32_t uniform_nf;
    uint32_t nc;
    uint32_t slow_count;
    uint32_t cache_misses;
    uint32_t holders[32];
    uint16_t slow_rows[1024];
    uint32_t nf[1024];
    int32_t aux[1024];
    int32_t skipped[1024];
    uint8_t kind[1024];
    uint8_t flags[1024];
  } CsvViewScanJob;
]]

--- Upvalue-free worker factory executed once per worker thread by `WorkerPool`.
--- Returns a per-job handler `process(job)` organized into three clear responsibilities:
---   1. Block boundary prediction (`csvview.parser.boundary_predictor`)
---   2. Unified CSV line parser (`scan_line` / `scan_multiline_record`)
---   3. Per-worker block accumulator (`begin_job` / `write_row` / `fold_row_widths` / `finish_job`)
---@param ffi_t table Worker-local `ffi` module
---@return fun(job: CsvView.ScanJob)
function M.create_handler(ffi_t)
  local bit_t = require("bit")
  local lexer = require("csvview.parser.lexer")
  local predictor = require("csvview.parser.boundary_predictor")
  local utf8_t = require("csvview.utf8")

  local band, bor, lshift, rshift = bit_t.band, bit_t.bor, bit_t.lshift, bit_t.rshift
  local decode_bmp = utf8_t.decode_bmp
  local fill_cls = lexer.fill_cls
  local is_packed_comment = lexer.is_packed_comment
  local predict_start = predictor.predict_start
  local C_t = ffi_t.C

  local CLS_ASCII = lexer.CLS_ASCII
  local CLS_DELIM = lexer.CLS_DELIM
  local CLS_QUOTE = lexer.CLS_QUOTE
  local CLS_WIDE = lexer.CLS_WIDE
  local CLS_END = lexer.CLS_END

  -- Fixed Store ABI constants (asserted at module load on the main thread).
  local COMMENT_KIND = 0
  local SINGLE_KIND = 1
  local ML_START_KIND = 2
  local ML_CONT_KIND = 3
  local TERM_FLAG = 1

  -- Width cache encoding (matches `lua/csvview/width.lua`).
  local ASCII_PRINT_MIN = 0x20
  local ASCII_DEL = 0x7F
  local ASCII_LIMIT = 0x80
  local CACHE_EMPTY = 0
  local CACHE_UNSAFE = 255
  local CACHE_WIDTH_BIAS = 1

  ffi_t.cdef("void *realloc(void *ptr, size_t size);")

  local cls = ffi_t.new("uint8_t[256]")
  local last_delim, last_quote = -1, -1
  local quote_is_wide = false

  -- Reusable per-worker scratch buffers for scanned field widths and multiline line field counts.
  local widths_cap = 256
  local widths_buf = ffi_t.new("int32_t[?]", widths_cap)
  local multiline_field_counts = ffi_t.new("uint32_t[?]", 1024)

  ---@param need integer
  local function ensure_widths_buf(need)
    if need > widths_cap then
      while need > widths_cap do
        widths_cap = widths_cap * 2
      end
      local grown = ffi_t.new("int32_t[?]", widths_cap)
      ffi_t.copy(grown, widths_buf, ffi_t.sizeof(widths_buf))
      widths_buf = grown
    end
  end

  ------------------------------------------------------------------------------
  -- Block Accumulator (owned exclusively by this worker VM; 1 job at a time)
  ------------------------------------------------------------------------------
  local cur_job ---@type CsvView.ScanJob
  local cur_col_max ---@type ffi.cdata*
  local cur_col_max_cap = 0
  local cur_holders ---@type ffi.cdata*
  local cur_slow_rows ---@type ffi.cdata*
  local cur_max_cols = 0
  local cur_slow_count = 0
  local cur_oom = 0

  ---@param job CsvView.ScanJob
  local function begin_job(job)
    cur_job = job
    job.cache_misses = 0
    cur_col_max = ffi_t.cast("int32_t *", ffi_t.cast("uintptr_t", job.bmax_ptr))
    cur_col_max_cap = job.bmax_cap
    cur_holders = job.holders
    cur_slow_rows = job.slow_rows
    cur_max_cols = 0
    cur_slow_count = 0
    cur_oom = 0

    for col = 0, cur_col_max_cap - 1 do
      cur_col_max[col] = -1
    end
    for word_idx = 0, 31 do
      cur_holders[word_idx] = 0
    end
  end

  ---@param need integer 0-based column index that must be addressable
  ---@return boolean ok
  local function grow_col_max(need)
    local cap = cur_col_max_cap
    local new_cap = cap > 0 and cap or 64
    while new_cap <= need do
      new_cap = new_cap * 2
    end
    local old_ptr = ffi_t.cast("void *", ffi_t.cast("uintptr_t", cur_job.bmax_ptr))
    local new_ptr = C_t.realloc(old_ptr, new_cap * 4)
    if new_ptr == nil then
      cur_oom = 1
      return false
    end
    local typed = ffi_t.cast("int32_t *", new_ptr)
    for col = cap, new_cap - 1 do
      typed[col] = -1
    end
    cur_job.bmax_ptr = ffi_t.cast("uint64_t", ffi_t.cast("uintptr_t", new_ptr))
    cur_job.bmax_cap = new_cap
    cur_col_max = typed
    cur_col_max_cap = new_cap
    return true
  end

  --- Record a row's structural metadata into the active job's output arrays.
  ---@param row integer
  ---@param kind integer
  ---@param field_count integer
  ---@param aux integer
  ---@param col_offset integer
  ---@param row_flags integer
  local function write_row(row, kind, field_count, aux, col_offset, row_flags)
    cur_job.kind[row] = kind
    cur_job.nf[row] = field_count
    cur_job.aux[row] = aux
    cur_job.skipped[row] = col_offset
    cur_job.flags[row] = row_flags
  end

  --- Fold `field_count` pre-scanned field widths from `widths_buf[widths_offset ..]` into `cur_col_max`,
  --- updating `cur_max_cols`, `cur_holders`, and `cur_slow_rows`. Returns `false` on OOM.
  ---@param row integer 0-based row index within block
  ---@param col_offset integer 0-based starting column index
  ---@param widths_offset integer 0-based starting offset inside `widths_buf`
  ---@param field_count integer number of fields on this row
  ---@return boolean ok
  local function fold_row_widths(row, col_offset, widths_offset, field_count)
    if field_count <= 0 then
      return true
    end
    local max_col = col_offset + field_count
    if max_col > cur_col_max_cap and not grow_col_max(max_col - 1) then
      return false
    end
    if max_col > cur_max_cols then
      cur_max_cols = max_col
    end
    local col_max = cur_col_max
    local is_holder = false
    local is_slow = false
    for j = 0, field_count - 1 do
      local field_width = widths_buf[widths_offset + j]
      if field_width >= 0 then
        local existing_max = col_max[col_offset + j]
        if field_width >= existing_max then
          if field_width > existing_max then
            col_max[col_offset + j] = field_width
          end
          is_holder = true
        end
      else
        is_slow = true
      end
    end
    if is_holder then
      local word_index = rshift(row, 5)
      cur_holders[word_index] = bor(cur_holders[word_index], lshift(1, band(row, 31)))
    end
    if is_slow then
      cur_slow_rows[cur_slow_count] = row
      cur_slow_count = cur_slow_count + 1
    end
    return true
  end

  ---@param uniform integer
  ---@param uniform_fields integer
  ---@param speculated_in_quote integer
  ---@param ended_in_quote integer
  ---@param prefix_rows integer
  ---@param suffix_start integer
  local function finish_job(uniform, uniform_fields, speculated_in_quote, ended_in_quote, prefix_rows, suffix_start)
    cur_job.nc = cur_max_cols
    cur_job.uniform = (uniform ~= 0 and uniform_fields >= 0 and ended_in_quote == 0) and 1 or 0
    cur_job.uniform_nf = uniform_fields >= 0 and uniform_fields or 0
    cur_job.spec_inq = speculated_in_quote
    cur_job.end_inq = ended_in_quote
    cur_job.prefix_rows = prefix_rows
    cur_job.suffix_start = suffix_start
    cur_job.slow_count = cur_slow_count
    cur_job.oom = cur_oom
  end

  ------------------------------------------------------------------------------
  -- CSV Line & Multiline Record Parser
  ------------------------------------------------------------------------------

  --- Compute Tier-1 BMP UTF-8 display width from the shared read-only `width_cache`.
  --- Worker threads cannot call Neovim's main-thread-only width APIs, so this table
  --- (pre-warmed by `width.lua`) lets non-ASCII/CJK fields be measured lock-free in parallel.
  --- Returns `>= 0` for exact width, or `-1` if the row requires main-thread resolution (`slow_rows`).
  ---@param width_cache ffi.cdata*
  ---@param bytes ffi.cdata*
  ---@param start_pos integer
  ---@param end_pos integer
  ---@return integer
  local function measure_cached_width(width_cache, bytes, start_pos, end_pos)
    local total_width = 0
    local i = start_pos
    while i < end_pos do
      local byte = bytes[i]
      if byte < ASCII_LIMIT then
        if byte < ASCII_PRINT_MIN or byte == ASCII_DEL then
          return -1
        end
        total_width = total_width + 1
        i = i + 1
      else
        local codepoint, len = decode_bmp(bytes, i, end_pos)
        if not codepoint then
          return -1
        end
        local cached = width_cache[codepoint]
        if cached == CACHE_EMPTY then
          cur_job.cache_misses = cur_job.cache_misses + 1
          return -1
        elseif cached == CACHE_UNSAFE then
          return -1
        end
        total_width = total_width + cached - CACHE_WIDTH_BIAS
        i = i + len
      end
    end
    return total_width
  end

  --- Unified CSV line parser for both single-line records and multiline continuation lines.
  --- Writes each field's display width (or `-1` if slow) into `widths_buf[widths_offset ..]`.
  ---@param width_cache ffi.cdata*
  ---@param data ffi.cdata*
  ---@param pos integer
  ---@param quote_byte integer
  ---@param in_quote boolean
  ---@param widths_offset integer
  ---@return integer field_count
  ---@return boolean in_quote_out
  ---@return integer next_pos
  local function scan_line(width_cache, data, pos, quote_byte, in_quote, widths_offset)
    local i = pos
    local field_start = pos
    local has_non_ascii = false
    local field_count = 0
    while true do
      local char_class = cls[data[i]]
      while char_class == CLS_ASCII do
        i = i + 1
        char_class = cls[data[i]]
      end
      if char_class == CLS_END then
        break
      elseif in_quote then
        if char_class == CLS_QUOTE then
          has_non_ascii = has_non_ascii or quote_is_wide
          if data[i + 1] == quote_byte then
            i = i + 2
          else
            in_quote = false
            i = i + 1
          end
        else
          if char_class == CLS_WIDE or data[i] < 0x20 or data[i] >= 0x7F then
            has_non_ascii = true
          end
          i = i + 1
        end
      elseif char_class == CLS_DELIM then
        local idx = widths_offset + field_count
        if idx >= widths_cap then
          ensure_widths_buf(idx + 1)
        end
        widths_buf[idx] = has_non_ascii and measure_cached_width(width_cache, data, field_start, i) or (i - field_start)
        field_count = field_count + 1
        i = i + 1
        field_start = i
        has_non_ascii = false
      elseif char_class == CLS_QUOTE then
        has_non_ascii = has_non_ascii or quote_is_wide
        in_quote = true
        i = i + 1
      else
        has_non_ascii = true
        i = i + 1
      end
    end
    local idx = widths_offset + field_count
    if idx >= widths_cap then
      ensure_widths_buf(idx + 1)
    end
    widths_buf[idx] = has_non_ascii and measure_cached_width(width_cache, data, field_start, i) or (i - field_start)
    field_count = field_count + 1
    return field_count, in_quote, i + 1
  end

  --- Scan continuation lines of an open-quote multiline record starting at `rec_start`,
  --- then commit metadata and fold widths for every line in the record.
  --- If the record crosses past `nrows`, returns `crossed = true` without folding `rec_start`
  --- so the main-thread boundary reconciler can stitch it without marking the block stale.
  ---@param width_cache ffi.cdata*
  ---@param data ffi.cdata*
  ---@param pos integer
  ---@param quote_byte integer
  ---@param max_lookahead integer
  ---@param nrows integer
  ---@param rec_start integer
  ---@param first_line_fields integer
  ---@return integer next_row
  ---@return integer next_pos
  ---@return boolean crossed
  local function scan_multiline_record(
    width_cache,
    data,
    pos,
    quote_byte,
    max_lookahead,
    nrows,
    rec_start,
    first_line_fields
  )
    multiline_field_counts[0] = first_line_fields
    local widths_used = first_line_fields
    local cont_lines = 0
    local terminated = true
    local crossed = false

    while true do
      if cont_lines >= max_lookahead then
        terminated = false
        break
      end
      if rec_start + cont_lines + 1 >= nrows then
        crossed = true
        break
      end
      cont_lines = cont_lines + 1
      local cont_fields, still_in_quote, next_pos = scan_line(width_cache, data, pos, quote_byte, true, widths_used)
      pos = next_pos
      multiline_field_counts[cont_lines] = cont_fields
      widths_used = widths_used + cont_fields
      if not still_in_quote then
        break
      end
    end

    if crossed then
      return rec_start, pos, true
    end

    local row_flags = terminated and TERM_FLAG or 0
    write_row(rec_start, cont_lines > 0 and ML_START_KIND or SINGLE_KIND, first_line_fields, cont_lines, 0, row_flags)
    if not fold_row_widths(rec_start, 0, 0, first_line_fields) then
      return rec_start + cont_lines + 1, pos, false
    end

    local widths_offset = first_line_fields
    local col_offset = first_line_fields > 1 and (first_line_fields - 1) or 0
    for offset = 1, cont_lines do
      local cont_row = rec_start + offset
      local row_fields = multiline_field_counts[offset] ---@type integer
      write_row(cont_row, ML_CONT_KIND, row_fields, offset, col_offset, row_flags)
      if not fold_row_widths(cont_row, col_offset, widths_offset, row_fields) then
        return rec_start + cont_lines + 1, pos, false
      end
      widths_offset = widths_offset + row_fields
      col_offset = col_offset + (row_fields > 1 and (row_fields - 1) or 0)
    end

    return rec_start + cont_lines + 1, pos, false
  end

  ------------------------------------------------------------------------------
  -- Job Handler
  ------------------------------------------------------------------------------

  ---@param job CsvView.ScanJob
  return function(job)
    local delim_byte, quote_byte = job.delim, job.quote
    if delim_byte ~= last_delim or quote_byte ~= last_quote then
      fill_cls(cls, delim_byte, quote_byte, true)
      quote_is_wide = lexer.is_wide_byte(quote_byte)
      last_delim, last_quote = delim_byte, quote_byte
    end

    local width_cache = ffi_t.cast("const uint8_t *", ffi_t.cast("uintptr_t", job.cw_ptr))
    local data = ffi_t.cast("const uint8_t *", ffi_t.cast("uintptr_t", job.data_ptr))
    local comment_buf = job.ncomments > 0 and ffi_t.cast("const uint8_t *", ffi_t.cast("uintptr_t", job.comment_ptr))
      or nil
    local num_comments = job.ncomments
    local comment_lines = job.comment_lines
    local start_lnum = job.start_lnum
    local nrows = job.nrows
    local max_lookahead = job.max_lookahead
    local expected_ncols = job.expected_ncols

    begin_job(job)

    local speculated_in_quote, row, pos = predict_start(
      cls,
      data,
      nrows,
      start_lnum,
      comment_lines,
      comment_buf,
      num_comments,
      quote_byte,
      max_lookahead,
      expected_ncols
    )
    local prefix_rows = row
    local suffix_start = nrows
    local ended_in_quote = 0
    local uniform = speculated_in_quote == 0 and 1 or 0
    local uniform_fields = -1

    while row < nrows do
      if is_packed_comment(data, pos, start_lnum + row, comment_lines, comment_buf, num_comments) then
        write_row(row, COMMENT_KIND, 0, 0, 0, 0)
        uniform = 0
        while data[pos] ~= 0 do
          pos = pos + 1
        end
        pos = pos + 1
        row = row + 1
      elseif data[pos] == 0 then
        write_row(row, SINGLE_KIND, 0, 0, 0, TERM_FLAG)
        uniform = 0
        pos = pos + 1
        row = row + 1
      else
        local first_line_fields, in_quote, next_pos = scan_line(width_cache, data, pos, quote_byte, false, 0)
        pos = next_pos
        if not in_quote then
          if not fold_row_widths(row, 0, 0, first_line_fields) then
            break
          end
          write_row(row, SINGLE_KIND, first_line_fields, 0, 0, TERM_FLAG)
          if uniform_fields == -1 then
            uniform_fields = first_line_fields
          elseif first_line_fields ~= uniform_fields then
            uniform = 0
          end
          row = row + 1
        else
          uniform = 0
          local crossed
          row, pos, crossed =
            scan_multiline_record(width_cache, data, pos, quote_byte, max_lookahead, nrows, row, first_line_fields)
          if crossed then
            suffix_start = row
            ended_in_quote = 1
            break
          end
          if cur_oom ~= 0 then
            break
          end
        end
      end
    end

    finish_job(uniform, uniform_fields, speculated_in_quote, ended_in_quote, prefix_rows, suffix_start)
  end
end

return M
