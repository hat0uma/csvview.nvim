local RowMapper = require("csvview.metrics_row_mapper")
local Store = require("csvview.store")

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

  it("splits full blocks, shifts line references and holders, and merges after deletion", function()
    local store = Store:new(1)
    local cap = Store.CAP
    store:insert_placeholders(1, cap * 2 + 3)
    for i = 1, store:count() do
      local block, slot = store:commit_structure(i, Store.SINGLE, 0, 0, true, i)
      if i == cap / 2 + 2 then
        Store.holder_set(block, slot)
      end
    end
    local split = cap / 2 + 1
    store:insert_placeholders(split, 2)
    assert.equals(4, #store.blocks)
    assert.is_false(store._uniform)
    local _, nf, _, _, flags = store:line(split)
    assert.equals(0, nf)
    assert.equals(Store.PLACEHOLDER, flags)
    local _, nf_after = store:line(split + 2)
    assert.equals(split, nf_after)
    local _, nf_next_blk = store:line(cap + 3)
    assert.equals(cap + 1, nf_next_blk)
    -- Shifted holder line must still track staleness when overwritten
    local blk_h, slot_h = store:locate(split + 3)
    assert.is_true(Store.holder_get(blk_h, slot_h))

    store:remove(split, 2)
    assert.equals(3, #store.blocks)
    local _, nf_restored = store:line(split)
    assert.equals(split, nf_restored)
    local _, nf_cap1 = store:line(cap + 1)
    assert.equals(cap + 1, nf_cap1)
    assert.is_true(store._uniform)

    store:insert_placeholders(1, cap * 2)
    local _, nf_shifted = store:line(cap * 2 + split)
    assert.equals(split, nf_shifted)
    store:remove(1, cap * 2)
    local _, nf_back = store:line(split)
    assert.equals(split, nf_back)
    store:remove(1, store:count())
    assert.equals(0, store:count())
    assert.equals(0, #store.blocks)
    assert.is_nil(store:locate(1))
  end)

  it("tracks block staleness, comment counts, and uniform block coalescing", function()
    local store = Store:new(1)
    store:insert_placeholders(1, Store.CAP + 10)
    -- Uniform block metadata without allocating lines
    local b1, b2 = store.blocks[1], store.blocks[2]
    b1.all_placeholder, b1.uniform_nf = false, 5
    b2.all_placeholder, b2.uniform_nf = false, 5
    Store.ensure_bmax(b1, 5)
    Store.ensure_bmax(b2, 5)
    b1.bnc, b2.bnc = 5, 5
    b1.bmax[0], b2.bmax[0] = 10, 25
    Store.holder_set(b1, 0)
    Store.holder_set(b2, 0)

    local kind, nf = store:line(500)
    assert.equals(Store.SINGLE, kind)
    assert.equals(5, nf)
    assert.is_nil(b1.lines)

    -- Overwriting a holder marks the block stale and clears the old holder bit
    store:commit_structure(1, Store.COMMENT, 0, 0, false, 0)
    assert.is_true(b1.stale)
    assert.is_false(Store.holder_get(b1, 0))
    assert.equals(1, store.ncomment)

    -- Resetting block maxima clears stale, holders, and bnc
    Store.reset_block_bmax(b1)
    assert.is_false(b1.stale)
    assert.equals(0, b1.bnc)

    -- Removing non-holder lines coalesces adjacent blocks and merges exact bmax
    store:remove(1, 20)
    assert.equals(1, #store.blocks)
    assert.equals(25, store.blocks[1].bmax[0])
    assert.equals(0, store.ncomment)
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
    local first, last = cap - 1, cap * 2 + 3
    for i = first, last do
      local kind = i == first and Store.ML_START or Store.ML_CONT
      local aux = i == first and last - first or i - first
      store:commit_structure(i, kind, aux, 0, true, 1)
    end
    for i = last + 1, cap * 4 do
      store:commit_structure(i, Store.COMMENT, 0, 0, false, 0)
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
