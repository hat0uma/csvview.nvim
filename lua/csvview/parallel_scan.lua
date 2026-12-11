local ScanWorker = require("csvview.scan_worker")
local Store = require("csvview.store")
local WorkerPool = require("csvview.worker_pool")
local buf_reader = require("csvview.buf_reader")
local ffi = require("ffi")
local width_mod = require("csvview.width")

local C = ffi.C
local CAP = Store.CAP
local COMMENT, SINGLE, ML_CONT = Store.COMMENT, Store.SINGLE, Store.ML_CONT
local PLACEHOLDER = Store.PLACEHOLDER
local ensure_bmax = Store.ensure_bmax
local holder_set = Store.holder_set
local materialize_block = Store.materialize_block
local reset_block_bmax = Store.reset_block_bmax
local ptr_to_u64 = WorkerPool.ptr_to_u64
local uv = vim.uv

local INITIAL_SLOT_CAP = CAP * 256
local INITIAL_BMAX_CAP = 64

-- Keep a strong module reference so LuaJIT GC cannot collect the shared width table while workers exist.
local width_table_ref = width_mod.table
local ml_get_buf = buf_reader.get_fn
local ml_get_buf_len = buf_reader.len_fn

pcall(
  ffi.cdef,
  [[
  void *malloc(size_t size);
  void *realloc(void *ptr, size_t size);
  void free(void *ptr);
  void *memchr(const void *s, int c, size_t n);
]]
)

---@class CsvView.ParallelScan.SlotBuffers
---@field data ffi.cdata*? uint8_t* packed NUL-terminated line buffer
---@field cap integer allocated byte capacity of `data`

---@class CsvView.ParallelScan.ReconcileState
---@field spec_inq table<integer, integer> 0-based bidx -> speculated start quote state (0 or 1)
---@field end_inq table<integer, integer> 0-based bidx -> ending quote state (0 or 1)
---@field prefix_rows table<integer, integer> 0-based bidx -> number of leading lines belonging to open quote
---@field suffix_start table<integer, integer> 0-based bidx -> first row index of trailing cross-block record
---@field force_repair table<integer, boolean> 0-based bidx -> true if block must be scanned on main thread
---@field slow_rows table<integer, integer[]> 0-based bidx -> 0-based row slots requiring main-thread width scan

local M = {
  available = WorkerPool.available,
  min_lines = CAP * 4,
}

---@type CsvView.WorkerPool<CsvView.ScanJob>?
local pool = nil
---@type table<integer, CsvView.ParallelScan.SlotBuffers>
local slot_bufs = {}

local function shutdown_pool()
  if pool then
    pool:shutdown()
    pool = nil
  end
  slot_bufs = {}
end

---@param workers integer?
---@return integer
local function resolve_worker_count(workers)
  if workers ~= nil then
    local n = math.floor(workers)
    if n <= 0 then
      return 0
    end
    return math.min(16, n)
  end
  local cpus = (uv.available_parallelism and uv.available_parallelism()) or 4
  return math.max(2, math.min(8, cpus - 1))
end

---@return string
local function resolve_worker_package_path()
  local files = vim.api.nvim_get_runtime_file("lua/csvview/utf8.lua", false)
  if files and files[1] then
    local lua_root = files[1]:gsub("[/\\]csvview[/\\]utf8%.lua$", "")
    return lua_root .. "/?.lua;" .. lua_root .. "/?/init.lua"
  end
  return package.path
end

