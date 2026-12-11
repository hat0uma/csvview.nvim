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
--- Returns a per-job handler `process(job)` that performs:
---   1. Start-State Oracle (`csvview.scan_oracle`)
---   2. 1-pass single-line & in-block multiline CSV scanning
---   3. Tier-1 BMP UTF-8 display width lookup from the shared read-only width table
---   4. Per-block `bmax` / `holders` aggregation and per-line `slow_rows` tracking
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

  --- Record a row's structural metadata into the job's output arrays.
  ---@param job CsvView.ScanJob
  ---@param row integer
  ---@param kind integer
  ---@param nf integer
  ---@param aux integer
  ---@param skipped integer
  ---@param flags integer
  local function write_row(job, row, kind, nf, aux, skipped, flags)
    job.kind[row] = kind
    job.nf[row] = nf
    job.aux[row] = aux
    job.skipped[row] = skipped
    job.flags[row] = flags
  end

  --- Mark `row` (0-based within block) in the 1024-bit holder bitset.
  ---@param holders ffi.cdata*
  ---@param row integer
  local function mark_holder(holders, row)
    local wi = rshift(row, 5)
    holders[wi] = bor(holders[wi], lshift(1, band(row, 31)))
  end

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

  ---@param job CsvView.ScanJob
  ---@param need integer
  ---@return ffi.cdata*? bmax
  ---@return integer cap
  local function grow_bmax(job, need)
    local cap = job.bmax_cap
    local ncap = cap > 0 and cap or 64
    while ncap <= need do
      ncap = ncap * 2
    end
    local old_ptr = ffi_t.cast("void *", ffi_t.cast("uintptr_t", job.bmax_ptr))
    local new_ptr = C_t.realloc(old_ptr, ncap * 4)
    if new_ptr == nil then
      return nil, cap
    end
    local typed = ffi_t.cast("int32_t *", new_ptr)
    for c = cap, ncap - 1 do
      typed[c] = -1
    end
    job.bmax_ptr = ffi_t.cast("uint64_t", ffi_t.cast("uintptr_t", new_ptr))
    job.bmax_cap = ncap
    return typed, ncap
  end

  -- Reusable per-worker scratch arrays for continuation lines of multiline records.
  local ml_cap = 256
  local ml_w = ffi_t.new("int32_t[?]", ml_cap)
  local ml_nf = ffi_t.new("uint32_t[?]", 1024)

  ---@param need integer
  local function ensure_ml(need)
    if need > ml_cap then
      while need > ml_cap do
        ml_cap = ml_cap * 2
      end
      local gw = ffi_t.new("int32_t[?]", ml_cap)
      ffi_t.copy(gw, ml_w, ffi_t.sizeof(ml_w))
      ml_w = gw
    end
  end

  ---@param width_cache ffi.cdata*
  ---@param data ffi.cdata*
  ---@param pos integer
  ---@param q integer
  ---@param inq boolean
  ---@param w_off integer
  ---@return integer nf
  ---@return boolean inq_out
  ---@return integer next_pos
  local function scan_line_into_ml(width_cache, data, pos, q, inq, w_off)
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
        if idx >= ml_cap then
          ensure_ml(idx + 1)
        end
        ml_w[idx] = hi and wide_worker(width_cache, data, s, i) or (i - s)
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
    if idx >= ml_cap then
      ensure_ml(idx + 1)
    end
    ml_w[idx] = hi and wide_worker(width_cache, data, s, i) or (i - s)
    nf = nf + 1
    return nf, inq, i + 1
  end

  --- Scan continuation lines of an open-quote multiline record starting at `rec_start`,
  --- fold continuation widths into `bmax`, and commit metadata for all lines in the record.
  --- If the record crosses past `nrows`, returns `crossed = true` without marking `rec_start`
  --- in `holders`/`slow_rows` so the main-thread boundary reconciler can stitch it cleanly.
  ---@param job CsvView.ScanJob
  ---@param width_cache ffi.cdata*
  ---@param data ffi.cdata*
  ---@param pos integer
  ---@param q integer
  ---@param max_la integer
  ---@param nrows integer
  ---@param rec_start integer
  ---@param nf0 integer
  ---@param is_holder boolean
  ---@param row_slow boolean
  ---@param bmax ffi.cdata*
  ---@param bmax_cap integer
  ---@param nc integer
  ---@param slow_count integer
  ---@return integer next_row
  ---@return integer next_pos
  ---@return ffi.cdata* bmax
  ---@return integer bmax_cap
  ---@return integer nc
  ---@return integer slow_count
  ---@return boolean crossed
  ---@return integer oom
  local function scan_multiline_record(
    job,
    width_cache,
    data,
    pos,
    q,
    max_la,
    nrows,
    rec_start,
    nf0,
    is_holder,
    row_slow,
    bmax,
    bmax_cap,
    nc,
    slow_count
  )
    local holders = job.holders
    local slow_rows = job.slow_rows

    ml_nf[0] = nf0
    local w_used = 0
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
      local nf_k, still_inq, np = scan_line_into_ml(width_cache, data, pos, q, true, w_used)
      pos = np
      ml_nf[rel] = nf_k
      w_used = w_used + nf_k
      if not still_inq then
        break
      end
    end

    if crossed then
      return rec_start, pos, bmax, bmax_cap, nc, slow_count, true, 0
    end

    -- Commit rec_start (widths already folded in caller; mark holder/slow now that record didn't cross)
    if is_holder then
      mark_holder(holders, rec_start)
    end
    if row_slow then
      slow_rows[slow_count] = rec_start
      slow_count = slow_count + 1
    end
    local fl = terminated and TERM_FLAG or 0
    write_row(job, rec_start, rel > 0 and ML_START_KIND or SINGLE_KIND, nf0, rel, 0, fl)

    local w_off = 0
    local sk = nf0 > 1 and (nf0 - 1) or 0
    for k = 1, rel do
      local rcur = rec_start + k
      local rnf = ml_nf[k]
      write_row(job, rcur, ML_CONT_KIND, rnf, k, sk, fl)
      if rnf > 0 then
        local max_col = sk + rnf
        if max_col > bmax_cap then
          local grown, new_cap = grow_bmax(job, max_col - 1)
          if grown == nil then
            return rec_start + rel + 1, pos, bmax, bmax_cap, nc, slow_count, false, 1
          end
          bmax, bmax_cap = grown, new_cap
        end
        if max_col > nc then
          nc = max_col
        end
        local c_holder = false
        local c_slow = false
        for j = 0, rnf - 1 do
          local w_val = ml_w[w_off + j]
          if w_val >= 0 then
            local c_cur = bmax[sk + j]
            if w_val >= c_cur then
              if w_val > c_cur then
                bmax[sk + j] = w_val
              end
              c_holder = true
            end
          else
            c_slow = true
          end
        end
        if c_holder then
          mark_holder(holders, rcur)
        end
        if c_slow then
          slow_rows[slow_count] = rcur
          slow_count = slow_count + 1
        end
      end
      w_off = w_off + rnf
      sk = sk + (rnf > 1 and (rnf - 1) or 0)
    end

    return rec_start + rel + 1, pos, bmax, bmax_cap, nc, slow_count, false, 0
  end

  ---@param job CsvView.ScanJob
  return function(job)
    local d, q = job.delim, job.quote
    if d ~= last_d or q ~= last_q then
      fill_cls(cls, d, q)
      last_d, last_q = d, q
    end

    local width_cache = ffi_t.cast("const uint8_t *", ffi_t.cast("uintptr_t", job.cw_ptr))
    local data = ffi_t.cast("const uint8_t *", ffi_t.cast("uintptr_t", job.data_ptr))
    local bmax = ffi_t.cast("int32_t *", ffi_t.cast("uintptr_t", job.bmax_ptr))
    local bmax_cap = job.bmax_cap
    local cbuf = job.ncomments > 0 and ffi_t.cast("const uint8_t *", ffi_t.cast("uintptr_t", job.comment_ptr)) or nil
    local ncomments = job.ncomments
    local comment_lines = job.comment_lines
    local start_lnum = job.start_lnum
    local nrows = job.nrows
    local max_la = job.max_lookahead
    local exp_cols = job.expected_ncols
    local holders = job.holders
    local slow_rows = job.slow_rows

    for c = 0, bmax_cap - 1 do
      bmax[c] = -1
    end
    for w = 0, 31 do
      holders[w] = 0
    end

    local spec_inq, row, pos =
      speculate_start(cls, data, nrows, start_lnum, comment_lines, cbuf, ncomments, q, max_la, exp_cols)
    local prefix_rows = row
    local suffix_start = nrows
    local end_inq = 0
    local nc = 0
    local uniform = spec_inq == 0 and 1 or 0
    local uniform_nf = -1
    local slow_count = 0
    local oom = 0

    while row < nrows do
      local is_cmt = false
      if comment_lines > 0 and start_lnum + row <= comment_lines then
        is_cmt = true
      elseif ncomments > 0 and data[pos] ~= 0 then
        is_cmt = match_comment_prefixes(data, pos, cbuf, ncomments)
      end

      if is_cmt then
        write_row(job, row, COMMENT_KIND, 0, 0, 0, 0)
        uniform = 0
        while data[pos] ~= 0 do
          pos = pos + 1
        end
        pos = pos + 1
        row = row + 1
      elseif data[pos] == 0 then
        write_row(job, row, SINGLE_KIND, 0, 0, 0, TERM_FLAG)
        uniform = 0
        pos = pos + 1
        row = row + 1
      else
        -- Fast 1-pass inline scan for line `row` (avoids ml_w buffering for single-line rows).
        local col = 0
        local s = pos
        local i = pos
        local hi = false
        local inq = false
        local is_holder = false
        local row_slow = false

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
            local w = hi and wide_worker(width_cache, data, s, i) or (i - s)
            if col >= bmax_cap then
              bmax, bmax_cap = grow_bmax(job, col)
              if bmax == nil then
                oom = 1
                break
              end
            end
            if w >= 0 then
              local cur = bmax[col]
              if w >= cur then
                if w > cur then
                  bmax[col] = w
                end
                is_holder = true
              end
            else
              row_slow = true
            end
            col = col + 1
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

        if oom ~= 0 then
          break
        end

        -- Finalize last field on this line
        local w = hi and wide_worker(width_cache, data, s, i) or (i - s)
        if col >= bmax_cap then
          bmax, bmax_cap = grow_bmax(job, col)
          if bmax == nil then
            oom = 1
            break
          end
        end
        if w >= 0 then
          local cur = bmax[col]
          if w >= cur then
            if w > cur then
              bmax[col] = w
            end
            is_holder = true
          end
        else
          row_slow = true
        end

        local nf0 = col + 1
        if nf0 > nc then
          nc = nf0
        end
        pos = i + 1

        if not inq then
          if is_holder then
            mark_holder(holders, row)
          end
          if row_slow then
            slow_rows[slow_count] = row
            slow_count = slow_count + 1
          end
          write_row(job, row, SINGLE_KIND, nf0, 0, 0, TERM_FLAG)
          if uniform_nf == -1 then
            uniform_nf = nf0
          elseif nf0 ~= uniform_nf then
            uniform = 0
          end
          row = row + 1
        else
          uniform = 0
          local crossed
          row, pos, bmax, bmax_cap, nc, slow_count, crossed, oom = scan_multiline_record(
            job,
            width_cache,
            data,
            pos,
            q,
            max_la,
            nrows,
            row,
            nf0,
            is_holder,
            row_slow,
            bmax,
            bmax_cap,
            nc,
            slow_count
          )
          if crossed then
            suffix_start = row
            end_inq = 1
            break
          end
          if oom ~= 0 then
            break
          end
        end
      end
    end

    job.nc = nc
    job.uniform = (uniform ~= 0 and uniform_nf >= 0 and end_inq == 0) and 1 or 0
    job.uniform_nf = uniform_nf >= 0 and uniform_nf or 0
    job.spec_inq = spec_inq
    job.end_inq = end_inq
    job.prefix_rows = prefix_rows
    job.suffix_start = suffix_start
    job.slow_count = slow_count
    job.oom = oom
  end
end

return M
