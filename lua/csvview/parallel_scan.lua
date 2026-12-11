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
  local slot_buf = slot_bufs[slot.id]
  if need <= slot_buf.cap then
    return slot_buf.data
  end
  local new_cap = slot_buf.cap
  while new_cap < need do
    new_cap = new_cap * 2
  end
  local grown = C.realloc(slot_buf.data, new_cap)
  if grown == nil then
    return nil
  end
  local typed = ffi.cast("uint8_t *", grown)
  slot_buf.data = typed
  slot_buf.cap = new_cap
  slot.job.data_ptr = ptr_to_u64(typed)
  slot.job.data_cap = new_cap
  return typed
end

---@param scanner CsvView.Scanner
---@return ffi.cdata*? buf
---@return integer num_comments `-1` on allocation failure
local function pack_comment_prefixes(scanner)
  local num_comments = scanner._ncomments
  if num_comments == 0 then
    return nil, 0
  end
  local prefixes = scanner._comment_prefixes
  local total_bytes = 0
  for idx = 1, num_comments do
    total_bytes = total_bytes + 2 + #prefixes[idx]
  end
  local raw = C.malloc(total_bytes)
  if raw == nil then
    return nil, -1
  end
  local buf = ffi.cast("uint8_t *", raw)
  local offset = 0
  for idx = 1, num_comments do
    local prefix = prefixes[idx]
    local prefix_len = #prefix
    buf[offset] = prefix_len % 256
    buf[offset + 1] = math.floor(prefix_len / 256)
    offset = offset + 2
    ffi.copy(buf + offset, prefix, prefix_len)
    offset = offset + prefix_len
  end
  return buf, num_comments
end

--- Infer the typical logical column count from the first non-comment, non-empty record.
---@param scanner CsvView.Scanner
---@param buf_ptr ffi.cdata*?
---@param total_lines integer
---@return integer
local function infer_expected_ncols(scanner, buf_ptr, total_lines)
  local limit = math.min(64, total_lines)
  local lnum = 1
  while lnum <= limit do
    local line_ptr, line_len, from_memline = scanner:_get_line_ptr(lnum, buf_ptr)
    if line_ptr == nil then
      return 0
    end
    if line_len > 0 and not scanner:is_comment_ptr(lnum, line_ptr, line_len) then
      local field_count, in_quote = scanner:_scan_line_collect(line_ptr, line_len, from_memline, false, 0)
      local total_cols = field_count
      local depth = 0
      local max_lookahead = scanner._max_lookahead
      while in_quote and depth < max_lookahead and lnum < total_lines do
        lnum = lnum + 1
        depth = depth + 1
        local next_ptr, next_len, next_from_memline = scanner:_get_line_ptr(lnum, buf_ptr)
        if next_ptr == nil then
          break
        end
        local cont_fields, still_in_quote = scanner:_scan_line_collect(next_ptr, next_len, next_from_memline, true, 0)
        total_cols = total_cols + (cont_fields > 1 and (cont_fields - 1) or 0)
        in_quote = still_in_quote
      end
      return total_cols
    end
    lnum = lnum + 1
  end
  return 0
end

