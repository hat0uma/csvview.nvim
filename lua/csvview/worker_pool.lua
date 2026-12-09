local ffi = require("ffi")

local C = ffi.C
local uv = vim.uv

local IS_WIN = ffi.os == "Windows"
local TWO32 = ffi.new("uint64_t", 4294967296)
local EINTR = 4
local POLLIN = 1

---@class CsvView.WorkerCtrl : ffi.cdata*
---@field sync_go ffi.cdata*|integer
---@field sync_done ffi.cdata*|integer
---@field payload_ptr ffi.cdata*|integer
---@field stop integer
---@field had_error integer

---@class CsvView.Win32Kernel32
---@field CreateEventA fun(attrs: ffi.cdata*|nil, manual_reset: integer, initial_state: integer, name: string|nil): ffi.cdata*?
---@field SetEvent fun(h: ffi.cdata*): integer
---@field WaitForSingleObject fun(h: ffi.cdata*, ms: integer): integer
---@field WaitForMultipleObjects fun(count: integer, handles: ffi.cdata*, wait_all: integer, ms: integer): integer
---@field CloseHandle fun(h: ffi.cdata*): integer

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

---@class CsvView.WorkerPool<T>
---@field package _nworkers integer
---@field package _ctrls CsvView.WorkerCtrl[]
---@field package _payloads ffi.cdata*
---@field package _slots table<integer, CsvView.WorkerSlot<T>>
---@field package _free_ids integer[]
---@field package _in_flight integer
---@field package _threads uv.luv_thread_t[]
---@field package _on_slot_free? fun(slot: CsvView.WorkerSlot<T>)
---@field package _closed boolean
---@field package _go_handles? table<integer, ffi.cdata*>
---@field package _done_handles? ffi.cdata*
---@field package _go_read_fds? table<integer, integer>
---@field package _go_write_fds? table<integer, integer>
---@field package _done_read_fds? table<integer, integer>
---@field package _done_write_fds? table<integer, integer>
---@field package _pollfds? ffi.cdata*
---@field package _token? ffi.cdata*
local WorkerPool = {}
WorkerPool.__index = WorkerPool

local M = {
  available = false,
}

---@type CsvView.Win32Kernel32?
local k32 = nil

local CTRL_CDEF = [[
  typedef struct {
    uint64_t sync_go;
    uint64_t sync_done;
    uint64_t payload_ptr;
    uint8_t stop;
    uint8_t had_error;
  } CsvViewWorkerCtrl;
]]

---@return boolean
local function init()
  if not (uv and type(uv.new_thread) == "function" and type(uv.thread_join) == "function") then
    return false
  end

  local ok = pcall(ffi.cdef, [[
    void *malloc(size_t size);
    void free(void *ptr);
  ]] .. CTRL_CDEF)
  if not ok then
    return false
  end

  if IS_WIN then
    local win_ok = pcall(
      ffi.cdef,
      [[
      void *CreateEventA(void *attrs, int manual_reset, int initial_state, const char *name);
      int SetEvent(void *h);
      uint32_t WaitForSingleObject(void *h, uint32_t ms);
      uint32_t WaitForMultipleObjects(uint32_t count, void *const *handles, int wait_all, uint32_t ms);
      int CloseHandle(void *h);
    ]]
    )
    if not win_ok then
      return false
    end
    local load_ok, lib = pcall(ffi.load, "kernel32")
    if not load_ok or not lib then
      return false
    end
    local win_lib = lib ---@type CsvView.Win32Kernel32
    k32 = win_lib
    local probe_ok = pcall(function()
      local ev = win_lib.CreateEventA(nil, 0, 0, nil)
      if ev == nil then
        error("CreateEventA failed")
      end
      win_lib.CloseHandle(ev)
    end)
    if not probe_ok then
      k32 = nil
      return false
    end
  else
    local posix_ok = pcall(
      ffi.cdef,
      [[
      int pipe(int fds[2]);
      ssize_t read(int fd, void *buf, size_t count);
      ssize_t write(int fd, const void *buf, size_t count);
      int close(int fd);
      struct csvview_pollfd {
        int fd;
        short events;
        short revents;
      };
      int poll(struct csvview_pollfd *fds, unsigned int nfds, int timeout);
    ]]
    )
    if not posix_ok then
      return false
    end
    local probe_ok = pcall(function()
      local fds = ffi.new("int[2]")
      if C.pipe(fds) ~= 0 then
        error("pipe failed")
      end
      C.close(fds[0])
      C.close(fds[1])
    end)
    if not probe_ok then
      return false
    end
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

