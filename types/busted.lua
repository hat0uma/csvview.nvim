---@meta
-- Type stubs for the busted/luassert API that plenary's test harness provides.
-- Shared by EmmyLua (.emmyrc.json) and LuaLS (.luarc.json). Only what the tests use is declared;
-- add entries here when a test starts using another assertion.

---@param name string
---@param fn fun()
function describe(name, fn) end

---@param name string
---@param fn fun()
function it(name, fn) end

---@param fn fun()
function before_each(fn) end

---@param fn fun()
function after_each(fn) end

---@class csvview.test.Assertions
---@field equal fun(expected: any, actual: any, message?: string)
---@field equals fun(expected: any, actual: any, message?: string)
---@field not_equals fun(expected: any, actual: any, message?: string)
---@field same fun(expected: any, actual: any, message?: string)
---@field matches fun(pattern: string, actual: string, init?: integer, plain?: boolean, message?: string)
---@field is_true fun(value: any, message?: string)
---@field is_false fun(value: any, message?: string)
---@field is_nil fun(value: any, message?: string)
---@field is_not_nil fun(value: any, message?: string)
---@field not_nil fun(value: any, message?: string)
---@field is_table fun(value: any, message?: string)
---@field has_error fun(fn: function, err?: any, message?: string)
---@field errors fun(fn: function, err?: any, message?: string)
---@field are_same fun(expected: any, actual: any, message?: string)
---@field are_nil fun(value: any, message?: string)

---@class csvview.test.Luassert: csvview.test.Assertions
---@overload fun(v: any, message?: any, ...: any): any
---@field are csvview.test.Assertions
---@field is csvview.test.Assertions
---@field has csvview.test.Assertions
---@field has_no csvview.test.Assertions

---@type csvview.test.Luassert
---@diagnostic disable-next-line: missing-fields
assert = {}
