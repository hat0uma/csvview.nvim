local Store = require("csvview.store")
local buf_reader = require("csvview.buf_reader")
local ffi = require("ffi")
local width_mod = require("csvview.width")

local C = ffi.C
local CAP = Store.CAP
local COMMENT, ML_CONT = Store.COMMENT, Store.ML_CONT
local ensure_bmax = Store.ensure_bmax
local materialize_lazy_block = Store.materialize_lazy_block

local M = {
  available = false,
  has_avx2 = false,
}

local ABI_VERSION = 2
local lib = nil
local engine = nil

-- Reusable FFI out-parameters (zero per-call allocation).
local out_bmax = ffi.new("const int32_t *[1]")
local out_holders = ffi.new("const uint32_t *[1]")
local out_nf = ffi.new("const uint32_t *[1]")
local out_aux = ffi.new("const int32_t *[1]")
local out_skipped = ffi.new("const int32_t *[1]")
local out_kind = ffi.new("const uint8_t *[1]")
local out_flags = ffi.new("const uint8_t *[1]")
local out_uniform = ffi.new("uint8_t[1]")
local out_uniform_nf = ffi.new("uint32_t[1]")
local out_scanned = ffi.new("uint32_t[1]")

local c_get_fn = nil
local c_cells_fn = nil
local c_composed_fn = nil
local c_width_fn = nil

local function find_lib_path()
  local src = debug.getinfo(1, "S").source
  if not src or src:sub(1, 1) ~= "@" then
    return nil
  end
  local root = vim.fn.fnamemodify(src:sub(2), ":p:h:h:h")
  local is_win = vim.fn.has("win32") == 1 or vim.fn.has("win64") == 1
  local is_mac = vim.fn.has("mac") == 1
  local ext = is_win and "dll" or (is_mac and "dylib" or "so")
  local path = root .. "/build/csvview_native." .. ext
  if vim.uv.fs_stat(path) then
    return path
  end
  return nil
end

local function init()
  if os.getenv("CSVVIEW_NO_NATIVE") == "1" then
    return false
  end
  if not (buf_reader.available and width_mod.has_linetabsize and width_mod.has_utf_cells) then
    return false
  end
  local path = find_lib_path()
  if not path then
    return false
  end

  local cdef_ok = pcall(
    ffi.cdef,
    [[
    typedef struct CsvViewEngine CsvViewEngine;
    typedef const unsigned char *(*csvview_get_line_fn)(void *, int32_t);
    typedef int (*csvview_utf_fn)(const unsigned char *);
    typedef int (*csvview_width_fn)(int, const unsigned char *);

    uint32_t csvview_engine_abi_version(void);
    CsvViewEngine *csvview_engine_new(uint32_t workers);
    void csvview_engine_free(CsvViewEngine *e);
    int csvview_engine_scan(
      CsvViewEngine *e,
      void *buf,
      csvview_get_line_fn get,
      csvview_utf_fn cells,
      csvview_utf_fn composed,
      csvview_width_fn width,
      uint8_t *cw,
      uint32_t start_lnum,
      uint32_t nrows,
      uint32_t total_lines,
      const unsigned char *delim,
      uint32_t dlen,
      unsigned char quote,
      uint32_t lookahead,
      uint32_t comment_lines,
      const unsigned char *const *comment_prefixes,
      const uint32_t *comment_lens,
      uint32_t ncomments,
      uint32_t *out_scanned
    );
    uint32_t csvview_engine_block(
      const CsvViewEngine *e,
      uint32_t i,
      const int32_t **bmax,
      const uint32_t **holders,
      const uint32_t **nf,
      const int32_t **aux,
      const int32_t **skipped,
      const uint8_t **kind,
      const uint8_t **flags,
      uint8_t *uniform,
      uint32_t *uniform_nf
    );
    int csvview_engine_has_avx2(const CsvViewEngine *e);
  ]]
  )
  if not cdef_ok then
    return false
  end

  local load_ok, loaded = pcall(ffi.load, path)
  if not load_ok or not loaded then
    return false
  end

  local abi_ok, abi_ver = pcall(function()
    return loaded.csvview_engine_abi_version()
  end)
  if not abi_ok or abi_ver ~= ABI_VERSION then
    return false
  end

  local fn_ok = pcall(function()
    c_get_fn = ffi.cast("csvview_get_line_fn", C.ml_get_buf)
    c_cells_fn = ffi.cast("csvview_utf_fn", C.utf_ptr2cells)
    c_composed_fn = ffi.cast("csvview_utf_fn", C.utfc_ptr2len)
    c_width_fn = ffi.cast("csvview_width_fn", C.linetabsize_col)
  end)
  if not fn_ok then
    return false
  end

  lib = loaded
  M.available = true
  return true
end

init()

