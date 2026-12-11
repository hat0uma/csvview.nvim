local bit = require("bit")
local ffi = require("ffi")

local C = ffi.C
local band = bit.band
local uv = vim.uv

local IS_WIN = ffi.os == "Windows"
local IS_OSX = ffi.os == "OSX"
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
---@field backend fun(self: CsvView.Semaphore): CsvView.Semaphore.Backend
---@field post fun(self: CsvView.Semaphore)
---@field wait fun(self: CsvView.Semaphore)
---@field trywait fun(self: CsvView.Semaphore): boolean
---@field export fun(self: CsvView.Semaphore): CsvView.Semaphore.Handle
---@field close fun(self: CsvView.Semaphore)

---@class CsvView.SemaphoreModule
---@field available boolean Whether at least one semaphore backend is usable in this environment
---@field backend? CsvView.Semaphore.Backend Default backend selected for this environment
local M = {
  available = false,
  backend = nil,
}

---@type CsvView.Semaphore.Win32Kernel32?
local kernel32 = nil

---@type table<CsvView.Semaphore.Backend, boolean>
local supported_backends = {
  uv = false,
  win32 = false,
  posix = false,
}

--------------------------------------------------------------------------------
-- Backend 1: Native `vim.uv.new_sem` (Neovim 0.11+)
--------------------------------------------------------------------------------

---@class CsvView.UvSemaphore : CsvView.Semaphore
---@field package _closed boolean
---@field package _uv_sem uv.luv_sem_t
local UvSemaphore = {}
UvSemaphore.__index = UvSemaphore

---@return boolean
local function init_uv_backend()
  return uv ~= nil and type(uv.new_sem) == "function"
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

---@param count integer
---@return CsvView.Semaphore?
function UvSemaphore.new(count)
  local ok, uv_sem = pcall(uv.new_sem, count)
  if not ok or not uv_sem then
    return nil
  end
  return setmetatable({
    _closed = false,
    _uv_sem = uv_sem,
  }, UvSemaphore)
end

---@return CsvView.Semaphore.Backend
function UvSemaphore:backend()
  return "uv"
end

function UvSemaphore:post()
  if self._closed then
    return
  end
  self._uv_sem:post()
end

function UvSemaphore:wait()
  if self._closed then
    return
  end
  self._uv_sem:wait()
end

---@return boolean
function UvSemaphore:trywait()
  if self._closed then
    return false
  end
  return self._uv_sem:trywait()
end

---@return CsvView.Semaphore.Handle
function UvSemaphore:export()
  return self._uv_sem
end

function UvSemaphore:close()
  self._closed = true
end

--------------------------------------------------------------------------------
-- Backend 2: Win32 `CreateSemaphoreA` fallback (Neovim 0.10.x on Windows)
--------------------------------------------------------------------------------

---@class CsvView.Win32Semaphore : CsvView.Semaphore
---@field package _closed boolean
---@field package _handle? ffi.cdata*
local Win32Semaphore = {}
Win32Semaphore.__index = Win32Semaphore

---@return boolean
local function init_win32_backend()
  if not IS_WIN then
    return false
  end
  -- Declare each Win32 symbol independently so an existing declaration from another plugin
  -- (e.g. `CloseHandle` or `WaitForSingleObject`) cannot abort unrelated declarations.
  pcall(ffi.cdef, "void *CreateSemaphoreA(void *attrs, long initial_count, long maximum_count, const char *name);")
  pcall(ffi.cdef, "int ReleaseSemaphore(void *h, long release_count, long *prev_count);")
  pcall(ffi.cdef, "uint32_t WaitForSingleObject(void *h, uint32_t ms);")
  pcall(ffi.cdef, "int CloseHandle(void *h);")
  local load_ok, lib = pcall(ffi.load, "kernel32")
  if not load_ok or not lib then
    return false
  end
  local win_lib = lib --[[@as CsvView.Semaphore.Win32Kernel32]]
  local sym_ok = pcall(function()
    return win_lib.CreateSemaphoreA, win_lib.ReleaseSemaphore, win_lib.WaitForSingleObject, win_lib.CloseHandle
  end)
  if not sym_ok then
    return false
  end
  kernel32 = win_lib
  return true
end

--- Upvalue-free worker factory for the Win32 `CreateSemaphoreA` fallback.
---@param worker_ffi table
---@return fun(handle: CsvView.Semaphore.Handle): CsvView.Semaphore.WorkerHandle
local function win32_worker_factory(worker_ffi)
  pcall(worker_ffi.cdef, "int ReleaseSemaphore(void *h, long release_count, long *prev_count);")
  pcall(worker_ffi.cdef, "uint32_t WaitForSingleObject(void *h, uint32_t ms);")
  local worker_kernel32 = worker_ffi.load("kernel32") --[[@as CsvView.Semaphore.Win32Kernel32]]
  local ptr_size = worker_ffi.sizeof("void *")
  local handle_mt = {
    __index = {
      wait = function(self)
        worker_kernel32.WaitForSingleObject(self._handle, 0xFFFFFFFF)
      end,
      post = function(self)
        worker_kernel32.ReleaseSemaphore(self._handle, 1, nil)
      end,
      trywait = function(self)
        return worker_kernel32.WaitForSingleObject(self._handle, 0) == 0
      end,
    },
  }
  return function(handle)
    local box = worker_ffi.new("void *[1]")
    worker_ffi.copy(box, handle --[[@as string]], ptr_size)
    return setmetatable({ _handle = box[0] }, handle_mt)
  end
