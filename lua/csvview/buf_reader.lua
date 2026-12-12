local ffi = require("ffi")

local C = ffi.C
local cast = ffi.cast
local u8ptr_t = ffi.typeof("const uint8_t *")

local M = {}
-- Other plugins may have declared a subset of these symbols already.
pcall(ffi.cdef, "void *buflist_findnr(int nr);")
pcall(ffi.cdef, "const uint8_t *ml_get_buf(void *buf, int32_t lnum);")
pcall(ffi.cdef, "int ml_get_buf_len(void *buf, int32_t lnum);")
local ok, get_line, get_len = pcall(function()
  return C.ml_get_buf, C.ml_get_buf_len
end)
-- Only called once the memline ABI probe has succeeded.
---@cast get_line fun(buf: ffi.cdata*, lnum: integer): ffi.cdata*
---@cast get_len fun(buf: ffi.cdata*, lnum: integer): integer
if not ok then
  M.available = false
end

--- Lazily verify Neovim internal memline ABI on first use (avoids buffer/autocmd side effects at require time).
local function ensure_probed()
  if M.available ~= nil then
    return M.available
  end
  if vim.in_fast_event() then
    return false
  end

  local saved_eventignore = vim.o.eventignore
  vim.o.eventignore = "all"
  local test_ok, passed = pcall(function()
    local buf = vim.api.nvim_create_buf(false, true)
    local cleanup_ok, res = pcall(function()
      local sample1 = "abc,日本語"
      local sample2 = "a\0b"
      vim.api.nvim_buf_set_lines(buf, 0, -1, false, { sample1, sample2 })
      local buf_ptr = C.buflist_findnr(buf)
      if buf_ptr == nil then
        return false
      end
      local line1_ptr = cast(u8ptr_t, get_line(buf_ptr, 1))
      local line1_len = get_len(buf_ptr, 1)
      -- Verify unsigned byte indexing on UTF-8 ('日' starts with 0xE6 = 230, never -26).
      if
        line1_ptr == nil
        or line1_len ~= #sample1
        or line1_ptr[4] ~= 0xE6
        or ffi.string(line1_ptr, line1_len) ~= sample1
      then
        return false
      end
      local line2_ptr = cast(u8ptr_t, get_line(buf_ptr, 2))
      local line2_len = get_len(buf_ptr, 2)
      if line2_ptr == nil or line2_len ~= #sample2 then
        return false
      end
      -- Memline stores embedded NUL as LF (0x0A).
      if line2_ptr[0] ~= 97 or line2_ptr[1] ~= 10 or line2_ptr[2] ~= 98 then
        return false
      end
      return true
    end)
    pcall(vim.api.nvim_buf_delete, buf, { force = true })
    return cleanup_ok and res
  end)
  vim.o.eventignore = saved_eventignore

  M.available = test_ok and passed == true
  return M.available
end

--- Obtain an opaque Neovim buf_T* pointer for bufnr, or nil if unavailable.
---@param bufnr integer
---@return ffi.cdata*?
function M.get_buf_ptr(bufnr)
  if not ensure_probed() then
    return nil
  end
  if not vim.api.nvim_buf_is_valid(bufnr) or not vim.api.nvim_buf_is_loaded(bufnr) then
    return nil
  end
  local buf_ptr = C.buflist_findnr(bufnr)
  if buf_ptr == nil then
    return nil
  end
  return buf_ptr
end

--- Read line `lnum` (1-based) directly from Neovim's memline without Lua string allocation.
--- Returned pointer is ONLY valid until the next call to get_line or any buffer mutation.
---@param buf_ptr ffi.cdata*
---@param lnum integer
---@return ffi.cdata* ptr const uint8_t*
---@return integer len byte length
function M.get_line(buf_ptr, lnum)
  return cast(u8ptr_t, get_line(buf_ptr, lnum)), get_len(buf_ptr, lnum)
end

--- Fetch up to count lines starting at a 1-based line number.
function M.get_lines(bufnr, first, count)
  return vim.api.nvim_buf_get_lines(bufnr, first - 1, first - 1 + count, false)
end

local CHUNK_SIZE = 1000

---@class CsvView.BufferReader
---@field bufnr? integer
---@field lines? string[]
---@field private cache? string[]
---@field private first? integer
---@field private allow_memline boolean
local Reader = {}
Reader.__index = Reader

---@param input integer|string[] Buffer number or in-memory sample
---@param allow_memline boolean
---@return CsvView.BufferReader
function M.new(input, allow_memline)
  if type(input) == "table" then
    return setmetatable({ lines = input, allow_memline = false }, Reader)
  end
  return setmetatable({ bufnr = input, allow_memline = allow_memline }, Reader)
end

---@return integer
function Reader:line_count()
  -- A reader without in-memory lines always has a buffer.
  return self.lines and #self.lines or vim.api.nvim_buf_line_count(self.bufnr --[[@as integer]])
end

function Reader:invalidate()
  self.cache = nil
end

---@return ffi.cdata*? buf_ptr nil when lines must be read through the API
function Reader:buf_ptr()
  if self.allow_memline then
    return M.get_buf_ptr(self.bufnr --[[@as integer]])
  end
end

--- Keep the backing Lua strings alive until the next read or invalidation.
function Reader:line_ptr(lnum, buf_ptr)
  if buf_ptr ~= nil then
    local ptr, len = M.get_line(buf_ptr, lnum)
    return ptr, len, true
  end
  local line
  if self.lines then
    line = self.lines[lnum]
  else
    local first = self.first
    if not self.cache or not first or lnum < first or lnum >= first + #self.cache then
      self.cache = M.get_lines(self.bufnr, lnum, CHUNK_SIZE)
      self.first = lnum
    end
    line = self.cache[lnum - self.first + 1]
  end
  if not line then
    return nil, 0, false
  end
  return cast(u8ptr_t, line), #line, false
end

return M
