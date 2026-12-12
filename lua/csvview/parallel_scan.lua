local ScanReconciler = require("csvview.scan_reconciler")
local ScanWorker = require("csvview.scan_worker")
local Store = require("csvview.store")
local WorkerPool = require("csvview.worker_pool")
local buf_reader = require("csvview.buf_reader")
local ffi = require("ffi")
local width_mod = require("csvview.width")

local C = ffi.C
local CAP = Store.CAP
local ptr_to_u64 = WorkerPool.ptr_to_u64
local uv = vim.uv

local INITIAL_SLOT_CAP = CAP * 256
local INITIAL_BMAX_CAP = 64

-- Keep a strong module reference so LuaJIT GC cannot collect the shared width table while workers exist.
local width_table_ref = width_mod.table
local ml_get_buf = buf_reader.get_fn
local ml_get_buf_len = buf_reader.len_fn

-- Declare each C symbol independently so an existing declaration from another plugin
-- cannot abort unrelated declarations.
pcall(ffi.cdef, "void *malloc(size_t size);")
pcall(ffi.cdef, "void *realloc(void *ptr, size_t size);")
pcall(ffi.cdef, "void free(void *ptr);")
pcall(ffi.cdef, "void *memchr(const void *s, int c, size_t n);")

---@class CsvView.ParallelScan.SlotBuffers
---@field data ffi.cdata*? uint8_t* packed NUL-terminated line buffer
---@field cap integer allocated byte capacity of `data`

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
  if cpus <= 1 then
    return 0
  end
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

---@param prefixes string[]
---@return ffi.cdata*? buf
---@return integer num_comments `-1` on allocation failure
local function pack_comment_prefixes(prefixes)
  local num_comments = #prefixes
  if num_comments == 0 then
    return nil, 0
  end
  local total_bytes = 0
  for idx = 1, num_comments do
    if #prefixes[idx] > 0xFFFF then
      -- Length field in the packed buffer is uint16_t; fall back to exact sequential Scanner.
      return nil, -1
    end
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
---@param cfg CsvView.Scanner.ParallelConfig
---@param buf_ptr ffi.cdata*?
---@param total_lines integer
---@return integer
local function infer_expected_ncols(scanner, cfg, buf_ptr, total_lines)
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
      local max_lookahead = cfg.max_lookahead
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

