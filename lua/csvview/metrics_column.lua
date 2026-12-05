local ffi = require("ffi")
local uint32 = ffi.typeof("uint32_t[?]")
local LIMIT = 4096

---@class CsvView.ColumnStats
local ColumnStats = {}
ColumnStats.__index = ColumnStats

function ColumnStats:new()
  local obj = setmetatable({ version = 0, ncols = 0 }, self)
  obj:reset()
  return obj
end

function ColumnStats:reset()
  if self.ncols > 0 then
    self.version = self.version + 1
  end
  self.cnt, self.cap, self.big, self.max, self.total, self.views = {}, {}, {}, {}, {}, {}
  self.ncols = 0
end

function ColumnStats:add(col, width)
  local total = self.total[col]
  self.total[col] = (total or 0) + 1
  if width < LIMIT then
    local counts, cap = self.cnt[col], self.cap[col] or 0
    if width >= cap then
      local size = math.max(cap, 64)
      while width >= size do
        size = size * 2
      end
      local grown = uint32(size)
      if counts then
        ffi.copy(grown, counts, cap * 4)
      end
      self.cnt[col], self.cap[col] = grown, size
      counts = grown
    end
    counts[width] = counts[width] + 1
  else
    local big = self.big[col]
    if not big then
      big = {}
      self.big[col] = big
    end
    big[width] = (big[width] or 0) + 1
  end
  if col > self.ncols then
    self.ncols = col
    self.version = self.version + 1
  end
  if not total or width > self.max[col] then
    self.max[col] = width
    if self.views[col] then
      self.views[col].max_width = width
    end
    self.version = self.version + 1
  end
end

function ColumnStats:remove(col, width)
  local total = self.total[col] - 1
  local counts, big = self.cnt[col], self.big[col]
  local remaining
  if width < LIMIT then
    remaining = counts[width] - 1
    counts[width] = remaining
  else
    remaining = big[width] - 1
    big[width] = remaining > 0 and remaining or nil
  end

  if total == 0 then
    self.total[col], self.max[col] = nil, nil
    self.cnt[col], self.cap[col], self.big[col] = nil, nil, nil
    self.views[col] = nil
    if col == self.ncols then
      repeat
        col = col - 1
      until col == 0 or self.total[col]
      self.ncols = col
      self.version = self.version + 1
    end
    self.version = self.version + 1
    return
  end

  self.total[col] = total
  if width == self.max[col] and remaining == 0 then
    local largest = 0
    if big then
      for candidate in pairs(big) do
        largest = math.max(largest, candidate)
      end
    end
    if largest == 0 and counts then
      for candidate = math.min(width, self.cap[col]) - 1, 0, -1 do
        if counts[candidate] > 0 then
          largest = candidate
          break
        end
      end
    end
    self.max[col] = largest
    if self.views[col] then
      self.views[col].max_width = largest
    end
    self.version = self.version + 1
  end
end

function ColumnStats:width_count(col, width)
  if width < LIMIT then
    return self.cnt[col][width]
  end
  return self.big[col][width]
end

return ColumnStats