--- Pre-warm the BMP width table on the first slice (up to 256 lines) and learn expected column count.
---@param scanner CsvView.Scanner
---@param buf_ptr ffi.cdata*?
---@param nrows integer
---@param total_lines integer
local function prewarm_first_slice(scanner, buf_ptr, nrows, total_lines)
  local prewarm_rows = math.min(256, nrows)
  if buf_ptr ~= nil and ml_get_buf ~= nil and ml_get_buf_len ~= nil then
    for row = 0, prewarm_rows - 1 do
      local line_ptr = ml_get_buf(buf_ptr, 1 + row)
      local line_len = ml_get_buf_len(buf_ptr, 1 + row)
      if line_ptr ~= nil and line_len > 0 then
        width_mod.prewarm_ptr(line_ptr, line_len)
      end
    end
  else
    local pre_lines = vim.api.nvim_buf_get_lines(scanner._bufnr, 0, prewarm_rows, false)
    for row = 1, #pre_lines do
      local line_str = pre_lines[row]
      if #line_str > 0 then
        width_mod.prewarm_ptr(ffi.cast("const uint8_t *", line_str), #line_str)
      end
    end
  end
  scanner._expected_ncols = infer_expected_ncols(scanner, buf_ptr, total_lines)
end

--- Pack one block of up to `Store.CAP` lines into `slot`'s shared line buffer and populate job inputs.
--- Returns `false` if the block could not be packed (OOM or embedded NUL in Lua string) and must be repaired.
---@param slot CsvView.WorkerSlot<CsvView.ScanJob>
---@param scanner CsvView.Scanner
---@param buf_ptr ffi.cdata*?
---@param start_lnum integer
---@param nrows integer
---@param block_idx integer 0-based block index within this slice
---@param comment_buf_addr ffi.cdata*
---@param num_comments integer
---@param expected_ncols integer
---@return boolean packed
local function prepare_block_job(
  slot,
  scanner,
  buf_ptr,
  start_lnum,
  nrows,
  block_idx,
  comment_buf_addr,
  num_comments,
  expected_ncols
)
  local block_start = start_lnum + block_idx * CAP
  local block_rows = math.min(CAP, nrows - block_idx * CAP)
  local slot_buf = slot_bufs[slot.id]
  local dst = slot_buf.data
  if dst == nil then
    return false
  end
  local cap = slot_buf.cap
  local used = 0

  if buf_ptr ~= nil and ml_get_buf ~= nil and ml_get_buf_len ~= nil then
    for row = 0, block_rows - 1 do
      local lnum = block_start + row
      local line_ptr = ml_get_buf(buf_ptr, lnum)
      local line_len = ml_get_buf_len(buf_ptr, lnum)
      if line_ptr == nil or line_len < 0 then
        return false
      end
      local need = used + line_len + 1
      if need > cap then
        local grown = ensure_slot_data_cap(slot, need)
        if grown == nil then
          return false
        end
        dst = grown
        cap = slot_buf.cap
      end
      ffi.copy(dst + used, line_ptr, line_len + 1)
      used = need
    end
  else
    local chunk = vim.api.nvim_buf_get_lines(scanner._bufnr, block_start - 1, block_start - 1 + block_rows, false)
    for row = 1, block_rows do
      local line_str = chunk[row] or ""
      local line_len = #line_str
      if line_len > 0 and C.memchr(line_str, 0, line_len) ~= nil then
        -- Embedded NUL in Lua string cannot use NUL-sentinel worker; repair block via exact Scanner.
        return false
      end
      local need = used + line_len + 1
      if need > cap then
        local grown = ensure_slot_data_cap(slot, need)
        if grown == nil then
          return false
        end
        dst = grown
        cap = slot_buf.cap
      end
      ffi.copy(dst + used, line_str, line_len)
      dst[used + line_len] = 0
      used = need
    end
  end

  local job = slot.job
  job.nrows = block_rows
  job.start_lnum = block_start
  job.comment_lines = scanner._comment_lines or 0
  job.comment_ptr = comment_buf_addr
  job.ncomments = num_comments
  job.block_idx = block_idx
  job.max_lookahead = scanner._max_lookahead
  job.expected_ncols = expected_ncols
  job.delim = scanner._delim_first
  job.quote = scanner._quote_byte
  return true
end

--- Commit a completed worker block directly into `store.blocks` and record metadata for boundary reconciliation.
---@param slot CsvView.WorkerSlot<CsvView.ScanJob>
---@param store CsvView.Store
---@param first_block_idx integer 1-based Store block index of `block_idx = 0`
---@param state CsvView.ParallelScan.ReconcileState
local function harvest_block(slot, store, first_block_idx, state)
  local job = slot.job
  local block_idx = job.block_idx
  state.spec_inq[block_idx] = job.spec_inq
  state.end_inq[block_idx] = job.end_inq
  state.prefix_rows[block_idx] = job.prefix_rows
  state.suffix_start[block_idx] = job.suffix_start
  if job.oom ~= 0 then
    state.force_repair[block_idx] = true
    return
  end

  local block = store.blocks[first_block_idx + block_idx]
  local max_cols = job.nc
  if max_cols > 0 then
    ensure_bmax(block, max_cols)
    local bmax_src = ffi.cast("const int32_t *", ffi.cast("uintptr_t", job.bmax_ptr))
    ffi.copy(block.bmax, bmax_src, max_cols * 4)
  end
  block.bnc = max_cols
  ffi.copy(block.holders, job.holders, 128)
  block.stale = false
  block.all_placeholder = false

  if job.uniform ~= 0 then
    block.uniform_nf = job.uniform_nf
    block.lines = nil
    block.ncont = 0
    block.ncomment = 0
  else
    block.uniform_nf = nil
    local lines = materialize_block(block)
    local prefix_rows, suffix_start = job.prefix_rows, job.suffix_start
    local nf_arr, aux_arr, skipped_arr, kind_arr, flags_arr = job.nf, job.aux, job.skipped, job.kind, job.flags
    local block_rows = block.n
    local ncont = 0
    local ncomment = 0
    for row = prefix_rows, suffix_start - 1 do
      local row_kind = kind_arr[row]
      local line_entry = lines[row]
      line_entry.nf = nf_arr[row]
      line_entry.aux = aux_arr[row]
      line_entry.skipped = skipped_arr[row]
      line_entry.kind = row_kind
      line_entry.flags = flags_arr[row]
      if row_kind == ML_CONT then
        ncont = ncont + 1
      elseif row_kind == COMMENT then
        ncomment = ncomment + 1
      end
    end
    for row = 0, prefix_rows - 1 do
      local line_entry = lines[row]
      line_entry.nf, line_entry.aux, line_entry.skipped, line_entry.kind, line_entry.flags =
        0, 0, 0, SINGLE, PLACEHOLDER
    end
    for row = suffix_start, block_rows - 1 do
      local line_entry = lines[row]
      line_entry.nf, line_entry.aux, line_entry.skipped, line_entry.kind, line_entry.flags =
        0, 0, 0, SINGLE, PLACEHOLDER
    end
    block.ncont = ncont
    block.ncomment = ncomment
    if ncont > 0 or ncomment > 0 then
      store.ncont = store.ncont + ncont
      store.ncomment = store.ncomment + ncomment
      store:_dirty(first_block_idx + block_idx)
    end
  end

  local slow_count = job.slow_count
  if slow_count > 0 then
    local list = {}
    local slow_rows = job.slow_rows
    for idx = 0, slow_count - 1 do
      list[idx + 1] = slow_rows[idx]
    end
    state.slow_rows[block_idx] = list
  end
end

--- Reset a mis-speculated worker block back to untouched placeholders before re-parsing on the main thread.
---@param store CsvView.Store
---@param store_block_idx integer 1-based block index in `store.blocks`
local function reset_speculated_block(store, store_block_idx)
  local block = store.blocks[store_block_idx]
  if block.ncont > 0 or block.ncomment > 0 then
    store.ncont = store.ncont - block.ncont
    store.ncomment = store.ncomment - block.ncomment
    block.ncont = 0
    block.ncomment = 0
    store:_dirty(store_block_idx)
  end
  block.lines = nil
  block.uniform_nf = nil
  block.all_placeholder = true
  reset_block_bmax(block)
end

--- Compute exact display widths on the main thread for rows flagged in `slow_rows` and fold into `block.bmax`.
---@param scanner CsvView.Scanner
---@param block table
---@param block_start integer 1-based first line number of `block`
---@param rows integer[]? 0-based row indices within `block`
---@param buf_ptr ffi.cdata*?
local function fold_slow_rows(scanner, block, block_start, rows, buf_ptr)
  if not rows then
    return
  end
  local lines = block.lines
  for idx = 1, #rows do
    local slot = rows[idx]
    local kind, col_offset
    if block.uniform_nf ~= nil then
      kind, col_offset = SINGLE, 0
    else
      local line = lines[slot]
      kind, col_offset = line.kind, line.skipped
    end
    local line_ptr, line_len, from_memline = scanner:_get_line_ptr(block_start + slot, buf_ptr)
    if line_ptr ~= nil then
      local field_count = scanner:_scan_line_collect(line_ptr, line_len, from_memline, kind == ML_CONT, 0)
      local widths = scanner._ml_widths
      local max_col = col_offset + field_count
      if max_col > block.bmax_cap then
        ensure_bmax(block, max_col)
      end
      if max_col > block.bnc then
        block.bnc = max_col
      end
      local col_max = block.bmax
      local is_holder = false
      for j = 0, field_count - 1 do
        local col_idx = col_offset + j
        local field_width = widths[j]
        local existing_max = col_max[col_idx]
        if field_width >= existing_max then
          if field_width > existing_max then
            col_max[col_idx] = field_width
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
---@param buf_ptr ffi.cdata*?
---@param from_lnum integer
---@param to_lnum integer
---@param total_lines integer
---@return integer last_lnum
local function repair_lines(scanner, store, buf_ptr, from_lnum, to_lnum, total_lines)
  local cur_lnum = from_lnum
  while cur_lnum <= to_lnum do
    cur_lnum = scanner:scan_record(cur_lnum, total_lines, store, buf_ptr) + 1
  end
  return cur_lnum - 1
end

--- Reconcile speculative block boundaries in file order, stitching cross-block multiline records,
--- recovering from mis-speculations or `max_lookahead` truncations, and resolving `slow_rows`.
---@param scanner CsvView.Scanner
---@param store CsvView.Store
---@param buf_ptr ffi.cdata*?
---@param first_block_idx integer 1-based Store block index of `block_idx = 0`
---@param start_lnum integer
---@param nrows integer
---@param num_blocks integer
---@param total_lines integer
---@param state CsvView.ParallelScan.ReconcileState
---@return integer scanned_lines
---@return boolean mostly_missed
local function reconcile_boundaries(
  scanner,
  store,
  buf_ptr,
  first_block_idx,
  start_lnum,
  nrows,
  num_blocks,
  total_lines,
  state
)
  local blocks = store.blocks
  local slice_end = start_lnum + nrows - 1
  local repaired_end = start_lnum - 1
  local prev_open_start = nil ---@type integer?
  local misses = 0

  for block_idx = 0, num_blocks - 1 do
    local store_block_idx = first_block_idx + block_idx
    local block = blocks[store_block_idx]
    local block_start = start_lnum + block_idx * CAP
    local block_end = math.min(slice_end, block_start + CAP - 1)
    local need_open = prev_open_start ~= nil
    local guessed_open = state.spec_inq[block_idx] == 1
    local next_open = state.end_inq[block_idx] == 1 and (block_start + state.suffix_start[block_idx]) or nil

    if state.force_repair[block_idx] then
      misses = misses + 1
      local from = prev_open_start or math.max(block_start, repaired_end + 1)
      repaired_end = repair_lines(scanner, store, buf_ptr, from, block_end, total_lines)
      prev_open_start = nil
    elseif repaired_end >= block_start then
      -- An earlier repaired multiline record spilled into this block.
      if guessed_open and block_start + state.prefix_rows[block_idx] - 1 == repaired_end then
        fold_slow_rows(scanner, block, block_start, state.slow_rows[block_idx], buf_ptr)
        prev_open_start = next_open
      else
        misses = misses + 1
        repaired_end = repair_lines(scanner, store, buf_ptr, repaired_end + 1, block_end, total_lines)
        block.stale = true
        prev_open_start = nil
      end
    elseif need_open ~= guessed_open then
      misses = misses + 1
      reset_speculated_block(store, store_block_idx)
      repaired_end = repair_lines(scanner, store, buf_ptr, prev_open_start or block_start, block_end, total_lines)
      prev_open_start = nil
    elseif prev_open_start ~= nil then
      -- Speculation hit on an open multiline boundary: stitch only the single boundary record.
      local rec_end = scanner:scan_record(prev_open_start, total_lines, store, buf_ptr)
      local expected_end = block_start + state.prefix_rows[block_idx] - 1
      if rec_end ~= expected_end then
        misses = misses + 1
        repaired_end = repair_lines(scanner, store, buf_ptr, rec_end + 1, block_end, total_lines)
        block.stale = true
        prev_open_start = nil
      else
        fold_slow_rows(scanner, block, block_start, state.slow_rows[block_idx], buf_ptr)
        prev_open_start = next_open
      end
    else
      -- Speculation hit on a clean boundary: zero lines to re-parse.
      fold_slow_rows(scanner, block, block_start, state.slow_rows[block_idx], buf_ptr)
      prev_open_start = next_open
    end
  end

  if prev_open_start ~= nil then
    local rec_end = scanner:scan_record(prev_open_start, total_lines, store, buf_ptr)
    if rec_end > repaired_end then
      repaired_end = rec_end
    end
  end

  local mostly_missed = num_blocks >= 8 and misses * 4 > num_blocks * 3
  return math.max(nrows, repaired_end - start_lnum + 1), mostly_missed
end

--- Scan a block-aligned range `[start_lnum, start_lnum + nrows - 1]` in parallel using `WorkerPool`
--- and `ScanWorker`, committing results directly into `store`.
--- Returns `(scanned_lines, mostly_missed)`, or `nil` if parallel scan is disabled/unsupported.
---@param scanner CsvView.Scanner
---@param store CsvView.Store
---@param buf_ptr ffi.cdata*?
---@param start_lnum integer 1-based, must satisfy `(start_lnum - 1) % Store.CAP == 0`
---@param nrows integer
---@param total_lines integer
---@param workers integer?
---@return integer? scanned_lines
---@return boolean? mostly_missed
function M.scan_range(scanner, store, buf_ptr, start_lnum, nrows, total_lines, workers)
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
  if buf_ptr == nil and not scanner._is_buffer_source then
    return nil
  end

  local num_workers = resolve_worker_count(workers)
  if num_workers <= 0 then
    return nil
  end

  local active_pool = ensure_pool(num_workers)
  if not active_pool then
    return nil
  end

  local comment_buf, num_comments = pack_comment_prefixes(scanner)
  if num_comments < 0 then
    return nil
  end
  local comment_buf_addr = comment_buf ~= nil and ptr_to_u64(comment_buf) or ffi.new("uint64_t", 0)

  if start_lnum == 1 then
    prewarm_first_slice(scanner, buf_ptr, nrows, total_lines)
  end

  local expected_ncols = scanner._expected_ncols or 0
  local num_blocks = math.floor((nrows + CAP - 1) / CAP)
  local first_block_idx = math.floor((start_lnum - 1) / CAP) + 1

  ---@type CsvView.ParallelScan.ReconcileState
  local state = {
    spec_inq = {},
    end_inq = {},
    prefix_rows = {},
    suffix_start = {},
    force_repair = {},
    slow_rows = {},
  }

  local next_block_idx = 0
  local failed = false

  ---@param slot CsvView.WorkerSlot<CsvView.ScanJob>
  ---@return boolean submitted
  local function submit_next_block(slot)
    while next_block_idx < num_blocks do
      local block_idx = next_block_idx
      next_block_idx = next_block_idx + 1
      if
        prepare_block_job(
          slot,
          scanner,
          buf_ptr,
          start_lnum,
          nrows,
          block_idx,
          comment_buf_addr,
          num_comments,
          expected_ncols
        )
      then
        active_pool:submit(slot)
        return true
      end
      state.force_repair[block_idx] = true
    end
    active_pool:release(slot)
    return false
  end

  while next_block_idx < num_blocks do
    local slot = active_pool:acquire()
    if not slot then
      break
    end
    submit_next_block(slot)
  end

  while active_pool:in_flight() > 0 do
    local completed = active_pool:wait_any()
    if not completed or not completed.ok then
      failed = true
      if completed then
        active_pool:release(completed)
      end
      break
    end
    harvest_block(completed, store, first_block_idx, state)
    submit_next_block(completed)
  end

  if failed then
    -- Join all running workers before freeing shared `comment_buf` to prevent use-after-free.
    shutdown_pool()
    if comment_buf ~= nil then
      C.free(comment_buf)
    end
    for block_idx = 0, num_blocks - 1 do
      reset_speculated_block(store, first_block_idx + block_idx)
    end
    M.available = false
    return nil
  end

  if comment_buf ~= nil then
    C.free(comment_buf)
  end

  return reconcile_boundaries(
    scanner,
    store,
    buf_ptr,
    first_block_idx,
    start_lnum,
    nrows,
    num_blocks,
    total_lines,
    state
  )
end

M._shutdown = shutdown_pool

return M
