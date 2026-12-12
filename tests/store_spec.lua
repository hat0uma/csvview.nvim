local Store = require("csvview.store")

--- `bmax` is allocated by `Store.ensure_bmax()`, which every caller below has run.
---@param block CsvView.Store.Block
---@return ffi.cdata*
local function bmax(block)
  return assert(block.bmax)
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

  it("splits full blocks, shifts line references and holders, and merges after deletion", function()
    local store = Store:new(1)
    local cap = Store.CAP
    store:insert_placeholders(1, cap * 2 + 3)
    for i = 1, store.nlines do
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
    assert.is_true(Store.holder_get(assert(blk_h), slot_h))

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
    store:remove(1, store.nlines)
    assert.equals(0, store.nlines)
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
    bmax(b1)[0], bmax(b2)[0] = 10, 25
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

    -- Resetting block maxima clears stale, holders, and bnc
    Store.reset_block_bmax(b1)
    assert.is_false(b1.stale)
    assert.equals(0, b1.bnc)

    -- Removing non-holder lines coalesces adjacent blocks and merges exact bmax
    store:remove(1, 20)
    assert.equals(1, #store.blocks)
    assert.equals(25, bmax(store.blocks[1])[0])
  end)

  it("commits uniform blocks, non-uniform row blocks, folds widths, and resets blocks cleanly", function()
    local ffi = require("ffi")
    local store = Store:new(1)
    store:insert_placeholders(1, Store.CAP + 4)
    assert.is_true(store:is_uniform())

    -- 1. Uniform block commit
    local holders = ffi.new("uint32_t[32]")
    holders[0] = 1 -- slot 0 is a holder
    local col_max = ffi.new("int32_t[2]", 5, 8)
    store:commit_uniform_block(1, 2, col_max, 2, holders)
    assert.is_nil(store.blocks[1].lines)
    assert.equals(2, store.blocks[1].uniform_nf)
    assert.equals(5, bmax(store.blocks[1])[0])
    assert.equals(8, bmax(store.blocks[1])[1])
    assert.is_true(Store.holder_get(store.blocks[1], 0))

    -- 2. Fold widths raises bmax and marks slot as holder
    local widths = ffi.new("int32_t[2]", 12, 3)
    store:fold_block_widths(1, 10, 0, widths, 0, 2)
    assert.equals(12, bmax(store.blocks[1])[0])
    assert.equals(8, bmax(store.blocks[1])[1])
    assert.is_true(Store.holder_get(store.blocks[1], 10))

    -- Re-committing with fewer columns clears previously populated trailing bmax entries to -1
    local narrow_max = ffi.new("int32_t[1]", 4)
    store:commit_uniform_block(1, 1, narrow_max, 1, holders)
    assert.equals(4, bmax(store.blocks[1])[0])
    assert.equals(-1, bmax(store.blocks[1])[1])

    -- 3. Non-uniform block rows commit (prefix placeholder + comment + continuation + suffix placeholder)
    local nf_arr = ffi.new("uint32_t[4]", 0, 0, 2, 0)
    local aux_arr = ffi.new("int32_t[4]", 0, 0, 1, 0)
    local skip_arr = ffi.new("int32_t[4]", 0, 0, 1, 0)
    local kind_arr = ffi.new("uint8_t[4]", Store.SINGLE, Store.COMMENT, Store.ML_CONT, Store.SINGLE)
    local flag_arr = ffi.new("uint8_t[4]", 0, 0, Store.TERMINATED, 0)
    store:commit_block_rows(2, 1, 3, nf_arr, aux_arr, skip_arr, kind_arr, flag_arr, col_max, 2, holders)
    assert.equals(1, store.ncont)
    local _, _, _, _, fl0 = store:line(Store.CAP + 1)
    assert.equals(Store.PLACEHOLDER, fl0)
    assert.equals(Store.COMMENT, (store:line(Store.CAP + 2)))
    assert.equals(Store.ML_CONT, (store:line(Store.CAP + 3)))
    local _, _, _, _, fl3 = store:line(Store.CAP + 4)
    assert.equals(Store.PLACEHOLDER, fl3)

    -- 4. Mark stale & reset block restores placeholders and decrements counts
    store:mark_block_stale(2)
    assert.is_true(store.blocks[2].stale)
    store:reset_block(2)
    assert.is_false(store.blocks[2].stale)
    assert.is_true(store.blocks[2].all_placeholder)
    assert.equals(0, store.ncont)
    assert.equals(0, store.blocks[2].bnc)
  end)

  it("compacts only blocks whose rows are all terminated single lines with one field count", function()
    local store = Store:new(1)
    store:insert_placeholders(1, Store.CAP + 4)
    for lnum = 1, Store.CAP - 1 do
      store:commit_structure(lnum, Store.SINGLE, 0, 0, true, 3)
    end
    -- The last row is still a placeholder.
    assert.is_false(store:compact_block(1))
    store:commit_structure(Store.CAP, Store.SINGLE, 0, 0, true, 3)
    assert.is_true(store:compact_block(1))
    assert.is_nil(store.blocks[1].lines)
    assert.equals(3, store.blocks[1].uniform_nf)
    assert.same({ Store.SINGLE, 3, 0, 0, Store.TERMINATED }, { store:line(Store.CAP) })
    -- Already compact
    assert.is_false(store:compact_block(1))

    -- A different field count, a comment, an unterminated row or a multiline record keeps the array.
    local rows = {
      { Store.SINGLE, 0, 0, true, 2 },
      { Store.COMMENT, 0, 0, false, 0 },
      { Store.SINGLE, 0, 0, false, 3 },
      { Store.ML_START, 1, 0, true, 3 },
    }
    for _, row in ipairs(rows) do
      for lnum = Store.CAP + 1, Store.CAP + 4 do
        store:commit_structure(lnum, Store.SINGLE, 0, 0, true, 3)
      end
      store:commit_structure(Store.CAP + 2, unpack(row))
      assert.is_false(store:compact_block(2))
      assert.is_not_nil(store.blocks[2].lines)
    end
  end)
end)

describe("row mapper", function()
  it("maps single-line rows without consulting blocks or prefixes", function()
    local store = Store:new(1)
    store:insert_placeholders(1, Store.CAP * 2)
    ---@diagnostic disable-next-line: duplicate-set-field
    store.locate = function()
      error("the identity path should not locate a block")
    end
    ---@diagnostic disable-next-line: duplicate-set-field
    store.prefixes = store.locate
    for _, i in ipairs({ 1, Store.CAP, Store.CAP + 1, store.nlines }) do
      assert.equals(i, store:physical_to_logical(i))
      assert.equals(i, store:logical_to_physical(i))
    end
    assert.is_nil(store:physical_to_logical(store.nlines + 1))
    assert.is_nil(store:logical_to_physical(store.nlines + 1))
  end)

  it("maps across blocks of comments and continuations before and after a splice", function()
    local store = Store:new(1)
    local cap = Store.CAP
    local n = cap * 4 + 3
    store:insert_placeholders(1, n)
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
      local logical = 0
      for i = 1, store.nlines do
        local kind = store:line(i)
        if kind ~= Store.ML_CONT then
          logical = logical + 1
          assert.equals(i, store:logical_to_physical(logical))
        else
          assert.same({ first, last }, { store:record_range(i) })
        end
        assert.equals(logical, store:physical_to_logical(i))
      end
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
