local Semaphore = require("csvview.semaphore")
local ffi = require("ffi")

local C = ffi.C
local uv = vim.uv

---@class CsvView.WorkerCtrl : ffi.cdata*
---@field payload_ptr ffi.cdata*|integer
---@field stop integer
---@field had_error integer
---@field done_hint integer

---@class CsvView.WorkerSlot<T>
---@field id integer 0-based slot index (`0 .. workers - 1`)
---@field job T Pointer to this slot's C payload struct (`<job_type> *`)
---@field ok boolean Whether the last completed job finished without a Lua error in the worker

---@class CsvView.WorkerPool.Options<T>
---@field workers integer Number of persistent OS worker threads (`>= 1`)
---@field job_cdef string C `typedef struct { ... } <job_type>;` declaration for the shared job payload
---@field job_type string Exact C typedef name defined in `job_cdef`
---@field worker_factory fun(ffi: table): fun(job: T) Upvalue-free factory invoked once per worker thread; returns `process(job)`
---@field on_slot_init? fun(slot: CsvView.WorkerSlot<T>) Optional hook invoked once per slot before worker threads start
---@field on_slot_free? fun(slot: CsvView.WorkerSlot<T>) Optional hook invoked once per slot after worker threads join
---@field sync_backend? CsvView.Semaphore.Backend Optional semaphore backend override (primarily for tests)
---@field package_path? string Optional Lua `package.path` prefix prepended inside each worker VM so workers can `require` pure LuaJIT modules

---@class CsvView.WorkerPool<T>
---@field package _nworkers integer
---@field package _ctrls CsvView.WorkerCtrl[]
---@field package _payloads ffi.cdata*
---@field package _slots table<integer, CsvView.WorkerSlot<T>>
---@field package _free_ids integer[]
---@field package _in_flight integer
---@field package _threads uv.luv_thread_t[]
---@field package _go_sems table<integer, CsvView.Semaphore>
---@field package _slot_done_sems table<integer, CsvView.Semaphore>
---@field package _any_done_sem CsvView.Semaphore
---@field package _on_slot_free? fun(slot: CsvView.WorkerSlot<T>)
---@field package _closed boolean
local WorkerPool = {}
WorkerPool.__index = WorkerPool

local M = {
  available = false,
}

local CTRL_CDEF = [[
  typedef struct {
    uint64_t payload_ptr;
    uint8_t stop;
    uint8_t had_error;
    uint8_t done_hint;
  } CsvViewWorkerCtrl;
]]

---@return boolean
local function init()
  if not (Semaphore.available and uv and type(uv.new_thread) == "function" and type(uv.thread_join) == "function") then
    return false
  end

  local ok = pcall(ffi.cdef, [[
    void *malloc(size_t size);
    void free(void *ptr);
  ]] .. CTRL_CDEF)
  if not ok then
    return false
  end

  M.available = true
  return true
end

init()

--- Convert a C pointer to a `uint64_t` integer address suitable for cross-thread shared memory.
---@param ptr ffi.cdata*
---@return ffi.cdata*
function M.ptr_to_u64(ptr)
  return ffi.cast("uint64_t", ffi.cast("uintptr_t", ptr))
end

---@param ptr ffi.cdata*
---@return string
local function ptr_to_bytes(ptr)
  local box = ffi.new("void *[1]")
  box[0] = ptr
  return ffi.string(box, ffi.sizeof("void *") --[[@as integer]])
end

--- OS-independent worker loop executed inside each `vim.uv.new_thread` LuaJIT VM.
--- Must NOT capture any upvalues. Note: luv silently drops arguments past index 9 (`LUV_THREAD_MAXNUM_ARG = 9`).
---@param ctrl_bytes string
---@param combined_cdef string
---@param job_ptr_type string
---@param factory_bc string
---@param sem_factory_bc string
---@param go_handle CsvView.Semaphore.Handle
---@param slot_done_handle CsvView.Semaphore.Handle
---@param any_done_handle CsvView.Semaphore.Handle
---@param worker_package_path string
local function pool_worker_main(
  ctrl_bytes,
  combined_cdef,
  job_ptr_type,
  factory_bc,
  sem_factory_bc,
  go_handle,
  slot_done_handle,
  any_done_handle,
  worker_package_path
)
  if worker_package_path ~= "" then
    package.path = worker_package_path .. ";" .. package.path
  end
  local ffi_t = require("ffi")
  ffi_t.cdef(combined_cdef)

  local box = ffi_t.new("void *[1]")
  ffi_t.copy(box, ctrl_bytes, ffi_t.sizeof("void *") --[[@as integer]])
  local ctrl = ffi_t.cast("CsvViewWorkerCtrl *", box[0]) --[[@as CsvView.WorkerCtrl]]
  local job = ffi_t.cast(job_ptr_type, ffi_t.cast("uintptr_t", ctrl.payload_ptr))

  local attach_sem = assert(loadstring(sem_factory_bc))(ffi_t)
  local go_sem = attach_sem(go_handle)
  local slot_done_sem = attach_sem(slot_done_handle)
  local any_done_sem = attach_sem(any_done_handle)

  local process_fn = nil
  local init_ok, fn_or_err = pcall(function()
    local factory = assert(loadstring(factory_bc))
    return factory(ffi_t)
  end)
  if init_ok and type(fn_or_err) == "function" then
    process_fn = fn_or_err
  end

  while true do
    go_sem:wait()
    if ctrl.stop ~= 0 then
      break
    end
    if process_fn == nil then
      ctrl.had_error = 1
    else
      local ok = pcall(process_fn, job)
      ctrl.had_error = ok and 0 or 1
    end
    -- Write hint before releasing slot_done_sem so worker never writes ctrl after main claims the slot.
    ctrl.done_hint = 1
    slot_done_sem:post()
    any_done_sem:post()
  end
