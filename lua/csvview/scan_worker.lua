local Store = require("csvview.store")

-- Verify fixed ABI constants used inside the upvalue-free worker factory match Store.
assert(Store.COMMENT == 0 and Store.SINGLE == 1 and Store.ML_START == 2 and Store.ML_CONT == 3)
assert(Store.TERMINATED == 1 and Store.CAP == 1024)

---@class CsvView.ScanJob : ffi.cdata*
---@field cw_ptr ffi.cdata*|integer
---@field data_ptr ffi.cdata*|integer
---@field bmax_ptr ffi.cdata*|integer
---@field comment_ptr ffi.cdata*|integer
---@field data_cap integer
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

--- Shared C payload layout exchanged between `parallel_scan.lua` and `scan_worker.lua`.
--- Contains only CSV scan inputs and per-block aggregated outputs (no thread/OS sync fields).
---@type string
M.JOB_CDEF = [[
  typedef struct {
    uint64_t cw_ptr;
    uint64_t data_ptr;
    uint64_t bmax_ptr;
    uint64_t comment_ptr;
    uint32_t data_cap;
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
---   1. Start-State Oracle (`csvview.scan_oracle`)
---   2. Unified CSV line scanner (`scan_line` / `scan_multiline_record`)
---   3. Per-worker block accumulator (`begin_job` / `write_row` / `fold_row_widths` / `finish_job`)
---@param ffi_t table Worker-local `ffi` module
---@return fun(job: CsvView.ScanJob)
function M.create_handler(ffi_t)
  local bit_t = require("bit")
  local oracle_t = require("csvview.scan_oracle")
  local utf8_t = require("csvview.utf8")

  local band, bor, lshift, rshift = bit_t.band, bit_t.bor, bit_t.lshift, bit_t.rshift
  local decode_bmp = utf8_t.decode_bmp
  local fill_cls = oracle_t.fill_cls
  local match_comment_prefixes = oracle_t.match_comment_prefixes
  local speculate_start = oracle_t.speculate_start
  local C_t = ffi_t.C

  local CLS_ASCII = oracle_t.CLS_ASCII
  local CLS_DELIM = oracle_t.CLS_DELIM
  local CLS_QUOTE = oracle_t.CLS_QUOTE
  local CLS_WIDE = oracle_t.CLS_WIDE
  local CLS_END = oracle_t.CLS_END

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
  local last_d, last_q = -1, -1

  -- Reusable per-worker scratch buffers for scanned field widths and multiline line counts.
  local w_cap = 256
  local w_buf = ffi_t.new("int32_t[?]", w_cap)
  local ml_nf = ffi_t.new("uint32_t[?]", 1024)

  ---@param need integer
  local function ensure_wbuf(need)
    if need > w_cap then
      while need > w_cap do
        w_cap = w_cap * 2
      end
      local grown = ffi_t.new("int32_t[?]", w_cap)
      ffi_t.copy(grown, w_buf, ffi_t.sizeof(w_buf))
      w_buf = grown
    end
  end

  ------------------------------------------------------------------------------
  -- Block Accumulator (owned exclusively by this worker VM; 1 job at a time)
  ------------------------------------------------------------------------------
  local cur_job ---@type CsvView.ScanJob
  local cur_bmax ---@type ffi.cdata*
  local cur_bmax_cap = 0
  local cur_holders ---@type ffi.cdata*
  local cur_slow_rows ---@type ffi.cdata*
  local cur_nc = 0
  local cur_slow_count = 0
  local cur_oom = 0

  ---@param job CsvView.ScanJob
  local function begin_job(job)
    cur_job = job
    cur_bmax = ffi_t.cast("int32_t *", ffi_t.cast("uintptr_t", job.bmax_ptr))
    cur_bmax_cap = job.bmax_cap
    cur_holders = job.holders
    cur_slow_rows = job.slow_rows
    cur_nc = 0
    cur_slow_count = 0
    cur_oom = 0

    for c = 0, cur_bmax_cap - 1 do
      cur_bmax[c] = -1
    end
    for w = 0, 31 do
      cur_holders[w] = 0
    end
  end

  ---@param need integer 0-based column index that must be addressable
  ---@return boolean ok
  local function grow_bmax(need)
    local cap = cur_bmax_cap
    local ncap = cap > 0 and cap or 64
    while ncap <= need do
      ncap = ncap * 2
    end
    local old_ptr = ffi_t.cast("void *", ffi_t.cast("uintptr_t", cur_job.bmax_ptr))
    local new_ptr = C_t.realloc(old_ptr, ncap * 4)
    if new_ptr == nil then
      cur_oom = 1
      return false
    end
    local typed = ffi_t.cast("int32_t *", new_ptr)
    for c = cap, ncap - 1 do
      typed[c] = -1
    end
    cur_job.bmax_ptr = ffi_t.cast("uint64_t", ffi_t.cast("uintptr_t", new_ptr))
    cur_job.bmax_cap = ncap
    cur_bmax = typed
    cur_bmax_cap = ncap
    return true
  end

  --- Record a row's structural metadata into the active job's output arrays.
  ---@param row integer
  ---@param kind integer
  ---@param nf integer
  ---@param aux integer
  ---@param skipped integer
  ---@param flags integer
  local function write_row(row, kind, nf, aux, skipped, flags)
    cur_job.kind[row] = kind
    cur_job.nf[row] = nf
    cur_job.aux[row] = aux
    cur_job.skipped[row] = skipped
    cur_job.flags[row] = flags
  end

  --- Fold `nf` pre-scanned field widths from `w_buf[w_off .. w_off+nf-1]` into `cur_bmax`,
  --- updating `cur_nc`, `cur_holders`, and `cur_slow_rows`. Returns `false` on OOM.
  ---@param row integer 0-based row index within block
  ---@param col_offset integer 0-based starting column index
  ---@param w_off integer 0-based starting offset inside `w_buf`
  ---@param nf integer number of fields on this row
  ---@return boolean ok
  local function fold_row_widths(row, col_offset, w_off, nf)
    if nf <= 0 then
      return true
    end
    local max_col = col_offset + nf
    if max_col > cur_bmax_cap and not grow_bmax(max_col - 1) then
      return false
    end
    if max_col > cur_nc then
      cur_nc = max_col
    end
    local bmax = cur_bmax
    local is_holder = false
    local is_slow = false
    for j = 0, nf - 1 do
      local w = w_buf[w_off + j]
      if w >= 0 then
        local cur = bmax[col_offset + j]
        if w >= cur then
          if w > cur then
            bmax[col_offset + j] = w
          end
          is_holder = true
        end
      else
        is_slow = true
      end
    end
    if is_holder then
      local wi = rshift(row, 5)
      cur_holders[wi] = bor(cur_holders[wi], lshift(1, band(row, 31)))
    end
    if is_slow then
      cur_slow_rows[cur_slow_count] = row
      cur_slow_count = cur_slow_count + 1
    end
    return true
  end

  ---@param uniform integer
  ---@param uniform_nf integer
  ---@param spec_inq integer
  ---@param end_inq integer
  ---@param prefix_rows integer
  ---@param suffix_start integer
  local function finish_job(uniform, uniform_nf, spec_inq, end_inq, prefix_rows, suffix_start)
    cur_job.nc = cur_nc
    cur_job.uniform = (uniform ~= 0 and uniform_nf >= 0 and end_inq == 0) and 1 or 0
    cur_job.uniform_nf = uniform_nf >= 0 and uniform_nf or 0
    cur_job.spec_inq = spec_inq
    cur_job.end_inq = end_inq
    cur_job.prefix_rows = prefix_rows
    cur_job.suffix_start = suffix_start
    cur_job.slow_count = cur_slow_count
    cur_job.oom = cur_oom
  end

  ------------------------------------------------------------------------------
  -- CSV Line & Multiline Record Scanner
  ------------------------------------------------------------------------------

  --- Compute Tier-1 BMP UTF-8 display width from the shared read-only `width_cache`.
  --- Worker threads cannot call Neovim's main-thread-only width APIs, so this table
  --- (pre-warmed by `width.lua`) lets non-ASCII/CJK fields be measured lock-free in parallel.
  --- Returns `>= 0` for exact width, or `-1` if the row requires main-thread resolution (`slow_rows`).
  ---@param width_cache ffi.cdata*
  ---@param p ffi.cdata*
  ---@param s integer
  ---@param e integer
  ---@return integer
  local function wide_worker(width_cache, p, s, e)
    local w = 0
    local i = s
    while i < e do
      local b = p[i]
      if b < ASCII_LIMIT then
        if b < ASCII_PRINT_MIN or b == ASCII_DEL then
          return -1
        end
        w = w + 1
        i = i + 1
      else
        local codepoint, len = decode_bmp(p, i, e)
        if not codepoint then
          return -1
        end
        local cached = width_cache[codepoint]
        if cached == CACHE_EMPTY or cached == CACHE_UNSAFE then
          return -1
        end
        w = w + cached - CACHE_WIDTH_BIAS
        i = i + len
      end
    end
    return w
  end

  --- Unified CSV line scanner for both single-line records and multiline continuation lines.
  --- Writes each field's display width (or `-1` if slow) into `w_buf[w_off .. w_off+nf-1]`.
  ---@param width_cache ffi.cdata*
  ---@param data ffi.cdata*
  ---@param pos integer
  ---@param q integer
  ---@param inq boolean
  ---@param w_off integer
  ---@return integer nf
  ---@return boolean inq_out
  ---@return integer next_pos
  local function scan_line(width_cache, data, pos, q, inq, w_off)
    local i = pos
    local s = pos
    local hi = false
    local nf = 0
    while true do
      local k = cls[data[i]]
      while k == CLS_ASCII do
        i = i + 1
        k = cls[data[i]]
      end
      if k == CLS_END then
        break
      elseif inq then
        if k == CLS_QUOTE then
          if data[i + 1] == q then
            i = i + 2
          else
            inq = false
            i = i + 1
          end
        else
          if k == CLS_WIDE then
            hi = true
          end
          i = i + 1
        end
      elseif k == CLS_DELIM then
        local idx = w_off + nf
        if idx >= w_cap then
          ensure_wbuf(idx + 1)
        end
        w_buf[idx] = hi and wide_worker(width_cache, data, s, i) or (i - s)
        nf = nf + 1
        i = i + 1
        s = i
        hi = false
      elseif k == CLS_QUOTE then
        inq = true
        i = i + 1
      else
        hi = true
        i = i + 1
      end
    end
    local idx = w_off + nf
    if idx >= w_cap then
      ensure_wbuf(idx + 1)
    end
    w_buf[idx] = hi and wide_worker(width_cache, data, s, i) or (i - s)
    nf = nf + 1
    return nf, inq, i + 1
  end

  --- Scan continuation lines of an open-quote multiline record starting at `rec_start`,
  --- then commit metadata and fold widths for every line in the record.
  --- If the record crosses past `nrows`, returns `crossed = true` without folding `rec_start`
  --- so the main-thread boundary reconciler can stitch it without marking the block stale.
  ---@param width_cache ffi.cdata*
  ---@param data ffi.cdata*
  ---@param pos integer
  ---@param q integer
  ---@param max_la integer
  ---@param nrows integer
  ---@param rec_start integer
  ---@param nf0 integer
  ---@return integer next_row
  ---@return integer next_pos
  ---@return boolean crossed
  local function scan_multiline_record(width_cache, data, pos, q, max_la, nrows, rec_start, nf0)
    ml_nf[0] = nf0
    local w_used = nf0
    local rel = 0
    local terminated = true
    local crossed = false

    while true do
      if rel >= max_la then
        terminated = false
        break
      end
      if rec_start + rel + 1 >= nrows then
        crossed = true
        break
      end
      rel = rel + 1
      local nf_k, still_inq, np = scan_line(width_cache, data, pos, q, true, w_used)
      pos = np
      ml_nf[rel] = nf_k
      w_used = w_used + nf_k
      if not still_inq then
        break
      end
    end

    if crossed then
      return rec_start, pos, true
    end

    local fl = terminated and TERM_FLAG or 0
    write_row(rec_start, rel > 0 and ML_START_KIND or SINGLE_KIND, nf0, rel, 0, fl)
    if not fold_row_widths(rec_start, 0, 0, nf0) then
      return rec_start + rel + 1, pos, false
    end

    local w_off = nf0
    local sk = nf0 > 1 and (nf0 - 1) or 0
    for k = 1, rel do
      local rcur = rec_start + k
      local rnf = ml_nf[k]
      write_row(rcur, ML_CONT_KIND, rnf, k, sk, fl)
      if not fold_row_widths(rcur, sk, w_off, rnf) then
        return rec_start + rel + 1, pos, false
      end
      w_off = w_off + rnf
      sk = sk + (rnf > 1 and (rnf - 1) or 0)
    end

    return rec_start + rel + 1, pos, false
  end

  ------------------------------------------------------------------------------
  -- Job Handler
  ------------------------------------------------------------------------------

  ---@param job CsvView.ScanJob
  return function(job)
    local d, q = job.delim, job.quote
    if d ~= last_d or q ~= last_q then
      fill_cls(cls, d, q)
      last_d, last_q = d, q
    end

    local width_cache = ffi_t.cast("const uint8_t *", ffi_t.cast("uintptr_t", job.cw_ptr))
    local data = ffi_t.cast("const uint8_t *", ffi_t.cast("uintptr_t", job.data_ptr))
    local cbuf = job.ncomments > 0 and ffi_t.cast("const uint8_t *", ffi_t.cast("uintptr_t", job.comment_ptr)) or nil
    local ncomments = job.ncomments
    local comment_lines = job.comment_lines
    local start_lnum = job.start_lnum
    local nrows = job.nrows
    local max_la = job.max_lookahead
    local exp_cols = job.expected_ncols

    begin_job(job)

    local spec_inq, row, pos =
      speculate_start(cls, data, nrows, start_lnum, comment_lines, cbuf, ncomments, q, max_la, exp_cols)
    local prefix_rows = row
    local suffix_start = nrows
    local end_inq = 0
    local uniform = spec_inq == 0 and 1 or 0
    local uniform_nf = -1

    while row < nrows do
      local is_cmt = false
      if comment_lines > 0 and start_lnum + row <= comment_lines then
        is_cmt = true
      elseif ncomments > 0 and data[pos] ~= 0 then
        is_cmt = match_comment_prefixes(data, pos, cbuf, ncomments)
      end

      if is_cmt then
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
        local nf0, inq, next_pos = scan_line(width_cache, data, pos, q, false, 0)
        pos = next_pos
        if not inq then
          if not fold_row_widths(row, 0, 0, nf0) then
            break
          end
          write_row(row, SINGLE_KIND, nf0, 0, 0, TERM_FLAG)
          if uniform_nf == -1 then
            uniform_nf = nf0
          elseif nf0 ~= uniform_nf then
            uniform = 0
          end
          row = row + 1
        else
          uniform = 0
          local crossed
          row, pos, crossed = scan_multiline_record(width_cache, data, pos, q, max_la, nrows, row, nf0)
          if crossed then
            suffix_start = row
            end_inq = 1
            break
          end
          if cur_oom ~= 0 then
            break
          end
        end
      end
    end

    finish_job(uniform, uniform_nf, spec_inq, end_inq, prefix_rows, suffix_start)
  end
end

return M
