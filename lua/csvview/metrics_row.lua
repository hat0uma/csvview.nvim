local Store = require("csvview.store")
local band = require("bit").band

---@class CsvView.Metrics.Field
---@field offset integer
---@field len integer
---@field display_width integer
---@field is_number boolean

---@class CsvView.Metrics.Row
---@field type "comment" | "singleline" | "multiline_start" | "multiline_continuation"
---@field terminated boolean
---@field end_loffset integer
---@field start_loffset integer
---@field skipped_ncol integer
---@field private _store CsvView.Store
---@field private _lnum integer
local RowRef = {}
local names = { [0] = "comment", "singleline", "multiline_start", "multiline_continuation" }

local mt = {
  __index = function(row, key)
    local method = RowRef[key]
    if method then
      return method
    end
    local kind, _, skipped, aux, flags = row._store:line(row._lnum)
    if key == "type" then
      return names[kind]
    elseif key == "terminated" then
      return (kind == Store.ML_START or kind == Store.ML_CONT) and band(flags, Store.TERMINATED) ~= 0
    elseif key == "end_loffset" then
      if kind == Store.ML_START then
        return aux
      elseif kind == Store.ML_CONT then
        local _, end_lnum = row._store:record_range(row._lnum)
        return end_lnum - row._lnum
      end
      error("end_loffset is only valid for multiline rows")
    elseif key == "start_loffset" or key == "skipped_ncol" then
      if kind == Store.ML_CONT then
        return key == "start_loffset" and aux or skipped
      end
      error(key .. " is only valid for multiline continuation rows")
    end
  end,
}

function RowRef:new(store, lnum, metrics)
  return setmetatable({ _store = store, _lnum = lnum, _metrics = metrics }, mt)
end

function RowRef:get_type()
  return self.type
end

function RowRef:field(col_idx)
  local idx = col_idx - self:col_offset()
  local start, finish, width, numeric
  if self._metrics then
    start, finish, width, numeric = self._metrics:field_bounds(self._lnum, idx)
  else
    start, finish, width, numeric = self._store:field(self._lnum, idx)
  end
  if start then
    return { offset = start, len = finish - start, display_width = width, is_number = numeric }
  end
end

function RowRef:field_count()
  local _, nf = self._store:line(self._lnum)
  return nf
end

function RowRef:col_offset()
  local _, _, skipped = self._store:line(self._lnum)
  return skipped
end

function RowRef:iter()
  local col = self:col_offset()
  local last = col + self:field_count()
  return function()
    if col < last then
      col = col + 1
      return col, self:field(col)
    end
  end
end

return RowRef
