local BoundaryReconciler = require("csvview.parser.boundary_reconciler")
local Parser = require("csvview.parser")
local Store = require("csvview.store")
local config = require("csvview.config")
local ffi = require("ffi")

local CAP = Store.CAP

--- `bmax` is allocated once a block holds a real record, which every case below sets up.
---@param block CsvView.Store.Block
---@return ffi.cdata*
local function block_bmax(block)
  return assert(block.bmax)
end

---@param lines string[]
---@param parser_opts? table
---@return CsvView.Parser, CsvView.Store
local function make_env(lines, parser_opts)
  local opts = config.get({
    parser = vim.tbl_extend("force", {
      delimiter = ",",
      quote_char = '"',
      comments = { "#" },
      max_lookahead = 50,
    }, parser_opts or {}),
  })
  local parser = Parser.new(lines, opts.parser, opts.parser.quote_char, opts.parser.delimiter --[[@as string]])
  local store = Store:new(1)
  store:reset(#lines)
  return parser, store
end

--- Populate a Store block cleanly with `parser:scan_record` (simulates a worker commit).
---@param parser CsvView.Parser
---@param store CsvView.Store
---@param start_lnum integer
---@param end_lnum integer
local function scan_range_exact(parser, store, start_lnum, end_lnum)
  local lnum = start_lnum
  while lnum <= end_lnum do
    lnum = parser:scan_record(lnum, store.nlines, store, nil) + 1
  end
end

describe("parser.boundary_reconciler", function()
  it("folds slow_rows widths on clean speculation hits without re-scanning other rows", function()
    local lines = {} ---@type string[]
    for i = 1, CAP do
      lines[i] = "a,bb,ccc"
    end
    lines[10] = "日本語テスト,x,y"

    local parser, store = make_env(lines)
    local holders = ffi.new("uint32_t[32]")
    local bmax = ffi.new("int32_t[3]", 1, 2, 3)
    store:commit_uniform_block(1, 3, bmax, 3, holders)

    local state = BoundaryReconciler.new_state()
    state.spec_inq[0] = 0
    state.end_inq[0] = 0
    state.prefix_rows[0] = 0
    state.suffix_start[0] = CAP
    state.slow_rows[0] = { 9 } -- 0-based slot for line 10

    local scanned, mostly_missed = BoundaryReconciler.reconcile(parser, store, nil, 1, 1, CAP, 1, CAP, state)
    assert.equals(CAP, scanned)
    assert.is_false(mostly_missed)
    -- "日本語テスト" has display width 12
    assert.equals(12, block_bmax(store.blocks[1])[0])
    assert.is_true(Store.holder_get(store.blocks[1], 9))
  end)

  it("handles force_repair blocks without leaving placeholders", function()
    local lines = {} ---@type string[]
    for i = 1, CAP + 20 do
      lines[i] = string.format("r%d,val_%d", i, i)
    end
    local parser, store = make_env(lines)
    -- Pre-commit block 2 cleanly, mark block 1 as force_repair
    scan_range_exact(parser, store, CAP + 1, CAP + 20)

    local state = BoundaryReconciler.new_state()
    state.force_repair[0] = true
    state.spec_inq[1] = 0
    state.end_inq[1] = 0
    state.prefix_rows[1] = 0
    state.suffix_start[1] = 20

    local scanned, mostly_missed = BoundaryReconciler.reconcile(parser, store, nil, 1, 1, #lines, 2, #lines, state)
    assert.equals(#lines, scanned)
    assert.is_false(mostly_missed)

    local kind1, nf1, _, _, flags1 = store:line(1)
    assert.equals(Store.SINGLE, kind1)
    assert.equals(2, nf1)
    assert.equals(Store.TERMINATED, flags1)
    assert.is_false(store.blocks[1].all_placeholder)
  end)

  it("resets and repairs a mis-speculated block (need_open ~= guessed_open)", function()
    local lines = {} ---@type string[]
    for i = 1, CAP + 20 do
      lines[i] = "a,b,c"
    end
    lines[CAP] = 'x,"open_across_seam'
    lines[CAP + 1] = "inside_quote,with,commas"
    lines[CAP + 2] = 'close_quote",z'

    local parser, store = make_env(lines)
    -- Block 1 scanned cleanly up to CAP-1 (leaving line CAP as trailing open suffix)
    scan_range_exact(parser, store, 1, CAP - 1)
    -- Block 2 was mistakenly speculated as outside quotes (uniform 3 cols, bogus huge bmax=99)
    local holders = ffi.new("uint32_t[32]")
    local bogus_bmax = ffi.new("int32_t[3]", 99, 99, 99)
    store:commit_uniform_block(2, 3, bogus_bmax, 3, holders)

    local state = BoundaryReconciler.new_state()
    state.spec_inq[0] = 0
    state.end_inq[0] = 1
    state.prefix_rows[0] = 0
    state.suffix_start[0] = CAP - 1 -- 0-based slot for line CAP
    -- Block 2 mis-speculated: guessed_open = false, need_open = true
    state.spec_inq[1] = 0
    state.end_inq[1] = 0
    state.prefix_rows[1] = 0
    state.suffix_start[1] = 20

    local scanned, mostly_missed = BoundaryReconciler.reconcile(parser, store, nil, 1, 1, #lines, 2, #lines, state)
    assert.equals(#lines, scanned)
    assert.is_false(mostly_missed)

    -- Bogus bmax from mis-speculated block 2 must have been wiped by store:reset_block
    assert.is_true(block_bmax(store.blocks[2])[0] < 99)
    local k_start, _, _, aux_start = store:line(CAP)
    local k_mid = store:line(CAP + 1)
    local k_end, nf_end = store:line(CAP + 2)
    assert.equals(Store.ML_START, k_start)
    assert.equals(2, aux_start)
    assert.equals(Store.ML_CONT, k_mid)
    assert.equals(Store.ML_CONT, k_end)
    assert.equals(2, nf_end)
  end)

  it("handles open boundary match vs mismatch (rec_end ~= expected_end) and marks block stale on mismatch", function()
    local lines = {} ---@type string[]
    for i = 1, CAP + 20 do
      lines[i] = "a,b"
    end
    lines[CAP] = 'x,"open'
    lines[CAP + 1] = "mid"
    lines[CAP + 2] = 'close",y'

    -- Case A: exact boundary match (expected_end == CAP + 2)
    do
      local parser, store = make_env(lines)
      scan_range_exact(parser, store, 1, CAP - 1)
      scan_range_exact(parser, store, CAP + 3, #lines)

      local state = BoundaryReconciler.new_state()
      state.spec_inq[0], state.end_inq[0], state.prefix_rows[0], state.suffix_start[0] = 0, 1, 0, CAP - 1
      state.spec_inq[1], state.end_inq[1], state.prefix_rows[1], state.suffix_start[1] = 1, 0, 2, 20

      local scanned = BoundaryReconciler.reconcile(parser, store, nil, 1, 1, #lines, 2, #lines, state)
      assert.equals(#lines, scanned)
      assert.is_false(store.blocks[2].stale)
    end

    -- Case B: boundary mismatch (worker thought prefix_rows == 1, actual rec_end == CAP + 2)
    do
      local parser, store = make_env(lines)
      scan_range_exact(parser, store, 1, CAP - 1)
      scan_range_exact(parser, store, CAP + 2, #lines)

      local state = BoundaryReconciler.new_state()
      state.spec_inq[0], state.end_inq[0], state.prefix_rows[0], state.suffix_start[0] = 0, 1, 0, CAP - 1
      state.spec_inq[1], state.end_inq[1], state.prefix_rows[1], state.suffix_start[1] = 1, 0, 1, 20

      local scanned = BoundaryReconciler.reconcile(parser, store, nil, 1, 1, #lines, 2, #lines, state)
      assert.equals(#lines, scanned)
      assert.is_true(store.blocks[2].stale)
      local k_end = store:line(CAP + 2)
      assert.equals(Store.ML_CONT, k_end)
    end
  end)

  it(
    "handles repaired multiline spilling into next block (both match and mismatch) and trailing slice spill",
    function()
      local lines = {} ---@type string[]
      for i = 1, CAP * 2 + 10 do
        lines[i] = "a,b"
      end
      -- Multiline opens inside force_repair block 1 and spills 3 lines into block 2
      lines[CAP] = 'x,"spill'
      lines[CAP + 1] = "s1"
      lines[CAP + 2] = "s2"
      lines[CAP + 3] = 'close",y'
      -- Trailing open quote at end of slice (CAP * 2) spills past slice into lines CAP*2+1..CAP*2+3
      lines[CAP * 2] = 'p,"tail_spill'
      lines[CAP * 2 + 1] = "t1"
      lines[CAP * 2 + 2] = 't_close",q'

      local parser, store = make_env(lines)
      scan_range_exact(parser, store, CAP + 4, CAP * 2 - 1)

      local state = BoundaryReconciler.new_state()
      state.force_repair[0] = true
      -- Block 2 guessed open with exact prefix_rows = 3, and leaves trailing open quote at CAP * 2
      state.spec_inq[1], state.end_inq[1], state.prefix_rows[1], state.suffix_start[1] = 1, 1, 3, CAP - 1

      local slice_rows = CAP * 2
      local scanned = BoundaryReconciler.reconcile(parser, store, nil, 1, 1, slice_rows, 2, #lines, state)
      -- Trailing open quote at CAP*2 extends scanned past slice_rows to CAP*2+2
      assert.equals(CAP * 2 + 2, scanned)
      assert.is_false(store.blocks[2].stale)
      assert.equals(Store.ML_START, (store:line(CAP * 2)))
      assert.equals(Store.ML_CONT, (store:line(CAP * 2 + 2)))
    end
  )

  it("reports mostly_missed when more than 75% of >= 8 blocks miss", function()
    local num_blocks = 8
    local lines = {} ---@type string[]
    for i = 1, CAP * num_blocks do
      lines[i] = "a,b"
    end
    local parser, store = make_env(lines)
    local state = BoundaryReconciler.new_state()
    for b = 0, num_blocks - 1 do
      state.force_repair[b] = (b < 7) -- 7 / 8 = 87.5% > 75%
      state.spec_inq[b], state.end_inq[b], state.prefix_rows[b], state.suffix_start[b] = 0, 0, 0, CAP
    end
    scan_range_exact(parser, store, CAP * 7 + 1, CAP * 8)

    local scanned, mostly_missed =
      BoundaryReconciler.reconcile(parser, store, nil, 1, 1, #lines, num_blocks, #lines, state)
    assert.equals(#lines, scanned)
    assert.is_true(mostly_missed)
  end)
end)
