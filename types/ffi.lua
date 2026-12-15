---@meta
-- LuaJIT cdata can be indexed like arrays and structs, but EmmyLua's `ffi.cdata*` declares no index.
-- Reopen the class so `ptr[i]`, `ptr.field` and `ptr + n` type-check in both EmmyLua and LuaLS.

---@class ffi.cdata*
---@operator add(integer): ffi.cdata*
---@field [integer] any
---@field [string] any