---@param nworkers integer
---@return CsvView.WorkerPool<CsvView.ScanJob>?
local function ensure_pool(nworkers)
  if pool and pool:worker_count() == nworkers then
    return pool
  end
  if pool then
    shutdown_pool()
  end

  local cw_u64 = ptr_to_u64(width_table_ref)
  local new_bufs = {} ---@type table<integer, CsvView.ParallelScan.SlotBuffers>
  local p = WorkerPool.new({
    workers = nworkers,
    job_cdef = ScanWorker.JOB_CDEF,
    job_type = ScanWorker.JOB_TYPE,
    worker_factory = ScanWorker.create_handler,
    package_path = resolve_worker_package_path(),
    ---@param slot CsvView.WorkerSlot<CsvView.ScanJob>
    on_slot_init = function(slot)
      local data = C.malloc(INITIAL_SLOT_CAP)
      local bmax = C.malloc(INITIAL_BMAX_CAP * 4)
      if data == nil or bmax == nil then
        if data ~= nil then
          C.free(data)
        end
        if bmax ~= nil then
          C.free(bmax)
        end
        error("malloc failed")
      end
      local typed_data = ffi.cast("uint8_t *", data)
      new_bufs[slot.id] = { data = typed_data, cap = INITIAL_SLOT_CAP }
      slot.job.cw_ptr = cw_u64
      slot.job.data_ptr = ptr_to_u64(typed_data)
      slot.job.data_cap = INITIAL_SLOT_CAP
      slot.job.bmax_ptr = ptr_to_u64(bmax)
      slot.job.bmax_cap = INITIAL_BMAX_CAP
    end,
    ---@param slot CsvView.WorkerSlot<CsvView.ScanJob>
    on_slot_free = function(slot)
      local sb = new_bufs[slot.id]
      if sb and sb.data ~= nil then
        C.free(sb.data)
        sb.data = nil
      end
      if slot.job.bmax_ptr ~= 0 then
        C.free(ffi.cast("void *", ffi.cast("uintptr_t", slot.job.bmax_ptr)))
        slot.job.bmax_ptr = 0
      end
    end,
  })
  if not p then
    M.available = false
    return nil
  end
  pool = p
  slot_bufs = new_bufs
  return pool
end

---@param slot CsvView.WorkerSlot<CsvView.ScanJob>
---@param need integer
---@return ffi.cdata*?
local function ensure_slot_data_cap(slot, need)
  local sb = slot_bufs[slot.id]
  if need <= sb.cap then
    return sb.data
  end
  local ncap = sb.cap
  while ncap < need do
    ncap = ncap * 2
  end
  local grown = C.realloc(sb.data, ncap)
  if grown == nil then
    return nil
  end
  local typed = ffi.cast("uint8_t *", grown)
  sb.data = typed
  sb.cap = ncap
  slot.job.data_ptr = ptr_to_u64(typed)
  slot.job.data_cap = ncap
  return typed
end

---@param scanner CsvView.Scanner
---@return ffi.cdata*? buf
---@return integer ncomments `-1` on allocation failure
local function pack_comment_prefixes(scanner)
  local nc = scanner._ncomments
  if nc == 0 then
    return nil, 0
  end
  local prefixes = scanner._comment_prefixes
  local total = 0
  for k = 1, nc do
    total = total + 2 + #prefixes[k]
  end
  local raw = C.malloc(total)
  if raw == nil then
    return nil, -1
  end
  local buf = ffi.cast("uint8_t *", raw)
  local o = 0
  for k = 1, nc do
    local pfx = prefixes[k]
    local plen = #pfx
    buf[o] = plen % 256
    buf[o + 1] = math.floor(plen / 256)
    o = o + 2
    ffi.copy(buf + o, pfx, plen)
    o = o + plen
  end
  return buf, nc
end

--- Infer the typical logical column count from the first non-comment, non-empty record.
---@param scanner CsvView.Scanner
---@param bptr ffi.cdata*?
---@param total_lines integer
---@return integer
local function infer_expected_ncols(scanner, bptr, total_lines)
  local limit = math.min(64, total_lines)
  local lnum = 1
  while lnum <= limit do
    local lp, ln, from_ml = scanner:_get_line_ptr(lnum, bptr)
    if lp == nil then
      return 0
    end
    if ln > 0 and not scanner:is_comment_ptr(lnum, lp, ln) then
      local nf, open_q = scanner:_scan_line_collect(lp, ln, from_ml, false, 0)
      local tot = nf
      local depth = 0
      local max_la = scanner._max_lookahead
      while open_q and depth < max_la and lnum < total_lines do
        lnum = lnum + 1
        depth = depth + 1
        local np, nn, nml = scanner:_get_line_ptr(lnum, bptr)
        if np == nil then
          break
        end
        local nf_k, still_q = scanner:_scan_line_collect(np, nn, nml, true, 0)
        tot = tot + (nf_k > 1 and (nf_k - 1) or 0)
        open_q = still_q
      end
      return tot
    end
    lnum = lnum + 1
  end
  return 0