end

-- Track live pools so all worker threads are cleanly shut down on Neovim exit.
---@type table<CsvView.WorkerPool<any>, true>
local active_pools = {}
local leave_hook_registered = false

local function register_leave_hook()
  if leave_hook_registered then
    return
  end
  leave_hook_registered = true
  vim.api.nvim_create_autocmd("VimLeavePre", {
    once = true,
    callback = function()
      for p in pairs(active_pools) do
        p:shutdown()
      end
    end,
  })
end

--- Create a new persistent shared-memory worker pool.
---@generic T
---@param opts CsvView.WorkerPool.Options<T>
---@return CsvView.WorkerPool<T>?
function M.new(opts)
  if not M.available then
    return nil
  end
  local nworkers = math.max(1, math.floor(opts.workers))
  local job_cdef = opts.job_cdef
  local job_type = opts.job_type
  local job_ptr_type = job_type .. " *"

  local sync_backend = opts.sync_backend or Semaphore.backend
  local sem_factory_bc = Semaphore.worker_factory_bc(sync_backend)
  if not sem_factory_bc then
    return nil
  end
  local sem_opts = { backend = sync_backend }

  pcall(ffi.cdef, job_cdef)
  local size_ok, job_size = pcall(ffi.sizeof, job_type)
  if not size_ok or not job_size or job_size <= 0 then
    return nil
  end

  local dump_ok, factory_bc = pcall(string.dump, opts.worker_factory)
  if not dump_ok or type(factory_bc) ~= "string" then
    return nil
  end

  local any_done_sem = Semaphore.new(0, sem_opts)
  if not any_done_sem then
    return nil
  end

  local ctrls_bytes = ffi.sizeof("CsvViewWorkerCtrl") * nworkers
  local payloads_bytes = job_size * nworkers
  local ctrls_raw = C.malloc(ctrls_bytes)
  local payloads_raw = C.malloc(payloads_bytes)
  if ctrls_raw == nil or payloads_raw == nil then
    if ctrls_raw ~= nil then
      C.free(ctrls_raw)
    end
    if payloads_raw ~= nil then
      C.free(payloads_raw)
    end
    any_done_sem:close()
    return nil
  end

  local ctrls = ffi.cast("CsvViewWorkerCtrl *", ctrls_raw) --[[@as CsvView.WorkerCtrl[] ]]
  local payloads = ffi.cast(job_ptr_type, payloads_raw)
  ffi.fill(ctrls, ctrls_bytes, 0)
  ffi.fill(payloads, payloads_bytes, 0)

  ---@type CsvView.WorkerPool<any>
  local self = setmetatable({
    _nworkers = nworkers,
    _ctrls = ctrls,
    _payloads = payloads,
    _slots = {},
    _free_ids = {},
    _in_flight = 0,
    _threads = {},
    _go_sems = {},
    _slot_done_sems = {},
    _any_done_sem = any_done_sem,
    _on_slot_free = opts.on_slot_free,
    _closed = false,
  }, WorkerPool)

  local combined_cdef = CTRL_CDEF .. "\n" .. job_cdef
  local any_done_handle = any_done_sem:export()
  local worker_package_path = opts.package_path or ""
  local created = 0
  local on_slot_init = opts.on_slot_init
  local init_ok = pcall(function()
    for slot_id = 0, nworkers - 1 do
      local go_sem = Semaphore.new(0, sem_opts)
      local slot_done_sem = Semaphore.new(0, sem_opts)
      if not go_sem or not slot_done_sem then
        if go_sem then
          go_sem:close()
        end
        if slot_done_sem then
          slot_done_sem:close()
        end
        error("semaphore creation failed")
      end
      self._go_sems[slot_id] = go_sem
      self._slot_done_sems[slot_id] = slot_done_sem

      local slot = {
        id = slot_id,
        job = payloads + slot_id,
        ok = true,
      }
      self._slots[slot_id] = slot
      self._free_ids[nworkers - slot_id] = slot_id
      ctrls[slot_id].payload_ptr = M.ptr_to_u64(payloads + slot_id)
      ctrls[slot_id].stop = 0
      ctrls[slot_id].had_error = 0
      ctrls[slot_id].done_hint = 0

      if on_slot_init then
        on_slot_init(slot)
      end

      self._threads[slot_id + 1] = uv.new_thread(
        pool_worker_main,
        ptr_to_bytes(ctrls + slot_id),
        combined_cdef,
        job_ptr_type,
        factory_bc,
        sem_factory_bc,
        go_sem:export(),
        slot_done_sem:export(),
        any_done_handle,
        worker_package_path
      )
      created = slot_id + 1
    end
  end)

  if not init_ok then
    self._nworkers = created
    self:shutdown()
    return nil
  end

  active_pools[self] = true
  register_leave_hook()
  return self
