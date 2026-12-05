local ColumnStats = require("csvview.metrics_column")
local RowMapper = require("csvview.metrics_row_mapper")
local Store = require("csvview.store")
local ffi = require("ffi")

local segments = ffi.typeof([[
  struct {
    uint32_t offset;
    uint32_t end_offset;
    uint32_t display_width;
    uint8_t is_number;
  }[?]
]])

local function fields(count)
  local buffer = segments(count)
  for i = 0, count - 1 do
    buffer[i].offset, buffer[i].end_offset = 2 * i, 2 * i + 1
    buffer[i].display_width = 1
  end
  return buffer
end

local function field(store, line, index)
  return { store:field(line, index) }
end

describe("compact line store", function()
  it("can be reloaded without redefining a named FFI type", function()
    local module_name = "csvview.store"
    local loaded = package.loaded[module_name]
    package.loaded[module_name] = nil
    local ok, reloaded = pcall(require, module_name)
    package.loaded[module_name] = loaded

    assert.is_true(ok, reloaded)
    assert.is_table(reloaded:new(1))
  end)

  it("splits full blocks, shifts line references, and merges after deletion", function()
    local store = Store:new(1)
    local cap = Store.CAP
    local data = fields(1)
    store:insert_placeholders(1, cap * 2 + 3)
    for i = 1, store:count() do
      data[0].end_offset, data[0].display_width = i, i
      store:commit_line(i, Store.SINGLE, 0, 0, true, data, 0, 1)
    end
    local split = cap / 2 + 1
    store:insert_placeholders(split, 2)
    assert.equals(4, #store.blocks)
    assert.is_false(store._uniform)
    local _, nf, _, _, flags = store:line(split)
    assert.equals(0, nf)
    assert.equals(Store.PLACEHOLDER, flags)
    assert.same({ 0, split, split, false }, field(store, split + 2, 1))
    assert.same({ 0, cap + 1, cap + 1, false }, field(store, cap + 3, 1))
    store:remove(split, 2)
    assert.equals(3, #store.blocks)
    assert.same({ 0, split, split, false }, field(store, split, 1))
    assert.same({ 0, cap + 1, cap + 1, false }, field(store, cap + 1, 1))
    assert.is_true(store._uniform)

    store:insert_placeholders(1, cap * 2)
    assert.same({ 0, split, split, false }, field(store, cap * 2 + split, 1))
    store:remove(1, cap * 2)
    assert.same({ 0, split, split, false }, field(store, split, 1))
    store:remove(1, store:count())
    assert.equals(0, store:count())
    assert.equals(0, #store.blocks)
    assert.is_nil(store:locate(1))
  end)

  it("keeps offsets and exact wide widths through promotion, overwrite, and compaction", function()
    local store = Store:new(1)
    local data = fields(64)
    store:insert_placeholders(1, Store.CAP + 1)
    for i = 1, 100 do
      store:commit_line(i, Store.SINGLE, 0, 0, true, data, 0, 64)
    end
    local block = store.blocks[1]
    assert.is_false(block.fend_is32)
    data[0].end_offset, data[0].display_width, data[0].is_number = 65535, 32767, 1
    data[1].offset, data[1].end_offset, data[1].display_width = 65536, 70000, 4464
    store:commit_line(99, Store.SINGLE, 0, 0, true, data, 0, 2)
    assert.is_true(block.fend_is32)
    assert.is_false(store.blocks[2].fend_is32)
    assert.same({ 0, 65535, 32767, true }, field(store, 99, 1))
    assert.same({ 65536, 70000, 4464, false }, field(store, 99, 2))
    assert.same({ 126, 127, 1, false }, field(store, 100, 64))

    for i = 1, 75 do
      store:commit_line(i, Store.COMMENT, 0, 0, false, nil, 0, 0)
    end
    assert.is_true(block.fused < 4096)
    assert.same({ 65536, 70000, 4464, false }, field(store, 99, 2))
    store:commit_line(99, Store.SINGLE, 0, 0, true, fields(1), 0, 1)
    store:shrink_to_fit()
    assert.is_nil(block.wide)
    assert.equals(block.fused, block.fcap)
    assert.same({ 0, 1, 1, false }, field(store, 99, 1))
    assert.is_nil(store:field(99, 2))
    assert.equals(75, store.ncomment)
  end)

  it("reconstructs field starts for a multi-byte delimiter and empty segments", function()
    local store = Store:new(3)
    store:insert_placeholders(1, 1)
    local data = fields(3)
    data[0].end_offset, data[0].display_width = 0, 0
    data[1].offset, data[1].end_offset = 3, 4
    data[2].offset, data[2].end_offset, data[2].display_width = 7, 7, 0
    store:commit_line(1, Store.SINGLE, 0, 0, true, data, 0, 3)
    assert.same({ 0, 0, 0, false }, field(store, 1, 1))
    assert.same({ 3, 4, 1, false }, field(store, 1, 2))
    assert.same({ 7, 7, 0, false }, field(store, 1, 3))
  end)
end)

describe("row mapper", function()
  it("maps single-line rows without consulting blocks or prefixes", function()
    local store = Store:new(1)
    store:insert_placeholders(1, Store.CAP * 2)
    local mapper = RowMapper:new(store)
    store.locate = function()
      error("the identity path should not locate a block")
    end
    store.prefixes = store.locate
    for _, i in ipairs({ 1, Store.CAP, Store.CAP + 1, store:count() }) do
      assert.equals(i, mapper:physical_to_logical(i))
      assert.equals(i, mapper:logical_to_physical(i))
    end
    assert.is_nil(mapper:physical_to_logical(store:count() + 1))
    assert.is_nil(mapper:logical_to_physical(store:count() + 1))
  end)

  it("maps across blocks of comments and continuations before and after a splice", function()
    local store = Store:new(1)
    local cap = Store.CAP
    local n = cap * 4 + 3
    store:insert_placeholders(1, n)
    local mapper = RowMapper:new(store)
    local data = fields(1)
    local first, last = cap - 1, cap * 2 + 3
    for i = first, last do
      local kind = i == first and Store.ML_START or Store.ML_CONT
      local aux = i == first and last - first or i - first
      store:commit_line(i, kind, aux, 0, true, data, 0, 1)
    end
    for i = last + 1, cap * 4 do
      store:commit_line(i, Store.COMMENT, 0, 0, false, nil, 0, 0)
    end

    local function check()
      local logical, data_row = 0, 0
      for i = 1, store:count() do
        local kind = store:line(i)
        if kind ~= Store.ML_CONT then
          logical = logical + 1
          assert.equals(i, mapper:logical_to_physical(logical))
          if kind ~= Store.COMMENT then
            data_row = data_row + 1
            assert.equals(i, mapper:logical_to_physical(data_row, true))
          end
        else
          assert.same({ first, last }, { mapper:get_logical_row_range(i) })
        end
        assert.equals(logical, mapper:physical_to_logical(i))
      end
      assert.equals("multiline_start", mapper:get_row_by_row_idx(first).type)
      assert.equals("singleline", mapper:get_row_by_row_idx(data_row).type)
      assert.is_nil(mapper:get_row_by_row_idx(data_row + 1))
    end

    check()
    store:insert_placeholders(2, 7)
    first, last = first + 7, last + 7
    check()
    store:remove(2, 7)
    first, last = first - 7, last - 7
    check()
  end)
end)

describe("column histogram", function()
  it("shrinks from sparse to dense maxima, including zero-width cells", function()
    local stats = ColumnStats:new()
    for _, width in ipairs({ 0, 4095, 4096, 70000, 70000 }) do
      stats:add(1, width)
    end
    stats:add(3, 0)
    assert.equals(3, stats.ncols)
    assert.equals(0, stats.max[3])
    stats:remove(3, 0)
    assert.equals(1, stats.ncols)
    local version = stats.version
    stats:remove(1, 70000)
    assert.equals(version, stats.version)
    for _, pair in ipairs({ { 70000, 4096 }, { 4096, 4095 }, { 4095, 0 } }) do
      stats:remove(1, pair[1])
      assert.equals(pair[2], stats.max[1])
    end
    stats:remove(1, 0)
    assert.equals(0, stats.ncols)
    assert.is_nil(stats.max[1])
  end)
end)
