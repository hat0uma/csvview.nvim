local ffi = require("ffi")

local C = ffi.C
local cast = ffi.cast
local u8ptr_t = ffi.typeof("const uint8_t *")

local M = {
  available = nil,
  get_fn = nil,
  len_fn = nil,
}

-- Declare each symbol independently so a prior `ffi.cdef` from another plugin
-- (for example `char *ml_get_buf(...)`) cannot prevent declaring the others.
pcall(ffi.cdef, "void *buflist_findnr(int nr);")
pcall(ffi.cdef, "const uint8_t *ml_get_buf(void *buf, int32_t lnum);")
pcall(ffi.cdef, "int ml_get_buf_len(void *buf, int32_t lnum);")

local fn_ok = pcall(function()
  local raw_get = C.ml_get_buf
  M.len_fn = C.ml_get_buf_len
  -- Always cast to `const uint8_t *` because another plugin may have declared
  -- `ml_get_buf` as returning signed `char *` (where UTF-8 bytes >= 0x80 are negative).
  M.get_fn = function(bptr, lnum)
    return cast(u8ptr_t, raw_get(bptr, lnum))
  end
end)
if not fn_ok then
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

  local test_ok, passed = pcall(function()
    local buf = vim.api.nvim_create_buf(false, true)
    local cleanup_ok, res = pcall(function()
      local s1 = "abc,日本語"
      local s2 = "a\0b"
      vim.api.nvim_buf_set_lines(buf, 0, -1, false, { s1, s2 })
      local bptr = C.buflist_findnr(buf)
      if bptr == nil then
        return false
      end
      local p1 = cast(u8ptr_t, C.ml_get_buf(bptr, 1))
      local n1 = C.ml_get_buf_len(bptr, 1)
      -- Verify unsigned byte indexing on UTF-8 ('日' starts with 0xE6 = 230, never -26).
      if p1 == nil or n1 ~= #s1 or p1[4] ~= 0xE6 or ffi.string(p1, n1) ~= s1 then
        return false
      end
      local p2 = cast(u8ptr_t, C.ml_get_buf(bptr, 2))
      local n2 = C.ml_get_buf_len(bptr, 2)
      if p2 == nil or n2 ~= #s2 then
        return false
      end
      -- Memline stores embedded NUL as LF (0x0A).
      if p2[0] ~= 97 or p2[1] ~= 10 or p2[2] ~= 98 then
        return false
      end
      return true
    end)
    pcall(vim.api.nvim_buf_delete, buf, { force = true })
    return cleanup_ok and res
  end)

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
  local bptr = C.buflist_findnr(bufnr)
  if bptr == nil then
    return nil
  end
  return bptr
end

--- Read line `lnum` (1-based) directly from Neovim's memline without Lua string allocation.
--- Returned pointer is ONLY valid until the next call to get_line or any buffer mutation.
---@param bptr ffi.cdata*
---@param lnum integer
---@return ffi.cdata* ptr const uint8_t*
---@return integer len byte length
function M.get_line(bptr, lnum)
  return cast(u8ptr_t, C.ml_get_buf(bptr, lnum)), C.ml_get_buf_len(bptr, lnum)
end

return M