end

---@param count integer
---@return CsvView.Semaphore?
function Win32Semaphore.new(count)
  local win_kernel32 = kernel32 --[[@as CsvView.Semaphore.Win32Kernel32]]
  local handle = win_kernel32.CreateSemaphoreA(nil, count, SEM_MAX_COUNT, nil)
  if handle == nil then
    return nil
  end
  return setmetatable({
    _closed = false,
    _handle = handle,
  }, Win32Semaphore)
end

---@return CsvView.Semaphore.Backend
function Win32Semaphore:backend()
  return "win32"
end

function Win32Semaphore:post()
  local handle = self._handle
  if self._closed or handle == nil then
    return
  end
  local win_kernel32 = kernel32 --[[@as CsvView.Semaphore.Win32Kernel32]]
  win_kernel32.ReleaseSemaphore(handle, 1, nil)
end

function Win32Semaphore:wait()
  local handle = self._handle
  if self._closed or handle == nil then
    return
  end
  local win_kernel32 = kernel32 --[[@as CsvView.Semaphore.Win32Kernel32]]
  win_kernel32.WaitForSingleObject(handle, INFINITE)
end

---@return boolean
function Win32Semaphore:trywait()
  local handle = self._handle
  if self._closed or handle == nil then
    return false
  end
  local win_kernel32 = kernel32 --[[@as CsvView.Semaphore.Win32Kernel32]]
  return win_kernel32.WaitForSingleObject(handle, 0) == WAIT_OBJECT_0
end

---@return CsvView.Semaphore.Handle
function Win32Semaphore:export()
  local box = ffi.new("void *[1]")
  box[0] = self._handle
  return ffi.string(box, ffi.sizeof("void *") --[[@as integer]])
end

function Win32Semaphore:close()
  if self._closed then
    return
  end
  self._closed = true
  if kernel32 and self._handle ~= nil then
    kernel32.CloseHandle(self._handle)
    self._handle = nil
  end
end

--------------------------------------------------------------------------------
-- Backend 3: POSIX `pipe` fallback (Neovim 0.10.x on Linux/macOS)
--------------------------------------------------------------------------------

---@class CsvView.PosixSemaphore : CsvView.Semaphore
---@field package _closed boolean
---@field package _read_fd? integer
---@field package _write_fd? integer
---@field package _pollfd ffi.cdata*
---@field package _token_buf ffi.cdata*
local PosixSemaphore = {}
PosixSemaphore.__index = PosixSemaphore

---@param io_fn fun(fd: integer, buf: ffi.cdata*, count: integer): integer
---@param fd integer
---@param buf ffi.cdata*
---@return integer
local function retry_io(io_fn, fd, buf)
  while true do
    local res = io_fn(fd, buf, 1)
    if res >= 0 or ffi.errno() ~= EINTR then
      return res
    end
  end
end

---@return boolean
local function init_posix_backend()
  if IS_WIN then
    return false
  end
  -- Declare each POSIX symbol independently so an existing declaration from another plugin
  -- (e.g. `poll` or `struct pollfd`) cannot abort unrelated declarations.
  pcall(ffi.cdef, "int pipe(int fds[2]);")
  pcall(ffi.cdef, "ssize_t read(int fd, void *buf, size_t count);")
  pcall(ffi.cdef, "ssize_t write(int fd, const void *buf, size_t count);")
  pcall(ffi.cdef, "int close(int fd);")
  pcall(ffi.cdef, "struct pollfd { int fd; short events; short revents; };")
  pcall(
    ffi.cdef,
    IS_OSX and "int poll(struct pollfd *fds, unsigned int nfds, int timeout);"
      or "int poll(struct pollfd *fds, unsigned long nfds, int timeout);"
  )
  return pcall(function()
    return C.pipe, C.read, C.write, C.close, C.poll, ffi.sizeof("struct pollfd")
  end)
end

