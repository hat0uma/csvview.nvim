local ffi = require("ffi")

local C = ffi.C
local uv = vim.uv

local IS_WIN = ffi.os == "Windows"
local EINTR = 4
local POLLIN = 1
local WAIT_OBJECT_0 = 0
local INFINITE = 0xFFFFFFFF
local SEM_MAX_COUNT = 0x7FFFFFFF

---@alias CsvView.Semaphore.Backend "uv"|"win32"|"posix"
---@alias CsvView.Semaphore.Handle uv.luv_sem_t|string

---@class CsvView.Semaphore.Options
---@field backend? CsvView.Semaphore.Backend Explicit backend override (defaults to `"uv"` when available, else OS fallback)

---@class CsvView.Semaphore.WorkerHandle
---@field wait fun(self: CsvView.Semaphore.WorkerHandle)
---@field post fun(self: CsvView.Semaphore.WorkerHandle)
---@field trywait fun(self: CsvView.Semaphore.WorkerHandle): boolean

---@class CsvView.Semaphore.Win32Kernel32
---@field CreateSemaphoreA fun(attrs: ffi.cdata*|nil, initial: integer, maximum: integer, name: string|nil): ffi.cdata*?
---@field ReleaseSemaphore fun(h: ffi.cdata*, release_count: integer, prev_count: ffi.cdata*|nil): integer
---@field WaitForSingleObject fun(h: ffi.cdata*, ms: integer): integer
---@field CloseHandle fun(h: ffi.cdata*): integer

---@class CsvView.Semaphore
---@field package _backend CsvView.Semaphore.Backend
---@field package _closed boolean
---@field package _uv_sem? uv.luv_sem_t
---@field package _win_handle? ffi.cdata*
---@field package _rfd? integer
---@field package _wfd? integer
---@field package _pfd? ffi.cdata*
---@field package _tok? ffi.cdata*
local Semaphore = {}
Semaphore.__index = Semaphore

---@class CsvView.SemaphoreModule
---@field available boolean Whether at least one semaphore backend is usable in this environment
---@field backend? CsvView.Semaphore.Backend Default backend selected for this environment
local M = {
  available = false,
  backend = nil,
}

---@type CsvView.Semaphore.Win32Kernel32?
local k32 = nil

---@type table<CsvView.Semaphore.Backend, boolean>
local supported_backends = {
  uv = false,
  win32 = false,
  posix = false,
}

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

---@return boolean
local function init_uv_backend()
  if not (uv and type(uv.new_sem) == "function") then
    return false
  end
  local ok = pcall(function()
    local s = assert(uv.new_sem(0))
    s:post()
    assert(s:trywait() == true)
    assert(s:trywait() == false)
  end)
  return ok
end

---@return boolean
local function init_win32_backend()
  if not IS_WIN then
    return false
  end
  local cdef_ok = pcall(
    ffi.cdef,
    [[
      void *CreateSemaphoreA(void *attrs, long initial_count, long maximum_count, const char *name);
      int ReleaseSemaphore(void *h, long release_count, long *prev_count);
      uint32_t WaitForSingleObject(void *h, uint32_t ms);
      int CloseHandle(void *h);
    ]]
  )
  if not cdef_ok then
    return false
  end
  local load_ok, lib = pcall(ffi.load, "kernel32")
  if not load_ok or not lib then
    return false
  end
  local win_lib = lib --[[@as CsvView.Semaphore.Win32Kernel32]]
  local probe_ok = pcall(function()
    local h = win_lib.CreateSemaphoreA(nil, 0, SEM_MAX_COUNT, nil)
    if h == nil then
      error("CreateSemaphoreA failed")
    end
    local ok = win_lib.ReleaseSemaphore(h, 1, nil) ~= 0
      and win_lib.WaitForSingleObject(h, 0) == WAIT_OBJECT_0
      and win_lib.WaitForSingleObject(h, 0) ~= WAIT_OBJECT_0
    win_lib.CloseHandle(h)
    if not ok then
      error("Win32 semaphore probe failed")
    end
  end)
  if not probe_ok then
    return false
  end
  k32 = win_lib
  return true
end

---@return boolean
local function init_posix_backend()
  if IS_WIN then
    return false
  end
  local cdef_ok = pcall(
    ffi.cdef,
    [[
      int pipe(int fds[2]);
      ssize_t read(int fd, void *buf, size_t count);
      ssize_t write(int fd, const void *buf, size_t count);
      int close(int fd);
      struct csvview_sem_pollfd {
        int fd;
        short events;
        short revents;
      };
      int poll(struct csvview_sem_pollfd *fds, unsigned int nfds, int timeout);
    ]]
  )
  if not cdef_ok then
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
  return probe_ok
end

local function init()
  supported_backends.uv = init_uv_backend()
  if IS_WIN then
    supported_backends.win32 = init_win32_backend()
  else
    supported_backends.posix = init_posix_backend()
  end

  if supported_backends.uv then
    M.backend = "uv"
  elseif supported_backends.win32 then
    M.backend = "win32"
  elseif supported_backends.posix then
    M.backend = "posix"
  end
  M.available = M.backend ~= nil