--- Pre-warm the BMP width table on up to 256 lines starting at `start_lnum`.
---@param cfg CsvView.Scanner.ParallelConfig
---@param buf_ptr ffi.cdata*?
---@param start_lnum integer
---@param nrows integer
local function prewarm_slice_widths(cfg, buf_ptr, start_lnum, nrows)
  local prewarm_rows = math.min(256, nrows)
  if buf_ptr ~= nil and ml_get_buf ~= nil and ml_get_buf_len ~= nil then
    for row = 0, prewarm_rows - 1 do
      local line_ptr = ml_get_buf(buf_ptr, start_lnum + row)
      local line_len = ml_get_buf_len(buf_ptr, start_lnum + row)
      if line_ptr ~= nil and line_len > 0 then
        width_mod.prewarm_ptr(line_ptr, line_len)
      end
    end
  else
    local pre_lines = vim.api.nvim_buf_get_lines(cfg.bufnr, start_lnum - 1, start_lnum - 1 + prewarm_rows, false)
    for row = 1, #pre_lines do
      local line_str = pre_lines[row]
      if #line_str > 0 then
        width_mod.prewarm_ptr(ffi.cast("const uint8_t *", line_str), #line_str)
      end
    end
  end
  cfg.prewarmed_width_gen = width_mod.generation()
end

--- Pack one block of up to `Store.CAP` lines into `slot`'s shared line buffer and populate job inputs.
--- Returns `false` if the block could not be packed (OOM or embedded NUL in Lua string) and must be repaired.
---@param slot CsvView.WorkerSlot<CsvView.ScanJob>
---@param cfg CsvView.Scanner.ParallelConfig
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
  cfg,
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
    local chunk = vim.api.nvim_buf_get_lines(cfg.bufnr, block_start - 1, block_start - 1 + block_rows, false)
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
  job.comment_lines = cfg.comment_lines
  job.comment_ptr = comment_buf_addr
  job.ncomments = num_comments
  job.block_idx = block_idx
  job.max_lookahead = cfg.max_lookahead
  job.expected_ncols = expected_ncols
  job.delim = cfg.delim_byte
  job.quote = cfg.quote_byte
  return true
end

--- Commit a completed worker block into `store` and record boundary metadata in `state`.
---@param slot CsvView.WorkerSlot<CsvView.ScanJob>
---@param store CsvView.Store
---@param first_block_idx integer 1-based Store block index of `block_idx = 0`
---@param state CsvView.ScanReconciler.State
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

  local store_block_idx = first_block_idx + block_idx
  local max_cols = job.nc
  local col_max_src = max_cols > 0 and ffi.cast("const int32_t *", ffi.cast("uintptr_t", job.bmax_ptr)) or nil

  if job.uniform ~= 0 then
    store:commit_uniform_block(store_block_idx, job.uniform_nf, col_max_src, max_cols, job.holders)
  else
    store:commit_block_rows(
      store_block_idx,
      job.prefix_rows,
      job.suffix_start,
      job.nf,
      job.aux,
      job.skipped,
      job.kind,
      job.flags,
      col_max_src,
      max_cols,
      job.holders
    )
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

--- Scan a block-aligned range `[start_lnum, start_lnum + nrows - 1]` in parallel using `WorkerPool`
--- and `ScanWorker`, committing results into `store` and reconciling boundaries via `ScanReconciler`.
--- Returns `(scanned_lines, mostly_missed)`, or `nil` if parallel scan is disabled/unsupported.
---@param scanner CsvView.Scanner
---@param store CsvView.Store
---@param buf_ptr ffi.cdata*?
---@param start_lnum integer 1-based, must satisfy `(start_lnum - 1) % Store.CAP == 0`
---@param nrows integer
---@param total_lines integer
---@param workers integer?
---@param budget_ns number? Optional time budget in nanoseconds; stops submitting new blocks once exceeded
---@return integer? scanned_lines
---@return boolean? mostly_missed
function M.scan_range(scanner, store, buf_ptr, start_lnum, nrows, total_lines, workers, budget_ns)
  if not M.available or nrows <= 0 or not store:is_uniform() then
    return nil
  end
  if (start_lnum - 1) % CAP ~= 0 then
    return nil
  end
  local cfg = scanner:parallel_config()
  if not cfg or (buf_ptr == nil and not cfg.is_buffer_source) then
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

  local comment_buf, num_comments = pack_comment_prefixes(cfg.comment_prefixes)
  if num_comments < 0 then
    return nil
  end
  local comment_buf_addr = comment_buf ~= nil and ptr_to_u64(comment_buf) or ffi.new("uint64_t", 0)

  local has_budget = budget_ns ~= nil and budget_ns > 0 and budget_ns < math.huge
  local start_ns = has_budget and uv.hrtime() or 0

  if start_lnum == 1 then
    prewarm_slice_widths(cfg, buf_ptr, 1, nrows)
    cfg.expected_ncols = infer_expected_ncols(scanner, cfg, buf_ptr, total_lines)
  elseif cfg.prewarmed_width_gen ~= width_mod.generation() then
    -- Another buffer or option change reset the shared width cache between slices; re-warm.
    prewarm_slice_widths(cfg, buf_ptr, start_lnum, nrows)
  end

  local expected_ncols = cfg.expected_ncols
  local num_blocks = math.floor((nrows + CAP - 1) / CAP)
  local first_block_idx = math.floor((start_lnum - 1) / CAP) + 1
  local state = ScanReconciler.new_state()
  local next_block_idx = 0
  local failed = false
  local cache_misses = 0

  ---@return boolean
  local function should_drain()
    -- After a block's worth of misses let reconciliation teach the shared
    -- cache before workers scan more data. Unsafe widths cannot be learned.
    return cache_misses >= CAP or (has_budget and next_block_idx > 0 and (uv.hrtime() - start_ns) >= budget_ns)
  end

  ---@param slot CsvView.WorkerSlot<CsvView.ScanJob>
  ---@return boolean submitted
  local function submit_next_block(slot)
    while next_block_idx < num_blocks and not should_drain() do
      local block_idx = next_block_idx
      next_block_idx = next_block_idx + 1
      if
        prepare_block_job(
          slot,
          cfg,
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

  local loop_ok, loop_err = pcall(function()
    while next_block_idx < num_blocks and not should_drain() do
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
      cache_misses = cache_misses + completed.job.cache_misses
      submit_next_block(completed)
    end
  end)

  local dispatched_blocks = next_block_idx

  if not loop_ok or failed then
    -- Join all running workers before freeing shared `comment_buf` to prevent use-after-free.
    shutdown_pool()
    if comment_buf ~= nil then
      C.free(comment_buf)
    end
    for block_idx = 0, dispatched_blocks - 1 do
      store:reset_block(first_block_idx + block_idx)
    end
    if not loop_ok then
      error(loop_err)
    end
    M.available = false
    return nil
  end

  if comment_buf ~= nil then
    C.free(comment_buf)
  end

  local dispatched_rows = math.min(nrows, dispatched_blocks * CAP)
  return ScanReconciler.reconcile(
    scanner,
    store,
    buf_ptr,
    first_block_idx,
    start_lnum,
    dispatched_rows,
    dispatched_blocks,
    total_lines,
    state
  )
end

M._shutdown = shutdown_pool

return M