--- Upvalue-free worker factory for the POSIX `pipe` fallback.
---@param worker_ffi table
---@return fun(handle: CsvView.Semaphore.Handle): CsvView.Semaphore.WorkerHandle
local function posix_worker_factory(worker_ffi)
  pcall(worker_ffi.cdef, "ssize_t read(int fd, void *buf, size_t count);")
  pcall(worker_ffi.cdef, "ssize_t write(int fd, const void *buf, size_t count);")
  pcall(worker_ffi.cdef, "struct pollfd { int fd; short events; short revents; };")
  pcall(
    worker_ffi.cdef,
    worker_ffi.os == "OSX" and "int poll(struct pollfd *fds, unsigned int nfds, int timeout);"
      or "int poll(struct pollfd *fds, unsigned long nfds, int timeout);"
  )
  local worker_C = worker_ffi.C
  local worker_band = require("bit").band
  local token_buf = worker_ffi.new("uint8_t[1]", 1)
  local pollfd = worker_ffi.new("struct pollfd[1]")
  local handle_mt = {
    __index = {
      wait = function(self)
        repeat
          local res = worker_C.read(self._read_fd, token_buf, 1)
        until res >= 0 or worker_ffi.errno() ~= 4
      end,
      post = function(self)
        token_buf[0] = 1
        repeat
          local res = worker_C.write(self._write_fd, token_buf, 1)
        until res >= 0 or worker_ffi.errno() ~= 4
      end,
      trywait = function(self)
        pollfd[0].fd = self._read_fd
        pollfd[0].events = 1
        pollfd[0].revents = 0
        local poll_res = worker_C.poll(pollfd, 1, 0)
        if poll_res > 0 and worker_band(pollfd[0].revents, 1) ~= 0 then
          local read_res
          repeat
            read_res = worker_C.read(self._read_fd, token_buf, 1)
          until read_res >= 0 or worker_ffi.errno() ~= 4
          return read_res == 1
        end
        return false
      end,
    },
  }
  return function(handle)
    local fds = worker_ffi.new("int32_t[2]")
    worker_ffi.copy(fds, handle --[[@as string]], 8)
    return setmetatable({ _read_fd = fds[0], _write_fd = fds[1] }, handle_mt)
  end
end

---@param count integer
---@return CsvView.Semaphore?
function PosixSemaphore.new(count)
  local fds = ffi.new("int[2]")
  if C.pipe(fds) ~= 0 then
    return nil
  end
  local token_buf = ffi.new("uint8_t[1]", 1)
  local pollfd = ffi.new("struct pollfd[1]")
  pollfd[0].fd = fds[0]
  pollfd[0].events = POLLIN
  pollfd[0].revents = 0
  for _ = 1, count do
    if retry_io(C.write, fds[1], token_buf) <= 0 then
      C.close(fds[0])
      C.close(fds[1])
      return nil
    end
  end
  return setmetatable({
    _closed = false,
    _read_fd = fds[0],
    _write_fd = fds[1],
    _pollfd = pollfd,
    _token_buf = token_buf,
  }, PosixSemaphore)
end

---@return CsvView.Semaphore.Backend
function PosixSemaphore:backend()
  return "posix"
end

function PosixSemaphore:post()
  local write_fd = self._write_fd
  if self._closed or write_fd == nil then
    return
  end
  self._token_buf[0] = 1
  retry_io(C.write, write_fd, self._token_buf)
end

function PosixSemaphore:wait()
  local read_fd = self._read_fd
  if self._closed or read_fd == nil then
    return
  end
  retry_io(C.read, read_fd, self._token_buf)
end

--- Non-blocking acquire for the POSIX pipe backend.
--- Note: `poll` + blocking `read` assumes a single consumer per semaphore (which holds for `WorkerPool`).
---@return boolean
function PosixSemaphore:trywait()
  local read_fd = self._read_fd
  if self._closed or read_fd == nil then
    return false
  end
  local pollfd = self._pollfd
  pollfd[0].revents = 0
  local poll_res = C.poll(pollfd, 1, 0)
  if poll_res > 0 and band(pollfd[0].revents, POLLIN) ~= 0 then
    return retry_io(C.read, read_fd, self._token_buf) == 1
  end
  return false
end

---@return CsvView.Semaphore.Handle
function PosixSemaphore:export()
  local fds = ffi.new("int32_t[2]")
  fds[0] = self._read_fd --[[@as integer]]
  fds[1] = self._write_fd --[[@as integer]]
  return ffi.string(fds, 8)
end

function PosixSemaphore:close()
  if self._closed then
    return
  end
  self._closed = true
  if self._read_fd ~= nil then
    C.close(self._read_fd)
    self._read_fd = nil
  end
  if self._write_fd ~= nil then
    C.close(self._write_fd)
    self._write_fd = nil
  end
end

--------------------------------------------------------------------------------
-- Backend registry & public module API
--------------------------------------------------------------------------------

---@type table<CsvView.Semaphore.Backend, { new: fun(count: integer): CsvView.Semaphore?, worker_factory: fun(worker_ffi: table): fun(handle: CsvView.Semaphore.Handle): CsvView.Semaphore.WorkerHandle }>
local BACKENDS = {
  uv = { new = UvSemaphore.new, worker_factory = uv_worker_factory },
  win32 = { new = Win32Semaphore.new, worker_factory = win32_worker_factory },
  posix = { new = PosixSemaphore.new, worker_factory = posix_worker_factory },
}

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

--- Return dumped bytecode for the worker-thread attach factory matching `backend`.
--- Inside a worker thread, `loadstring(bc)()(worker_ffi)` yields `attach(handle) -> WorkerHandle`.
---@param backend? CsvView.Semaphore.Backend Defaults to `M.backend`
---@return string?
function M.worker_factory_bc(backend)
  local entry = BACKENDS[backend or M.backend]
  return entry and string.dump(entry.worker_factory) or nil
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
  local sem = BACKENDS[backend].new(count)
  return sem
end

return M