end

init()

--- Check whether a specific semaphore backend is supported in this environment.
---@param name CsvView.Semaphore.Backend
---@return boolean
function M.has_backend(name)
  return supported_backends[name] == true
end

--- Upvalue-free worker factory for the native `uv.new_sem` backend.
--- The exported handle is already a `uv.luv_sem_t` userdata with `:wait()`, `:post()`, `:trywait()`.
---@param _ table
---@return fun(handle: CsvView.Semaphore.Handle): CsvView.Semaphore.WorkerHandle
local function uv_worker_factory(_)
  return function(handle)
    return handle --[[@as CsvView.Semaphore.WorkerHandle]]
  end
end

--- Upvalue-free worker factory for the Win32 `CreateSemaphoreA` fallback (Neovim 0.10.x on Windows).
---@param ffi_t table
---@return fun(handle: CsvView.Semaphore.Handle): CsvView.Semaphore.WorkerHandle
local function win32_worker_factory(ffi_t)
  pcall(
    ffi_t.cdef,
    [[
      int ReleaseSemaphore(void *h, long release_count, long *prev_count);
      uint32_t WaitForSingleObject(void *h, uint32_t ms);
    ]]
  )
  local k32_t = ffi_t.load("kernel32") --[[@as CsvView.Semaphore.Win32Kernel32]]
  local ptr_size = ffi_t.sizeof("void *")
  local mt = {
    __index = {
      wait = function(self)
        k32_t.WaitForSingleObject(self._h, 0xFFFFFFFF)
      end,
      post = function(self)
        k32_t.ReleaseSemaphore(self._h, 1, nil)
      end,
      trywait = function(self)
        return k32_t.WaitForSingleObject(self._h, 0) == 0
      end,
    },
  }
  return function(handle)
    local box = ffi_t.new("void *[1]")
    ffi_t.copy(box, handle --[[@as string]], ptr_size)
    return setmetatable({ _h = box[0] }, mt)
  end
end

--- Upvalue-free worker factory for the POSIX `pipe` fallback (Neovim 0.10.x on Linux/macOS).
---@param ffi_t table
---@return fun(handle: CsvView.Semaphore.Handle): CsvView.Semaphore.WorkerHandle
local function posix_worker_factory(ffi_t)
  pcall(
    ffi_t.cdef,
    [[
      ssize_t read(int fd, void *buf, size_t count);
      ssize_t write(int fd, const void *buf, size_t count);
      struct csvview_sem_pollfd {
        int fd;
        short events;
        short revents;
      };
      int poll(struct csvview_sem_pollfd *fds, unsigned int nfds, int timeout);
    ]]
  )
  local C_t = ffi_t.C
  local tok = ffi_t.new("uint8_t[1]", 1)
  local pfd = ffi_t.new("struct csvview_sem_pollfd[1]")
  local mt = {
    __index = {
      wait = function(self)
        repeat
          local r = C_t.read(self._rfd, tok, 1)
        until r >= 0 or ffi_t.errno() ~= 4
      end,
      post = function(self)
        tok[0] = 1
        repeat
          local r = C_t.write(self._wfd, tok, 1)
        until r >= 0 or ffi_t.errno() ~= 4
      end,
      trywait = function(self)
        pfd[0].fd = self._rfd
        pfd[0].events = 1
        pfd[0].revents = 0
        local r = C_t.poll(pfd, 1, 0)
        if r > 0 and pfd[0].revents ~= 0 then
          repeat
            local rd = C_t.read(self._rfd, tok, 1)
          until rd >= 0 or ffi_t.errno() ~= 4
          return true
        end
        return false
      end,
    },
  }
  return function(handle)
    local fds = ffi_t.new("int32_t[2]")
    ffi_t.copy(fds, handle --[[@as string]], 8)
    return setmetatable({ _rfd = fds[0], _wfd = fds[1] }, mt)
  end
end

--- Return dumped bytecode for the worker-thread attach factory matching `backend`.
--- Inside a worker thread, `loadstring(bc)()(ffi_t)` yields `attach(handle) -> WorkerHandle`.
---@param backend? CsvView.Semaphore.Backend Defaults to `M.backend`
---@return string?
function M.worker_factory_bc(backend)
  local b = backend or M.backend
  if b == "uv" then
    return string.dump(uv_worker_factory)
  elseif b == "win32" then
    return string.dump(win32_worker_factory)
  elseif b == "posix" then
    return string.dump(posix_worker_factory)
  end
  return nil
end