local function get_engine()
  if engine ~= nil then
    return engine
  end
  if not lib then
    return nil
  end
  local workers = tonumber(os.getenv("CSVVIEW_NATIVE_WORKERS"))
  if not workers then
    local cpus = vim.uv.available_parallelism and vim.uv.available_parallelism() or 4
    workers = math.max(2, math.min(4, math.floor(cpus / 2)))
  end
  local e = lib.csvview_engine_new(workers)
  if e == nil then
    M.available = false
    return nil
  end
  engine = ffi.gc(e, lib.csvview_engine_free)
  M.has_avx2 = lib.csvview_engine_has_avx2(engine) ~= 0
  return engine
end

--- Scan a block-aligned range `[start_lnum, start_lnum + nrows - 1]` using the native SIMD pipeline
--- and populate `store.blocks[first_bidx .. first_bidx + scanned_blocks - 1]` directly.
--- Returns the number of cleanly committed lines (`0..nrows`, always ending on a record boundary),
--- or nil on error/unavailable so caller falls back to the LuaJIT scanner.
---@param scanner CsvView.Scanner
---@param store CsvView.Store
---@param bptr ffi.cdata*
---@param start_lnum integer 1-based, must satisfy `(start_lnum - 1) % Store.CAP == 0`
---@param nrows integer
---@param total_lines integer
---@return integer? scanned_lines
function M.scan_range(scanner, store, bptr, start_lnum, nrows, total_lines)
  if not M.available or bptr == nil or nrows <= 0 or not store._uniform then
    return nil
  end
  if (start_lnum - 1) % CAP ~= 0 or scanner._custom_is_comment then
    return nil
  end
  local eng = get_engine()
  if eng == nil then
    return nil
  end

  local ncomments = scanner._ncomments
  local c_prefixes = nil
  local c_lens = nil
  if ncomments > 0 then
    c_prefixes = ffi.new("const unsigned char *[?]", ncomments)
    c_lens = ffi.new("uint32_t[?]", ncomments)
    local prefixes = scanner._comment_prefixes
    for k = 1, ncomments do
      c_prefixes[k - 1] = ffi.cast("const unsigned char *", prefixes[k])
      c_lens[k - 1] = #prefixes[k]
    end
  end

  out_scanned[0] = 0
  local ok = lib.csvview_engine_scan(
    eng,
    bptr,
    c_get_fn,
    c_cells_fn,
    c_composed_fn,
    c_width_fn,
    width_mod.table,
    start_lnum,
    nrows,
    total_lines,
    scanner._delim_ffi,
    scanner._delim_len,
    scanner._quote_byte,
    scanner._max_lookahead,
    scanner._comment_lines or 0,
    c_prefixes,
    c_lens,
    ncomments,
    out_scanned
  )
  if ok == 0 then
    return nil
  end

  local scanned = out_scanned[0]
  if scanned == 0 then
    return 0
  end

  local blocks = store.blocks
  local first_bidx = math.floor((start_lnum - 1) / CAP) + 1
  local nblocks = math.floor((scanned + CAP - 1) / CAP)
  local added_cont = 0
  local added_comment = 0

  for i = 0, nblocks - 1 do
    local block = blocks[first_bidx + i]
    local nc = lib.csvview_engine_block(
      eng,
      i,
      out_bmax,
      out_holders,
      out_nf,
      out_aux,
      out_skipped,
      out_kind,
      out_flags,
      out_uniform,
      out_uniform_nf
    )
    if nc > 0 then
      ensure_bmax(block, nc)
      ffi.copy(block.bmax, out_bmax[0], nc * 4)
    end
    block.bnc = nc
    ffi.copy(block.holders, out_holders[0], 128)
    block.stale = false
    block.all_placeholder = false

    if out_uniform[0] ~= 0 then
      block.uniform_nf = out_uniform_nf[0]
      block.lines = nil
      block.ncont = 0
      block.ncomment = 0
    else
      block.uniform_nf = nil
      local lines = materialize_lazy_block(block)
      local nf_p = out_nf[0]
      local aux_p = out_aux[0]
      local skip_p = out_skipped[0]
      local kind_p = out_kind[0]
      local flag_p = out_flags[0]
      local ncont = 0
      local ncomment = 0
      for r = 0, block.n - 1 do
        local k = kind_p[r]
        local l = lines[r]
        l.nf = nf_p[r]
        l.aux = aux_p[r]
        l.skipped = skip_p[r]
        l.kind = k
        l.flags = flag_p[r]
        if k == ML_CONT then
          ncont = ncont + 1
        elseif k == COMMENT then
          ncomment = ncomment + 1
        end
      end
      block.ncont = ncont
      block.ncomment = ncomment
      added_cont = added_cont + ncont
      added_comment = added_comment + ncomment
    end
  end

  if added_cont > 0 or added_comment > 0 then
    store.ncont = store.ncont + added_cont
    store.ncomment = store.ncomment + added_comment
    store:_dirty(first_bidx)
  end
  return scanned
end

return M
