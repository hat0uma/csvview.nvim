---@class CsvView.Tests.SnapshotRow
---@field kind? integer
---@field skipped integer
---@field terminated boolean
---@field aux integer
---@field fields { [1]: integer, [2]: integer, [3]: integer, [4]: boolean }[] offset, end_offset, display_width, is_number

---@class CsvView.Tests.Snapshot
---@field rows CsvView.Tests.SnapshotRow[]
---@field columns (integer?)[]
---@field ncols integer

--- Capture values before the scanner reuses its segment buffer.
---@param metrics CsvView.Metrics
---@return CsvView.Tests.Snapshot
return function(metrics)
  local rows, columns = {}, {}
  for lnum = 1, metrics._store.nlines do
    local kind, count, skipped, terminated, aux = metrics:line_info(lnum)
    local segments, n = metrics:_segments(lnum)
    assert(n == count, "field count mismatch on line " .. lnum)
    local fields = {} ---@type { [1]: integer, [2]: integer, [3]: integer, [4]: boolean }[]
    for i = 1, count do
      local seg = segments[i - 1]
      fields[i] = { seg.offset, seg.end_offset, seg.display_width, seg.is_number ~= 0 }
    end
    rows[lnum] = { kind = kind, skipped = skipped, terminated = terminated, aux = aux, fields = fields }
  end
  for col = 1, metrics:column_count() do
    columns[col] = metrics:column_width(col)
  end
  return { rows = rows, columns = columns, ncols = metrics:column_count() }
end
