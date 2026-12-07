local ffi = require("ffi")

local C = ffi.C

local M = {
  available = false,
  get_fn = nil,
  len_fn = nil,
}

local function init()
  local ok = pcall(
    ffi.cdef,
    [[
    void *buflist_findnr(int nr);
    const uint8_t *ml_get_buf(void *buf, int32_t lnum);
    int ml_get_buf_len(void *buf, int32_t lnum);
  ]]
  )
  if not ok then
    return false
  end

  -- Runtime ABI smoke test on a temporary scratch buffer:
  -- verifies ASCII, multibyte UTF-8, and embedded NUL (encoded as 0x0A in memline).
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
      local p1 = C.ml_get_buf(bptr, 1)
      local n1 = C.ml_get_buf_len(bptr, 1)
      if p1 == nil or n1 ~= #s1 or ffi.string(p1, n1) ~= s1 then
        return false
      end
      local p2 = C.ml_get_buf(bptr, 2)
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

  if test_ok and passed then
    M.available = true
    M.get_fn = C.ml_get_buf
    M.len_fn = C.ml_get_buf_len
    return true
  end
  return false
end

init()

--- Obtain an opaque Neovim buf_T* pointer for bufnr, or nil if unavailable.
---@param bufnr integer
---@return ffi.cdata*?
function M.get_buf_ptr(bufnr)
  if not M.available then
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
  return C.ml_get_buf(bptr, lnum), C.ml_get_buf_len(bptr, lnum)
end

return M