end

--- Number of worker threads in this pool.
---@return integer
function WorkerPool:worker_count()
  return self._nworkers
end

--- Number of jobs currently submitted and awaiting `wait_any()`.
---@return integer
function WorkerPool:in_flight()
  return self._in_flight
end

--- Acquire an idle job slot for exclusive main-thread preparation, or `nil` if all slots are busy.
---@generic T
---@param self CsvView.WorkerPool<T>
---@return CsvView.WorkerSlot<T>?
function WorkerPool:acquire()
  local free_ids = self._free_ids
  local num_free = #free_ids
  if num_free == 0 then
    return nil
  end
  local slot_id = free_ids[num_free]
  free_ids[num_free] = nil
  return self._slots[slot_id]
end

--- Submit a prepared slot to its worker thread. Caller must not touch `slot.job` until `wait_any()` returns it.
---@generic T
---@param self CsvView.WorkerPool<T>
---@param slot CsvView.WorkerSlot<T>
function WorkerPool:submit(slot)
  local slot_id = slot.id
  local ctrl = self._ctrls[slot_id]
  ctrl.had_error = 0
  ctrl.done_hint = 0
  self._in_flight = self._in_flight + 1
  self._go_sems[slot_id]:post()
end

--- Block until any in-flight worker completes its job and return its slot (or `nil` if none are in flight).
---@generic T
---@param self CsvView.WorkerPool<T>
---@return CsvView.WorkerSlot<T>?
function WorkerPool:wait_any()
  if self._in_flight <= 0 then
    return nil
  end
  self._any_done_sem:wait()

  local num_workers = self._nworkers
  local ctrls = self._ctrls
  local slot_done_sems = self._slot_done_sems
  local ready_slot = -1

  -- Fast pass: check hinted slots first so we acquire in a single trywait in the common case.
  for slot_id = 0, num_workers - 1 do
    if ctrls[slot_id].done_hint ~= 0 and slot_done_sems[slot_id]:trywait() then
      ctrls[slot_id].done_hint = 0
      ready_slot = slot_id
      break
    end
  end

  -- Fallback pass: handles weak-memory reordering where done_hint is not yet visible.
  if ready_slot < 0 then
    for slot_id = 0, num_workers - 1 do
      if slot_done_sems[slot_id]:trywait() then
        ctrls[slot_id].done_hint = 0
        ready_slot = slot_id
        break
      end
    end
  end

  if ready_slot < 0 then
    return nil
  end
  self._in_flight = self._in_flight - 1
  local slot = self._slots[ready_slot]
  slot.ok = ctrls[ready_slot].had_error == 0
  return slot
end

--- Return a completed (or unused) slot to the idle free list.
---@generic T
---@param self CsvView.WorkerPool<T>
---@param slot CsvView.WorkerSlot<T>
function WorkerPool:release(slot)
  local free_ids = self._free_ids
  free_ids[#free_ids + 1] = slot.id
end

--- Stop all worker threads, join them, invoke `on_slot_free`, and release semaphore and C memory resources.
--- Safe to call multiple times.
function WorkerPool:shutdown()
  if self._closed then
    return
  end
  self._closed = true
  active_pools[self] = nil

  local num_workers = self._nworkers
  for slot_id = 0, num_workers - 1 do
    self._ctrls[slot_id].stop = 1
    local go_sem = self._go_sems[slot_id]
    if go_sem then
      go_sem:post()
    end
  end

  for idx = 1, num_workers do
    if self._threads[idx] then
      pcall(uv.thread_join, self._threads[idx])
    end
  end

  local on_slot_free = self._on_slot_free
  if on_slot_free then
    -- Free all initialized slots (including a partially initialized slot if M.new aborted mid-loop).
    for _, slot in pairs(self._slots) do
      pcall(on_slot_free, slot)
    end
  end

  -- Close semaphores for all slots (including a partially initialized slot if M.new aborted mid-loop).
  for _, sem in pairs(self._go_sems) do
    sem:close()
  end
  for _, sem in pairs(self._slot_done_sems) do
    sem:close()
  end
  self._any_done_sem:close()

  C.free(self._payloads)
  C.free(self._ctrls)
end

return M