--- Create a new cross-thread counting semaphore (API-compatible with `vim.uv.new_sem`).
---@param initial? integer Non-negative initial count (default `0`)
---@param opts? CsvView.Semaphore.Options
---@return CsvView.Semaphore?
function M.new(initial, opts)
  local count = initial ~= nil and math.floor(initial) or 0
  if count < 0 then
    return nil
  end
  local backend = (opts and opts.backend) or M.backend
  if not backend or not supported_backends[backend] then
    return nil
  end

  if backend == "uv" then
    local ok, s = pcall(uv.new_sem, count)
    if not ok or not s then
      return nil
    end
    ---@type CsvView.Semaphore
    return setmetatable({
      _backend = "uv",
      _closed = false,
      _uv_sem = s,
    }, Semaphore)
  elseif backend == "win32" then
    local win_k32 = k32 --[[@as CsvView.Semaphore.Win32Kernel32]]
    local h = win_k32.CreateSemaphoreA(nil, count, SEM_MAX_COUNT, nil)
    if h == nil then
      return nil
    end
    ---@type CsvView.Semaphore
    return setmetatable({
      _backend = "win32",
      _closed = false,
      _win_handle = h,
    }, Semaphore)
  else
    local fds = ffi.new("int[2]")
    if C.pipe(fds) ~= 0 then
      return nil
    end
    local tok = ffi.new("uint8_t[1]", 1)
    local pfd = ffi.new("struct csvview_sem_pollfd[1]")
    pfd[0].fd = fds[0]
    pfd[0].events = POLLIN
    pfd[0].revents = 0
    for _ = 1, count do
      if retry_io(C.write, fds[1], tok) <= 0 then
        C.close(fds[0])
        C.close(fds[1])
        return nil
      end
    end
    ---@type CsvView.Semaphore
    return setmetatable({
      _backend = "posix",
      _closed = false,
      _rfd = fds[0],
      _wfd = fds[1],
      _pfd = pfd,
      _tok = tok,
    }, Semaphore)
  end
end

--- Backend name backing this semaphore instance.
---@return CsvView.Semaphore.Backend
function Semaphore:backend()
  return self._backend
end

--- Increment the semaphore count and wake one blocked waiter (release barrier).
function Semaphore:post()
  local b = self._backend
  if b == "uv" then
    local s = self._uv_sem --[[@as uv.luv_sem_t]]
    s:post()
  elseif b == "win32" then
    local win_k32 = k32 --[[@as CsvView.Semaphore.Win32Kernel32]]
    win_k32.ReleaseSemaphore(self._win_handle --[[@as ffi.cdata*]], 1, nil)
  else
    local tok = self._tok --[[@as ffi.cdata*]]
    tok[0] = 1
    retry_io(C.write, self._wfd --[[@as integer]], tok)
  end
end

--- Decrement the semaphore count, blocking while zero (acquire barrier).
function Semaphore:wait()
  local b = self._backend
  if b == "uv" then
    local s = self._uv_sem --[[@as uv.luv_sem_t]]
    s:wait()
  elseif b == "win32" then
    local win_k32 = k32 --[[@as CsvView.Semaphore.Win32Kernel32]]
    win_k32.WaitForSingleObject(self._win_handle --[[@as ffi.cdata*]], INFINITE)
  else
    local tok = self._tok --[[@as ffi.cdata*]]
    retry_io(C.read, self._rfd --[[@as integer]], tok)
  end
end

--- Attempt to decrement the semaphore without blocking (acquire barrier when `true`).
---@return boolean acquired
function Semaphore:trywait()
  local b = self._backend
  if b == "uv" then
    local s = self._uv_sem --[[@as uv.luv_sem_t]]
    return s:trywait()
  elseif b == "win32" then
    local win_k32 = k32 --[[@as CsvView.Semaphore.Win32Kernel32]]
    return win_k32.WaitForSingleObject(self._win_handle --[[@as ffi.cdata*]], 0) == WAIT_OBJECT_0
  else
    local pfd = self._pfd --[[@as ffi.cdata*]]
    pfd[0].revents = 0
    local r = C.poll(pfd, 1, 0)
    if r > 0 and pfd[0].revents ~= 0 then
      local tok = self._tok --[[@as ffi.cdata*]]
      retry_io(C.read, self._rfd --[[@as integer]], tok)
      return true
    end
    return false
  end
end

--- Export an opaque handle value that can be passed directly as a `vim.uv.new_thread` argument.
---@return CsvView.Semaphore.Handle
function Semaphore:export()
  local b = self._backend
  if b == "uv" then
    return self._uv_sem --[[@as uv.luv_sem_t]]
  elseif b == "win32" then
    local box = ffi.new("void *[1]")
    box[0] = self._win_handle
    return ffi.string(box, ffi.sizeof("void *"))
  else
    local fds = ffi.new("int32_t[2]")
    fds[0] = self._rfd --[[@as integer]]
    fds[1] = self._wfd --[[@as integer]]
    return ffi.string(fds, 8)
  end
end

--- Release underlying OS resources. Safe to call multiple times (no-op on the `"uv"` backend).
function Semaphore:close()
  if self._closed then
    return
  end
  self._closed = true
  local b = self._backend
  if b == "win32" then
    if k32 and self._win_handle ~= nil then
      k32.CloseHandle(self._win_handle)
      self._win_handle = nil
    end
  elseif b == "posix" then
    if self._rfd ~= nil then
      C.close(self._rfd)
      self._rfd = nil
    end
    if self._wfd ~= nil then
      C.close(self._wfd)
      self._wfd = nil
    end
  end
end

return M