---@param v ffi.cdata*
---@return integer lo
---@return integer hi
local function u64_split(v)
  local lo = tonumber(v % TWO32) --[[@as integer]]
  local hi = tonumber(v / TWO32) --[[@as integer]]
  return lo, hi
end

---@param fn fun(fd: integer, buf: ffi.cdata*, count: integer): integer
---@param fd integer
---@param buf ffi.cdata*
---@return integer
local function retry_io(fn, fd, buf)
  while true do
    local r = fn(fd, buf, 1)
    if r >= 0 or ffi.errno() ~= EINTR then
      return r
    end
  end
end

--- OS-isolated worker loop executed inside each `vim.uv.new_thread` LuaJIT VM.
--- Must NOT capture any upvalues.
---@param ctrl_lo integer
---@param ctrl_hi integer
---@param ctrl_cdef string
---@param job_cdef string
---@param job_ptr_type string
---@param factory_bc string
local function pool_worker_main(ctrl_lo, ctrl_hi, ctrl_cdef, job_cdef, job_ptr_type, factory_bc)
  local ffi_t = require("ffi")
  local C_t = ffi_t.C
  local is_win = ffi_t.os == "Windows"

  ffi_t.cdef(ctrl_cdef .. "\n" .. job_cdef)

  local k32_t = nil ---@type CsvView.Win32Kernel32?
  local token_buf = nil ---@type ffi.cdata*?
  if is_win then
    ffi_t.cdef([[
      uint32_t WaitForSingleObject(void *h, uint32_t ms);
      int SetEvent(void *h);
    ]])
    k32_t = ffi_t.load("kernel32") --[[@as CsvView.Win32Kernel32]]
  else
    ffi_t.cdef([[
      ssize_t read(int fd, void *buf, size_t count);
      ssize_t write(int fd, const void *buf, size_t count);
    ]])
    token_buf = ffi_t.new("uint8_t[1]")
  end

  local two32 = ffi_t.new("uint64_t", 4294967296)
  local addr = ffi_t.new("uint64_t", ctrl_hi) * two32 + ffi_t.new("uint64_t", ctrl_lo)
  local ctrl = ffi_t.cast("CsvViewWorkerCtrl *", ffi_t.cast("uintptr_t", addr)) --[[@as CsvView.WorkerCtrl]]
  local job = ffi_t.cast(job_ptr_type, ffi_t.cast("uintptr_t", ctrl.payload_ptr))

  local go_handle = is_win and ffi_t.cast("void *", ffi_t.cast("uintptr_t", ctrl.sync_go)) or tonumber(ctrl.sync_go)
  local done_handle = is_win and ffi_t.cast("void *", ffi_t.cast("uintptr_t", ctrl.sync_done))
    or tonumber(ctrl.sync_done)

  local function wait_go()
    if is_win and k32_t then
      k32_t.WaitForSingleObject(go_handle --[[@as ffi.cdata*]], 0xFFFFFFFF)
    else
      repeat
        local r = C_t.read(go_handle, token_buf, 1)
      until r >= 0 or ffi_t.errno() ~= 4
    end
  end

  local function signal_done()
    if is_win and k32_t then
      k32_t.SetEvent(done_handle --[[@as ffi.cdata*]])
    else
      token_buf[0] = 1
      repeat
        local r = C_t.write(done_handle, token_buf, 1)
      until r >= 0 or ffi_t.errno() ~= 4
    end
  end

  local process_fn = nil
  local init_ok, fn_or_err = pcall(function()
    local factory = assert(loadstring(factory_bc))
    return factory(ffi_t)
  end)
  if init_ok and type(fn_or_err) == "function" then
    process_fn = fn_or_err
  end

  while true do
    wait_go()
    if ctrl.stop ~= 0 then
      break
    end
    if process_fn == nil then
      ctrl.had_error = 1
    else
      local ok = pcall(process_fn, job)
      ctrl.had_error = ok and 0 or 1
    end
    signal_done()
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

  pcall(ffi.cdef, job_cdef)
  local size_ok, job_size = pcall(ffi.sizeof, job_type)
  if not size_ok or not job_size or job_size <= 0 then
    return nil
  end

  local dump_ok, factory_bc = pcall(string.dump, opts.worker_factory)
  if not dump_ok or type(factory_bc) ~= "string" then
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
    return nil
  end

  local ctrls = ffi.cast("CsvViewWorkerCtrl *", ctrls_raw) ---@type CsvView.WorkerCtrl[]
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
    _on_slot_free = opts.on_slot_free,
    _closed = false,
    _go_handles = IS_WIN and {} or nil,
    _done_handles = IS_WIN and ffi.new("void *[?]", nworkers) or nil,
    _go_read_fds = not IS_WIN and {} or nil,
    _go_write_fds = not IS_WIN and {} or nil,
    _done_read_fds = not IS_WIN and {} or nil,
    _done_write_fds = not IS_WIN and {} or nil,
    _pollfds = not IS_WIN and ffi.new("struct csvview_pollfd[?]", nworkers) or nil,
    _token = not IS_WIN and ffi.new("uint8_t[1]") or nil,
  }, WorkerPool)

  local created = 0
  local on_slot_init = opts.on_slot_init
  local init_ok = pcall(function()
    for w = 0, nworkers - 1 do
      if IS_WIN then
        local win_k32 = assert(k32)
        local go_ev = win_k32.CreateEventA(nil, 0, 0, nil)
        local done_ev = win_k32.CreateEventA(nil, 0, 0, nil)
        if go_ev == nil or done_ev == nil then
          if go_ev ~= nil then
            win_k32.CloseHandle(go_ev)
          end
          if done_ev ~= nil then
            win_k32.CloseHandle(done_ev)
          end
          error("CreateEventA failed")
        end
        self._go_handles[w] = go_ev
        self._done_handles[w] = done_ev
        ctrls[w].sync_go = M.ptr_to_u64(go_ev)
        ctrls[w].sync_done = M.ptr_to_u64(done_ev)
      else
        local go_fds = ffi.new("int[2]")
        local done_fds = ffi.new("int[2]")
        if C.pipe(go_fds) ~= 0 then
          error("pipe failed")
        end
        if C.pipe(done_fds) ~= 0 then
          C.close(go_fds[0])
          C.close(go_fds[1])
          error("pipe failed")
        end
        self._go_read_fds[w] = go_fds[0]
        self._go_write_fds[w] = go_fds[1]
        self._done_read_fds[w] = done_fds[0]
        self._done_write_fds[w] = done_fds[1]
        self._pollfds[w].fd = done_fds[0]
        self._pollfds[w].events = POLLIN
        self._pollfds[w].revents = 0
        ctrls[w].sync_go = go_fds[0]
        ctrls[w].sync_done = done_fds[1]
      end

      local slot = {
        id = w,
        job = payloads + w,
        ok = true,
      }
      self._slots[w] = slot
      self._free_ids[nworkers - w] = w
      ctrls[w].payload_ptr = M.ptr_to_u64(payloads + w)
      ctrls[w].stop = 0
      ctrls[w].had_error = 0

      if on_slot_init then
        on_slot_init(slot)
      end

      local lo, hi = u64_split(M.ptr_to_u64(ctrls + w))
      self._threads[w + 1] = uv.new_thread(pool_worker_main, lo, hi, CTRL_CDEF, job_cdef, job_ptr_type, factory_bc)
      created = w + 1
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
  local free = self._free_ids
  local n = #free
  if n == 0 then
    return nil
  end
  local id = free[n]
  free[n] = nil
  return self._slots[id]
end

--- Submit a prepared slot to its worker thread. Caller must not touch `slot.job` until `wait_any()` returns it.
---@generic T
---@param self CsvView.WorkerPool<T>
---@param slot CsvView.WorkerSlot<T>
function WorkerPool:submit(slot)
  local w = slot.id
  self._ctrls[w].had_error = 0
  self._in_flight = self._in_flight + 1
  if IS_WIN then
    local win_k32 = k32 --[[@as CsvView.Win32Kernel32]]
    win_k32.SetEvent(self._go_handles[w])
  else
    local tok = self._token --[[@as ffi.cdata*]]
    tok[0] = 1
    retry_io(C.write, self._go_write_fds[w], tok)
  end
end

--- Block until any in-flight worker completes its job and return its slot (or `nil` on OS wait failure).
---@generic T
---@param self CsvView.WorkerPool<T>
---@return CsvView.WorkerSlot<T>?
function WorkerPool:wait_any()
  local w = -1
  if IS_WIN then
    local win_k32 = k32 --[[@as CsvView.Win32Kernel32]]
    local res = win_k32.WaitForMultipleObjects(self._nworkers, self._done_handles --[[@as ffi.cdata*]], 0, 0xFFFFFFFF)
    if res < self._nworkers then
      w = res
    end
  else
    local n = self._nworkers
    local pfds = self._pollfds --[[@as ffi.cdata*]]
    local tok = self._token --[[@as ffi.cdata*]]
    while true do
      for i = 0, n - 1 do
        pfds[i].revents = 0
      end
      local r = C.poll(pfds, n, -1)
      if r > 0 then
        for i = 0, n - 1 do
          if pfds[i].revents ~= 0 then
            retry_io(C.read, self._done_read_fds[i], tok)
            w = i
            break
          end
        end
        if w >= 0 then
          break
        end
      elseif r < 0 and ffi.errno() ~= EINTR then
        break
      end
    end
  end

  if w < 0 then
    return nil
  end
  self._in_flight = self._in_flight - 1
  local slot = self._slots[w]
  slot.ok = self._ctrls[w].had_error == 0
  return slot
end

--- Return a completed (or unused) slot to the idle free list.
---@generic T
---@param self CsvView.WorkerPool<T>
---@param slot CsvView.WorkerSlot<T>
function WorkerPool:release(slot)
  local free = self._free_ids
  free[#free + 1] = slot.id
end

--- Stop all worker threads, join them, invoke `on_slot_free`, and release OS and C memory resources.
--- Safe to call multiple times.
function WorkerPool:shutdown()
  if self._closed then
    return
  end
  self._closed = true
  active_pools[self] = nil

  local n = self._nworkers
  local token = not IS_WIN and ffi.new("uint8_t[1]", 1) or nil

  for w = 0, n - 1 do
    self._ctrls[w].stop = 1
    if IS_WIN then
      if k32 and self._go_handles[w] ~= nil then
        k32.SetEvent(self._go_handles[w])
      end
    elseif token and self._go_write_fds[w] ~= nil then
      retry_io(C.write, self._go_write_fds[w], token)
    end
  end

  for w = 1, n do
    if self._threads[w] then
      pcall(uv.thread_join, self._threads[w])
    end
  end

  local on_slot_free = self._on_slot_free
  for w = 0, n - 1 do
    if on_slot_free and self._slots[w] then
      pcall(on_slot_free, self._slots[w])
    end
    if IS_WIN then
      if k32 then
        if self._go_handles[w] ~= nil then
          k32.CloseHandle(self._go_handles[w])
        end
        if self._done_handles[w] ~= nil then
          k32.CloseHandle(self._done_handles[w])
        end
      end
    else
      if self._go_read_fds[w] ~= nil then
        C.close(self._go_read_fds[w])
      end
      if self._go_write_fds[w] ~= nil then
        C.close(self._go_write_fds[w])
      end
      if self._done_read_fds[w] ~= nil then
        C.close(self._done_read_fds[w])
      end
      if self._done_write_fds[w] ~= nil then
        C.close(self._done_write_fds[w])
      end
    end
  end

  C.free(self._payloads)
  C.free(self._ctrls)
end

return M
