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
---   1. Start-State Oracle (csveee-style 2-state record arity speculation)
---   2. 1-pass single-line & in-block multiline CSV scanning
---   3. Tier-1 BMP UTF-8 display width lookup from the shared read-only width table
---   4. Per-block `bmax` / `holders` aggregation and per-line `slow_rows` tracking
---@param ffi_t table Worker-local `ffi` module
---@return fun(job: CsvView.ScanJob)
function M.create_handler(ffi_t)
  local bit_t = require("bit")
  local band, bor, lshift, rshift = bit_t.band, bit_t.bor, bit_t.lshift, bit_t.rshift
  local C_t = ffi_t.C

  -- Fixed Store ABI constants (asserted at module load on the main thread).
  local COMMENT_KIND = 0
  local SINGLE_KIND = 1
  local ML_START_KIND = 2
  local ML_CONT_KIND = 3
  local TERM_FLAG = 1

  ffi_t.cdef("void *realloc(void *ptr, size_t size);")

  local cls = ffi_t.new("uint8_t[256]")
  local last_d, last_q = -1, -1

  ---@param d integer
  ---@param q integer
  local function rebuild_cls(d, q)
    for b = 0, 255 do
      if b == 0 then
        cls[b] = 4
      elseif b == q then
        cls[b] = 2
      elseif b == d then
        cls[b] = 1
      elseif b < 0x20 or b >= 0x7F then
        cls[b] = 3
      else
        cls[b] = 0
      end
    end
    last_d, last_q = d, q
  end

  --- Compute Tier-1 BMP UTF-8 display width from the shared read-only width cache `cw`.
  --- Worker threads cannot call Neovim's main-thread-only `linetabsize_col`, so this table
  --- (pre-warmed by `width.lua`) lets non-ASCII/CJK fields be measured lock-free in parallel.
  --- Returns `>= 0` for exact width, or `-1` if the row requires main-thread resolution (`slow_rows`).
  ---@param cw ffi.cdata*
  ---@param p ffi.cdata*
  ---@param s integer
  ---@param e integer
  ---@return integer
  local function wide_worker(cw, p, s, e)
    local w = 0
    local i = s
    while i < e do
      local b = p[i]
      if b < 0x80 then
        if b < 0x20 or b == 0x7F then
          return -1
        end
        w = w + 1
        i = i + 1
      elseif b >= 0xC2 and b < 0xE0 then
        if i + 1 >= e then
          return -1
        end
        local b1 = p[i + 1]
        if band(b1, 0xC0) ~= 0x80 then
          return -1
        end
        local cp = bor(lshift(band(b, 0x1F), 6), band(b1, 0x3F))
        local v = cw[cp]
        if v == 0 or v == 255 then
          return -1
        end
        w = w + v - 1
        i = i + 2
      elseif b >= 0xE0 and b < 0xF0 then
        if i + 2 >= e then
          return -1
        end
        local b1, b2 = p[i + 1], p[i + 2]
        if band(b1, 0xC0) ~= 0x80 or band(b2, 0xC0) ~= 0x80 then
          return -1
        end
        local cp = bor(lshift(band(b, 0x0F), 12), lshift(band(b1, 0x3F), 6), band(b2, 0x3F))
        if cp < 0x800 or (cp >= 0xD800 and cp <= 0xDFFF) then
          return -1
        end
        local v = cw[cp]
        if v == 0 or v == 255 then
          return -1
        end
        w = w + v - 1
        i = i + 3
      else
        return -1
      end
    end
    return w
  end

  ---@param data ffi.cdata*
  ---@param pos integer
  ---@param cbuf ffi.cdata*?
  ---@param ncomments integer
  ---@return boolean
  local function match_comment_prefixes(data, pos, cbuf, ncomments)
    ---@cast cbuf -nil
    local o = 0
    for _ = 1, ncomments do
      local plen = bor(cbuf[o], lshift(cbuf[o + 1], 8))
      o = o + 2
      local match = true
      for j = 0, plen - 1 do
        local db = data[pos + j]
        if db == 0 or db ~= cbuf[o + j] then
          match = false
          break
        end
      end
      if match then
        return true
      end
      o = o + plen
    end
    return false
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

  --- Structure-only line scan (no width calculation) for the speculative start-state oracle.
  ---@param data ffi.cdata*
  ---@param pos integer
  ---@param q integer
  ---@param inq boolean
  ---@return integer nf
  ---@return boolean inq_out
  ---@return integer next_pos
  local function probe_line_struct(data, pos, q, inq)
    local i = pos
    local nf = 0
    if not inq and data[i] == 0 then
      return 0, false, i + 1
    end
    while true do
      local k = cls[data[i]]
      while k == 0 do
        i = i + 1
        k = cls[data[i]]
      end
      if k == 4 then
        return nf + 1, inq, i + 1
      elseif inq then
        if k == 2 then
          if data[i + 1] == q then
            i = i + 2
          else
            inq = false
            i = i + 1
          end
        else
          i = i + 1
        end
      elseif k == 1 then
        nf = nf + 1
        i = i + 1
      elseif k == 2 then
        inq = true
        i = i + 1
      else
        i = i + 1
      end
    end
  end

  ---@param data ffi.cdata*
  ---@param row integer
  ---@param pos integer
  ---@param nrows integer
  ---@param start_lnum integer
  ---@param comment_lines integer
  ---@param cbuf ffi.cdata*?
  ---@param ncomments integer
  ---@param q integer
  ---@param max_la integer
  ---@param exp_cols integer
  ---@return integer
  local function score_outside(data, row, pos, nrows, start_lnum, comment_lines, cbuf, ncomments, q, max_la, exp_cols)
    local score = 0
    local recs = 0
    while row < nrows and recs < 3 do
      if
        (comment_lines > 0 and start_lnum + row <= comment_lines)
        or (ncomments > 0 and data[pos] ~= 0 and match_comment_prefixes(data, pos, cbuf, ncomments))
      then
        while data[pos] ~= 0 do
          pos = pos + 1
        end
        pos = pos + 1
        row = row + 1
      else
        local nf, inq, npos = probe_line_struct(data, pos, q, false)
        pos = npos
        row = row + 1
        if nf > 0 then
          if not inq then
            recs = recs + 1
            score = score + (nf == exp_cols and 2 or -1)
          else
            local tot_cols = nf
            local depth = 0
            local term = true
            while inq do
              if depth >= max_la or row >= nrows then
                term = false
                break
              end
              local nf_k, still_inq, np = probe_line_struct(data, pos, q, true)
              pos = np
              row = row + 1
              depth = depth + 1
              tot_cols = tot_cols + (nf_k - 1)
              inq = still_inq
            end
            recs = recs + 1
            score = score + ((term and tot_cols == exp_cols) and 2 or -1)
          end
        end
      end
    end
    return score
  end

  --- Speculate initial quote state (`0` = outside quote, `1` = inside quote) via 2-state record arity oracle.
  ---@param data ffi.cdata*
  ---@param nrows integer
  ---@param start_lnum integer
  ---@param comment_lines integer
  ---@param cbuf ffi.cdata*?
  ---@param ncomments integer
  ---@param q integer
  ---@param max_la integer
  ---@param exp_cols integer
  ---@return integer spec_inq
  ---@return integer start_row
  ---@return integer start_pos
  local function speculate_start(data, nrows, start_lnum, comment_lines, cbuf, ncomments, q, max_la, exp_cols)
    if start_lnum == 1 or exp_cols <= 0 then
      return 0, 0, 0
    end
    local is_cmt0 = (comment_lines > 0 and start_lnum <= comment_lines)
      or (ncomments > 0 and data[0] ~= 0 and match_comment_prefixes(data, 0, cbuf, ncomments))
    if not is_cmt0 then
      local nf0, inq0 = probe_line_struct(data, 0, q, false)
      if not inq0 and nf0 == exp_cols then
        return 0, 0, 0
      end
    end

    local s0 = score_outside(data, 0, 0, nrows, start_lnum, comment_lines, cbuf, ncomments, q, max_la, exp_cols)
    local r, p, inq = 0, 0, true
    while r < nrows and r <= max_la do
      local _, still_inq, np = probe_line_struct(data, p, q, true)
      p = np
      r = r + 1
      if not still_inq then
        inq = false
        break
      end
    end
    if inq then
      return 0, 0, 0
    end
    local s1 = score_outside(data, r, p, nrows, start_lnum, comment_lines, cbuf, ncomments, q, max_la, exp_cols)
    if s1 > s0 then
      return 1, r, p
    end
    return 0, 0, 0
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

  ---@param cw ffi.cdata*
  ---@param data ffi.cdata*
  ---@param pos integer
  ---@param q integer
  ---@param inq boolean
  ---@param w_off integer
  ---@return integer nf
  ---@return boolean inq_out
  ---@return integer next_pos
  local function scan_line_into_ml(cw, data, pos, q, inq, w_off)
    local i = pos
    local s = pos
    local hi = false
    local nf = 0
    while true do
      local k = cls[data[i]]
      while k == 0 do
        i = i + 1
        k = cls[data[i]]
      end
      if k == 4 then
        break
      elseif inq then
        if k == 2 then
          if data[i + 1] == q then
            i = i + 2
          else
            inq = false
            i = i + 1
          end
        else
          if k == 3 then
            hi = true
          end
          i = i + 1
        end
      elseif k == 1 then
        local idx = w_off + nf
        if idx >= ml_cap then
          ensure_ml(idx + 1)
        end
        ml_w[idx] = hi and wide_worker(cw, data, s, i) or (i - s)
        nf = nf + 1
        i = i + 1
        s = i
        hi = false
      elseif k == 2 then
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
    ml_w[idx] = hi and wide_worker(cw, data, s, i) or (i - s)
    nf = nf + 1
    return nf, inq, i + 1
  end

  ---@param job CsvView.ScanJob
  return function(job)
    local d, q = job.delim, job.quote
    if d ~= last_d or q ~= last_q then
      rebuild_cls(d, q)
    end

    local cw = ffi_t.cast("const uint8_t *", ffi_t.cast("uintptr_t", job.cw_ptr))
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
    local nf_arr = job.nf
    local aux_arr = job.aux
    local skip_arr = job.skipped
    local kind_arr = job.kind
    local flag_arr = job.flags

    for c = 0, bmax_cap - 1 do
      bmax[c] = -1
    end
    for w = 0, 31 do
      holders[w] = 0
    end

    local spec_inq, row, pos =
      speculate_start(data, nrows, start_lnum, comment_lines, cbuf, ncomments, q, max_la, exp_cols)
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
        kind_arr[row] = COMMENT_KIND
        nf_arr[row] = 0
        aux_arr[row] = 0
        skip_arr[row] = 0
        flag_arr[row] = 0
        uniform = 0
        while data[pos] ~= 0 do
          pos = pos + 1
        end
        pos = pos + 1
        row = row + 1
      elseif data[pos] == 0 then
        kind_arr[row] = SINGLE_KIND
        nf_arr[row] = 0
        aux_arr[row] = 0
        skip_arr[row] = 0
        flag_arr[row] = TERM_FLAG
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
          while k == 0 do
            i = i + 1
            k = cls[data[i]]
          end
          if k == 4 then
            break
          elseif inq then
            if k == 2 then
              if data[i + 1] == q then
                i = i + 2
              else
                inq = false
                i = i + 1
              end
            else
              if k == 3 then
                hi = true
              end
              i = i + 1
            end
          elseif k == 1 then
            local w = hi and wide_worker(cw, data, s, i) or (i - s)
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
          elseif k == 2 then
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
        local w = hi and wide_worker(cw, data, s, i) or (i - s)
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
            local wi = rshift(row, 5)
            holders[wi] = bor(holders[wi], lshift(1, band(row, 31)))
          end
          if row_slow then
            slow_rows[slow_count] = row
            slow_count = slow_count + 1
          end
          kind_arr[row] = SINGLE_KIND
          nf_arr[row] = nf0
          aux_arr[row] = 0
          skip_arr[row] = 0
          flag_arr[row] = TERM_FLAG
          if uniform_nf == -1 then
            uniform_nf = nf0
          elseif nf0 ~= uniform_nf then
            uniform = 0
          end
          row = row + 1
        else
          uniform = 0
          local rec_start = row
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
            local nf_k, still_inq, np = scan_line_into_ml(cw, data, pos, q, true, w_used)
            pos = np
            ml_nf[rel] = nf_k
            w_used = w_used + nf_k
            if not still_inq then
              break
            end
          end

          if crossed then
            suffix_start = rec_start
            end_inq = 1
            break
          end

          -- Commit rec_start (widths already folded above; mark holder/slow now that record didn't cross)
          if is_holder then
            local wi = rshift(rec_start, 5)
            holders[wi] = bor(holders[wi], lshift(1, band(rec_start, 31)))
          end
          if row_slow then
            slow_rows[slow_count] = rec_start
            slow_count = slow_count + 1
          end
          local fl = terminated and TERM_FLAG or 0
          kind_arr[rec_start] = rel > 0 and ML_START_KIND or SINGLE_KIND
          nf_arr[rec_start] = nf0
          aux_arr[rec_start] = rel
          skip_arr[rec_start] = 0
          flag_arr[rec_start] = fl

          local w_off = 0
          local sk = nf0 > 1 and (nf0 - 1) or 0
          for k = 1, rel do
            local rcur = rec_start + k
            local rnf = ml_nf[k]
            kind_arr[rcur] = ML_CONT_KIND
            nf_arr[rcur] = rnf
            aux_arr[rcur] = k
            skip_arr[rcur] = sk
            flag_arr[rcur] = fl
            if rnf > 0 then
              local max_col = sk + rnf
              if max_col > bmax_cap then
                bmax, bmax_cap = grow_bmax(job, max_col - 1)
                if bmax == nil then
                  oom = 1
                  break
                end
              end
              if max_col > nc then
                nc = max_col
              end
              local c_holder = false
              local c_slow = false
              for j = 0, rnf - 1 do
                local cw_v = ml_w[w_off + j]
                if cw_v >= 0 then
                  local c_cur = bmax[sk + j]
                  if cw_v >= c_cur then
                    if cw_v > c_cur then
                      bmax[sk + j] = cw_v
                    end
                    c_holder = true
                  end
                else
                  c_slow = true
                end
              end
              if c_holder then
                local wi = rshift(rcur, 5)
                holders[wi] = bor(holders[wi], lshift(1, band(rcur, 31)))
              end
              if c_slow then
                slow_rows[slow_count] = rcur
                slow_count = slow_count + 1
              end
            end
            w_off = w_off + rnf
            sk = sk + (rnf > 1 and (rnf - 1) or 0)
          end
          if oom ~= 0 then
            break
          end
          row = rec_start + rel + 1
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