end

--- Pre-warm the BMP width table on the first slice (up to 256 lines) and learn expected column count.
---@param scanner CsvView.Scanner
---@param bptr ffi.cdata*?
---@param nrows integer
---@param total_lines integer
local function prewarm_first_slice(scanner, bptr, nrows, total_lines)
  local pre_n = math.min(256, nrows)
  if bptr ~= nil and ml_get_buf ~= nil and ml_get_buf_len ~= nil then
    for r = 0, pre_n - 1 do
      local lp = ml_get_buf(bptr, 1 + r)
      local ln = ml_get_buf_len(bptr, 1 + r)
      if lp ~= nil and ln > 0 then
        width_mod.prewarm_ptr(lp, ln)
      end
    end
  else
    local pre_lines = vim.api.nvim_buf_get_lines(scanner._bufnr, 0, pre_n, false)
    for r = 1, #pre_lines do
      local s = pre_lines[r]
      if #s > 0 then
        width_mod.prewarm_ptr(ffi.cast("const uint8_t *", s), #s)
      end
    end
  end
  scanner._expected_ncols = infer_expected_ncols(scanner, bptr, total_lines)
end

--- Pack one block of up to `Store.CAP` lines into `slot`'s shared line buffer and populate job inputs.
--- Returns `false` if the block could not be packed (OOM or embedded NUL in Lua string) and must be repaired.
---@param slot CsvView.WorkerSlot<CsvView.ScanJob>
---@param scanner CsvView.Scanner
---@param bptr ffi.cdata*?
---@param start_lnum integer
---@param nrows integer
---@param bidx integer 0-based block index within this slice
---@param cbuf_u64 ffi.cdata*
---@param ncomments integer
---@param expected_ncols integer
---@return boolean packed
local function prepare_block_job(slot, scanner, bptr, start_lnum, nrows, bidx, cbuf_u64, ncomments, expected_ncols)
  local blk_start = start_lnum + bidx * CAP
  local bn = math.min(CAP, nrows - bidx * CAP)
  local sb = slot_bufs[slot.id]
  local dst = sb.data
  if dst == nil then
    return false
  end
  local cap = sb.cap
  local used = 0

  if bptr ~= nil and ml_get_buf ~= nil and ml_get_buf_len ~= nil then
    for r = 0, bn - 1 do
      local lnum = blk_start + r
      local lp = ml_get_buf(bptr, lnum)
      local ln = ml_get_buf_len(bptr, lnum)
      local need = used + ln + 1
      if need > cap then
        local grown = ensure_slot_data_cap(slot, need)
        if grown == nil then
          return false
        end
        dst = grown
        cap = sb.cap
      end
      ffi.copy(dst + used, lp, ln + 1)
      used = need
    end
  else
    local chunk = vim.api.nvim_buf_get_lines(scanner._bufnr, blk_start - 1, blk_start - 1 + bn, false)
    for r = 1, bn do
      local str = chunk[r] or ""
      local ln = #str
      if ln > 0 and C.memchr(str, 0, ln) ~= nil then
        -- Embedded NUL in Lua string cannot use NUL-sentinel worker; repair block via exact Scanner.
        return false
      end
      local need = used + ln + 1
      if need > cap then
        local grown = ensure_slot_data_cap(slot, need)
        if grown == nil then
          return false
        end
        dst = grown
        cap = sb.cap
      end
      ffi.copy(dst + used, str, ln)
      dst[used + ln] = 0
      used = need
    end
  end

  local j = slot.job
  j.nrows = bn
  j.start_lnum = blk_start
  j.comment_lines = scanner._comment_lines or 0
  j.comment_ptr = cbuf_u64
  j.ncomments = ncomments
  j.block_idx = bidx
  j.max_lookahead = scanner._max_lookahead
  j.expected_ncols = expected_ncols
  j.delim = scanner._delim_first
  j.quote = scanner._quote_byte
  return true
end

--- Commit a completed worker block directly into `store.blocks` and record metadata for boundary reconciliation.
---@param slot CsvView.WorkerSlot<CsvView.ScanJob>
---@param store CsvView.Store
---@param first_bidx integer 1-based Store block index of `bidx = 0`
---@param state CsvView.ParallelScan.ReconcileState
local function harvest_block(slot, store, first_bidx, state)
  local j = slot.job
  local bidx = j.block_idx
  state.spec_inq[bidx] = j.spec_inq
  state.end_inq[bidx] = j.end_inq
  state.prefix_rows[bidx] = j.prefix_rows
  state.suffix_start[bidx] = j.suffix_start
  if j.oom ~= 0 then
    state.force_repair[bidx] = true
    return
  end

  local block = store.blocks[first_bidx + bidx]
  local nc = j.nc
  if nc > 0 then
    ensure_bmax(block, nc)
    local bmax_src = ffi.cast("const int32_t *", ffi.cast("uintptr_t", j.bmax_ptr))
    ffi.copy(block.bmax, bmax_src, nc * 4)
  end
  block.bnc = nc
  ffi.copy(block.holders, j.holders, 128)
  block.stale = false
  block.all_placeholder = false

  if j.uniform ~= 0 then
    block.uniform_nf = j.uniform_nf
    block.lines = nil
    block.ncont = 0
    block.ncomment = 0
  else
    block.uniform_nf = nil
    local lines = materialize_block(block)
    local pfx, sfx = j.prefix_rows, j.suffix_start
    local nf_a, aux_a, sk_a, k_a, fl_a = j.nf, j.aux, j.skipped, j.kind, j.flags
    local bn = block.n
    local ncont = 0
    local ncomment = 0
    for r = pfx, sfx - 1 do
      local k = k_a[r]
      local l = lines[r]
      l.nf = nf_a[r]
      l.aux = aux_a[r]
      l.skipped = sk_a[r]
      l.kind = k
      l.flags = fl_a[r]
      if k == ML_CONT then
        ncont = ncont + 1
      elseif k == COMMENT then
        ncomment = ncomment + 1
      end
    end
    for r = 0, pfx - 1 do
      local l = lines[r]
      l.nf, l.aux, l.skipped, l.kind, l.flags = 0, 0, 0, SINGLE, PLACEHOLDER
    end
    for r = sfx, bn - 1 do
      local l = lines[r]
      l.nf, l.aux, l.skipped, l.kind, l.flags = 0, 0, 0, SINGLE, PLACEHOLDER
    end
    block.ncont = ncont
    block.ncomment = ncomment
    if ncont > 0 or ncomment > 0 then
      store.ncont = store.ncont + ncont
      store.ncomment = store.ncomment + ncomment
      store:_dirty(first_bidx + bidx)
    end
  end

  local sc = j.slow_count
  if sc > 0 then
    local list = {}
    local sr = j.slow_rows
    for k = 0, sc - 1 do
      list[k + 1] = sr[k]
    end
    state.slow_rows[bidx] = list
  end
end

--- Reset a mis-speculated worker block back to untouched placeholders before re-parsing on the main thread.
---@param store CsvView.Store
---@param store_bidx integer 1-based block index in `store.blocks`
local function reset_speculated_block(store, store_bidx)
  local block = store.blocks[store_bidx]
  if block.ncont > 0 or block.ncomment > 0 then
    store.ncont = store.ncont - block.ncont
    store.ncomment = store.ncomment - block.ncomment
    block.ncont = 0
    block.ncomment = 0
    store:_dirty(store_bidx)
  end
  block.lines = nil
  block.uniform_nf = nil
  block.all_placeholder = true
  reset_block_bmax(block)
end

--- Compute exact display widths on the main thread for rows flagged in `slow_rows` and fold into `block.bmax`.
---@param scanner CsvView.Scanner
---@param block table
---@param blk_start integer 1-based first line number of `block`
---@param rows integer[]? 0-based row indices within `block`
---@param bptr ffi.cdata*?
local function fold_slow_rows(scanner, block, blk_start, rows, bptr)
  if not rows then
    return
  end
  local lines = block.lines
  for k = 1, #rows do
    local slot = rows[k]
    local kind, skipped
    if block.uniform_nf ~= nil then
      kind, skipped = SINGLE, 0
    else
      local line = lines[slot]
      kind, skipped = line.kind, line.skipped
    end
    local lp, ln, from_ml = scanner:_get_line_ptr(blk_start + slot, bptr)
    if lp ~= nil then
      local nf = scanner:_scan_line_collect(lp, ln, from_ml, kind == ML_CONT, 0)
      local widths = scanner._ml_widths
      local max_col = skipped + nf
      if max_col > block.bmax_cap then
        ensure_bmax(block, max_col)
      end
      if max_col > block.bnc then
        block.bnc = max_col
      end
      local bmax = block.bmax
      local is_holder = false
      for j = 0, nf - 1 do
        local col0 = skipped + j
        local w = widths[j]
        local cur = bmax[col0]
        if w >= cur then
          if w > cur then
            bmax[col0] = w
          end
          is_holder = true
        end
      end
      if is_holder then
        holder_set(block, slot)
      end
    end
  end
end

--- Scan `[from_lnum, to_lnum]` sequentially via `Scanner:scan_record` and return the final committed line number.
---@param scanner CsvView.Scanner
---@param store CsvView.Store
---@param bptr ffi.cdata*?
---@param from_lnum integer
---@param to_lnum integer
---@param total_lines integer
---@return integer last_lnum
local function repair_lines(scanner, store, bptr, from_lnum, to_lnum, total_lines)
  local cur = from_lnum
  while cur <= to_lnum do
    cur = scanner:scan_record(cur, total_lines, store, bptr) + 1
  end
  return cur - 1
end

--- Reconcile speculative block boundaries in file order, stitching cross-block multiline records,
--- recovering from mis-speculations or `max_lookahead` truncations, and resolving `slow_rows`.
---@param scanner CsvView.Scanner
---@param store CsvView.Store
---@param bptr ffi.cdata*?
---@param first_bidx integer 1-based Store block index of `bidx = 0`
---@param start_lnum integer
---@param nrows integer
---@param nblocks integer
---@param total_lines integer
---@param state CsvView.ParallelScan.ReconcileState
---@return integer scanned_lines
---@return boolean mostly_missed
local function reconcile_boundaries(scanner, store, bptr, first_bidx, start_lnum, nrows, nblocks, total_lines, state)
  local blocks = store.blocks
  local slice_end = start_lnum + nrows - 1
  local repaired_end = start_lnum - 1
  local prev_open_start = nil ---@type integer?
  local misses = 0

  for bidx = 0, nblocks - 1 do
    local store_bidx = first_bidx + bidx
    local block = blocks[store_bidx]
    local blk_start = start_lnum + bidx * CAP
    local blk_end = math.min(slice_end, blk_start + CAP - 1)
    local need_open = prev_open_start ~= nil
    local guessed_open = state.spec_inq[bidx] == 1
    local next_open = state.end_inq[bidx] == 1 and (blk_start + state.suffix_start[bidx]) or nil

    if state.force_repair[bidx] then
      misses = misses + 1
      local from = prev_open_start or math.max(blk_start, repaired_end + 1)
      repaired_end = repair_lines(scanner, store, bptr, from, blk_end, total_lines)
      prev_open_start = nil
    elseif repaired_end >= blk_start then
      -- An earlier repaired multiline record spilled into this block.
      if guessed_open and blk_start + state.prefix_rows[bidx] - 1 == repaired_end then
        fold_slow_rows(scanner, block, blk_start, state.slow_rows[bidx], bptr)
        prev_open_start = next_open
      else
        misses = misses + 1
        repaired_end = repair_lines(scanner, store, bptr, repaired_end + 1, blk_end, total_lines)
        block.stale = true
        prev_open_start = nil
      end
    elseif need_open ~= guessed_open then
      misses = misses + 1
      reset_speculated_block(store, store_bidx)
      repaired_end = repair_lines(scanner, store, bptr, prev_open_start or blk_start, blk_end, total_lines)
      prev_open_start = nil
    elseif prev_open_start ~= nil then
      -- Speculation hit on an open multiline boundary: stitch only the single boundary record.
      local rec_end = scanner:scan_record(prev_open_start, total_lines, store, bptr)
      local expected_end = blk_start + state.prefix_rows[bidx] - 1
      if rec_end ~= expected_end then
        misses = misses + 1
        repaired_end = repair_lines(scanner, store, bptr, rec_end + 1, blk_end, total_lines)
        block.stale = true
        prev_open_start = nil
      else
        fold_slow_rows(scanner, block, blk_start, state.slow_rows[bidx], bptr)
        prev_open_start = next_open
      end
    else
      -- Speculation hit on a clean boundary: zero lines to re-parse.
      fold_slow_rows(scanner, block, blk_start, state.slow_rows[bidx], bptr)
      prev_open_start = next_open
    end
  end

  if prev_open_start ~= nil then
    local rec_end = scanner:scan_record(prev_open_start, total_lines, store, bptr)
    if rec_end > repaired_end then
      repaired_end = rec_end
    end
  end

  local mostly_missed = nblocks >= 8 and misses * 4 > nblocks * 3
  return math.max(nrows, repaired_end - start_lnum + 1), mostly_missed
end

--- Scan a block-aligned range `[start_lnum, start_lnum + nrows - 1]` in parallel using `WorkerPool`
--- and `ScanWorker`, committing results directly into `store`.
--- Returns `(scanned_lines, mostly_missed)`, or `nil` if parallel scan is disabled/unsupported.
---@param scanner CsvView.Scanner
---@param store CsvView.Store
---@param bptr ffi.cdata*?
---@param start_lnum integer 1-based, must satisfy `(start_lnum - 1) % Store.CAP == 0`
---@param nrows integer
---@param total_lines integer
---@param workers integer?
---@return integer? scanned_lines
---@return boolean? mostly_missed
function M.scan_range(scanner, store, bptr, start_lnum, nrows, total_lines, workers)
  if not M.available or nrows <= 0 or not store._uniform then
    return nil
  end
  if (start_lnum - 1) % CAP ~= 0 then
    return nil
  end
  if
    scanner._delim_len ~= 1
    or scanner._quote_byte == 0
    or scanner._delim_first == 0
    or scanner._custom_is_comment
    or scanner._has_empty_comment
  then
    return nil
  end
  if bptr == nil and not scanner._is_buffer_source then
    return nil
  end

  local nworkers = resolve_worker_count(workers)
  if nworkers <= 0 then
    return nil
  end

  local p = ensure_pool(nworkers)
  if not p then
    return nil
  end

  local cbuf, ncomments = pack_comment_prefixes(scanner)
  if ncomments < 0 then
    return nil
  end
  local cbuf_u64 = cbuf ~= nil and ptr_to_u64(cbuf) or ffi.new("uint64_t", 0)

  if start_lnum == 1 then
    prewarm_first_slice(scanner, bptr, nrows, total_lines)
  end

  local expected_ncols = scanner._expected_ncols or 0
  local nblocks = math.floor((nrows + CAP - 1) / CAP)
  local first_bidx = math.floor((start_lnum - 1) / CAP) + 1

  ---@type CsvView.ParallelScan.ReconcileState
  local state = {
    spec_inq = {},
    end_inq = {},
    prefix_rows = {},
    suffix_start = {},
    force_repair = {},
    slow_rows = {},
  }

  local next_b = 0
  local failed = false

  ---@param slot CsvView.WorkerSlot<CsvView.ScanJob>
  ---@return boolean submitted
  local function submit_next_block(slot)
    while next_b < nblocks do
      local bidx = next_b
      next_b = next_b + 1
      if prepare_block_job(slot, scanner, bptr, start_lnum, nrows, bidx, cbuf_u64, ncomments, expected_ncols) then
        p:submit(slot)
        return true
      end
      state.force_repair[bidx] = true
    end
    p:release(slot)
    return false
  end

  while next_b < nblocks do
    local slot = p:acquire()
    if not slot then
      break
    end
    submit_next_block(slot)
  end

  while p:in_flight() > 0 do
    local completed = p:wait_any()
    if not completed or not completed.ok then
      failed = true
      if completed then
        p:release(completed)
      end
      break
    end
    harvest_block(completed, store, first_bidx, state)
    submit_next_block(completed)
  end

  if cbuf ~= nil then
    C.free(cbuf)
  end

  if failed then
    shutdown_pool()
    M.available = false
    return nil
  end

  return reconcile_boundaries(scanner, store, bptr, first_bidx, start_lnum, nrows, nblocks, total_lines, state)
end

M._shutdown = shutdown_pool

return M
