local Store = require("csvview.store")
local buf_reader = require("csvview.buf_reader")
local ffi = require("ffi")
local width_mod = require("csvview.width")

local C = ffi.C
local CAP = Store.CAP
local COMMENT, SINGLE, TERMINATED = Store.COMMENT, Store.SINGLE, Store.TERMINATED
local ensure_bmax = Store.ensure_bmax
local materialize_lazy_block = Store.materialize_lazy_block
local uv = vim.uv

local IS_WIN = ffi.os == "Windows"
local INITIAL_SLOT_CAP = CAP * 256
local INITIAL_BMAX_CAP = 64
local TWO32 = ffi.new("uint64_t", 4294967296)
local EINTR = 4
local POLLIN = 1

-- Keep strong module reference so LuaJIT GC cannot collect the shared width table while workers exist.
local width_table_ref = width_mod.table

local M = {
  available = false,
  min_lines = CAP * 4,
}

local k32 = nil

local JOB_CDEF = [[
  typedef struct {
    uint64_t sync_go;
    uint64_t sync_done;
    uint64_t cw_ptr;
    uint64_t data_ptr;
    uint64_t bmax_ptr;
    uint64_t comment_ptr;
    uint32_t data_cap;
    uint32_t bmax_cap;
    uint32_t nrows;
    uint32_t start_lnum;
    uint32_t comment_lines;
    uint32_t ncomments;
    uint32_t block_idx;
    uint8_t delim;
    uint8_t quote;
    uint8_t is_win;
    uint8_t stop;
    uint8_t uniform;
    uint8_t seam;
    uint8_t has_slow;
    uint8_t had_error;
    uint32_t uniform_nf;
    uint32_t nc;
    uint32_t holders[32];
    uint32_t nf[1024];
    uint8_t kind[1024];
  } CsvViewLuaWorkerJob;
]]

local function init()
  if os.getenv("CSVVIEW_NO_THREADS") == "1" then
    return false
  end
  if not (uv and type(uv.new_thread) == "function" and type(uv.thread_join) == "function") then
    return false
  end

  local ok = pcall(ffi.cdef, [[
    void *malloc(size_t size);
    void *realloc(void *ptr, size_t size);
    void free(void *ptr);
    void *memchr(const void *s, int c, size_t n);
  ]] .. JOB_CDEF)
  if not ok then
    return false
  end

  if IS_WIN then
    local win_ok = pcall(
      ffi.cdef,
      [[
      void *CreateEventA(void *attrs, int manual_reset, int initial_state, const char *name);
      int SetEvent(void *h);
      uint32_t WaitForSingleObject(void *h, uint32_t ms);
      uint32_t WaitForMultipleObjects(uint32_t count, void *const *handles, int wait_all, uint32_t ms);
      int CloseHandle(void *h);
    ]]
    )
    if not win_ok then
      return false
    end
    local load_ok, lib = pcall(ffi.load, "kernel32")
    if not load_ok or not lib then
      return false
    end
    k32 = lib
    local probe_ok = pcall(function()
      local ev = k32.CreateEventA(nil, 0, 0, nil)
      if ev == nil then
        error("CreateEventA failed")
      end
      k32.CloseHandle(ev)
    end)
    if not probe_ok then
      k32 = nil
      return false
    end
  else
    local posix_ok = pcall(
      ffi.cdef,
      [[
      int pipe(int fds[2]);
      ssize_t read(int fd, void *buf, size_t count);
      ssize_t write(int fd, const void *buf, size_t count);
      int close(int fd);
      struct csvview_pollfd {
        int fd;
        short events;
        short revents;
      };
      int poll(struct csvview_pollfd *fds, unsigned int nfds, int timeout);
    ]]
    )
    if not posix_ok then
      return false
    end
    local probe_ok = pcall(function()
      local fds = ffi.new("int[2]")
      if C.pipe(fds) ~= 0 then
        error("pipe failed")
      end
      C.close(fds[0])
      C.close(fds[1])
    end)
    if not probe_ok then
      return false
    end
  end

  M.available = true
  return true
end

init()

local function ptr_to_u64(p)
  return ffi.cast("uint64_t", ffi.cast("uintptr_t", p))
end

local function u64_split(v)
  return tonumber(v % TWO32), tonumber(v / TWO32)
end

--- Worker thread entry point (runs in an isolated LuaJIT state via vim.uv.new_thread).
--- Must NOT capture any upvalues.
local function worker_entry(job_addr_lo, job_addr_hi, comment_kind, single_kind)
  local ffi_t = require("ffi")
  local bit_t = require("bit")
  local band, bor, lshift, rshift = bit_t.band, bit_t.bor, bit_t.lshift, bit_t.rshift
  local C_t = ffi_t.C
  local is_win = ffi_t.os == "Windows"

  ffi_t.cdef([[
    void *realloc(void *ptr, size_t size);
    typedef struct {
      uint64_t sync_go;
      uint64_t sync_done;
      uint64_t cw_ptr;
      uint64_t data_ptr;
      uint64_t bmax_ptr;
      uint64_t comment_ptr;
      uint32_t data_cap;
      uint32_t bmax_cap;
      uint32_t nrows;
      uint32_t start_lnum;
      uint32_t comment_lines;
      uint32_t ncomments;
      uint32_t block_idx;
      uint8_t delim;
      uint8_t quote;
      uint8_t is_win;
      uint8_t stop;
      uint8_t uniform;
      uint8_t seam;
      uint8_t has_slow;
      uint8_t had_error;
      uint32_t uniform_nf;
      uint32_t nc;
      uint32_t holders[32];
      uint32_t nf[1024];
      uint8_t kind[1024];
    } CsvViewLuaWorkerJob;
  ]])

  local k32_t = nil
  local token_buf = nil
  if is_win then
    ffi_t.cdef([[
      uint32_t WaitForSingleObject(void *h, uint32_t ms);
      int SetEvent(void *h);
    ]])
    k32_t = ffi_t.load("kernel32")
  else
    ffi_t.cdef([[
      ssize_t read(int fd, void *buf, size_t count);
      ssize_t write(int fd, const void *buf, size_t count);
    ]])
    token_buf = ffi_t.new("uint8_t[1]")
  end

  local two32 = ffi_t.new("uint64_t", 4294967296)
  local addr = ffi_t.new("uint64_t", job_addr_hi) * two32 + ffi_t.new("uint64_t", job_addr_lo)
  local job = ffi_t.cast("CsvViewLuaWorkerJob *", ffi_t.cast("uintptr_t", addr))
  local cw = ffi_t.cast("const uint8_t *", ffi_t.cast("uintptr_t", job.cw_ptr))

  local go_handle = is_win and ffi_t.cast("void *", ffi_t.cast("uintptr_t", job.sync_go)) or tonumber(job.sync_go)
  local done_handle = is_win and ffi_t.cast("void *", ffi_t.cast("uintptr_t", job.sync_done)) or tonumber(job.sync_done)

  local function wait_go()
    if is_win then
      k32_t.WaitForSingleObject(go_handle, 0xFFFFFFFF)
    else
      while true do
        local r = C_t.read(go_handle, token_buf, 1)
        if r >= 0 or ffi_t.errno() ~= 4 then
          break
        end
      end
    end
  end

  local function signal_done()
    if is_win then
      k32_t.SetEvent(done_handle)
    else
      token_buf[0] = 1
      while true do
        local r = C_t.write(done_handle, token_buf, 1)
        if r >= 0 or ffi_t.errno() ~= 4 then
          break
        end
      end
    end
  end

  local ok = pcall(function()
    local cls = ffi_t.new("uint8_t[256]")
    local last_d, last_q = -1, -1

    local function rebuild_cls(d, q)
      for b = 0, 255 do
        if b == 0 then
          cls[b] = 4
        elseif b == q then
          cls[b] = 2
        elseif b == d then
          cls[b] = 1
        elseif b < 0x20 or b >= 0x7F then
          cls[b] = 3
        else
          cls[b] = 0
        end
      end
      last_d, last_q = d, q
    end

    local function wide_worker(p, s, e)
      local w = 0
      local i = s
      while i < e do
        local b = p[i]
        if b < 0x80 then
          if b < 0x20 or b == 0x7F then
            return -1
          end
          w = w + 1
          i = i + 1
        elseif b >= 0xC2 and b < 0xE0 then
          if i + 1 >= e then
            return -1
          end
          local b1 = p[i + 1]
          if band(b1, 0xC0) ~= 0x80 then
            return -1
          end
          local cp = bor(lshift(band(b, 0x1F), 6), band(b1, 0x3F))
          local v = cw[cp]
          if v == 0 or v == 255 then
            return -1
          end
          w = w + v - 1
          i = i + 2
        elseif b >= 0xE0 and b < 0xF0 then
          if i + 2 >= e then
            return -1
          end
          local b1, b2 = p[i + 1], p[i + 2]
          if band(b1, 0xC0) ~= 0x80 or band(b2, 0xC0) ~= 0x80 then
            return -1
          end
          local cp = bor(lshift(band(b, 0x0F), 12), lshift(band(b1, 0x3F), 6), band(b2, 0x3F))
          if cp < 0x800 or (cp >= 0xD800 and cp <= 0xDFFF) then
            return -1
          end
          local v = cw[cp]
          if v == 0 or v == 255 then
            return -1
          end
          w = w + v - 1
          i = i + 3
        else
          return -1
        end
      end
      return w
    end

    local function match_comment_prefixes(data, pos, cbuf, ncomments)
      local o = 0
      for _ = 1, ncomments do
        local plen = bor(cbuf[o], lshift(cbuf[o + 1], 8))
        o = o + 2
        local match = true
        for j = 0, plen - 1 do
          local db = data[pos + j]
          if db == 0 or db ~= cbuf[o + j] then
            match = false
            break
          end
        end
        if match then
          return true
        end
        o = o + plen
      end
      return false
    end

    local function grow_bmax(need)
      local cap = job.bmax_cap
      local ncap = cap > 0 and cap or 64
      while ncap <= need do
        ncap = ncap * 2
      end
      local old_ptr = ffi_t.cast("void *", ffi_t.cast("uintptr_t", job.bmax_ptr))
      local new_ptr = C_t.realloc(old_ptr, ncap * 4)
      if new_ptr == nil then
        return nil, cap
      end
      local typed = ffi_t.cast("int32_t *", new_ptr)
      for c = cap, ncap - 1 do
        typed[c] = -1
      end
      job.bmax_ptr = ffi_t.cast("uint64_t", ffi_t.cast("uintptr_t", new_ptr))
      job.bmax_cap = ncap
      return typed, ncap
    end

    while true do
      wait_go()
      if job.stop ~= 0 then
        break
      end
      local d, q = job.delim, job.quote
      if d ~= last_d or q ~= last_q then
        rebuild_cls(d, q)
      end

      local data = ffi_t.cast("const uint8_t *", ffi_t.cast("uintptr_t", job.data_ptr))
      local bmax = ffi_t.cast("int32_t *", ffi_t.cast("uintptr_t", job.bmax_ptr))
      local bmax_cap = job.bmax_cap
      local cbuf = job.ncomments > 0 and ffi_t.cast("const uint8_t *", ffi_t.cast("uintptr_t", job.comment_ptr)) or nil
      local ncomments = job.ncomments
      local comment_lines = job.comment_lines
      local start_lnum = job.start_lnum
      local nrows = job.nrows
      local holders = job.holders
      local nf_arr = job.nf
      local kind_arr = job.kind

      for c = 0, bmax_cap - 1 do
        bmax[c] = -1
      end
      for w = 0, 31 do
        holders[w] = 0
      end

      local nc = 0
      local uniform = 1
      local uniform_nf = -1
      local seam = 0
      local has_slow = 0
      local pos = 0

      for row = 0, nrows - 1 do
        local is_cmt = false
        if comment_lines > 0 and start_lnum + row <= comment_lines then
          is_cmt = true
        elseif ncomments > 0 and data[pos] ~= 0 then
          is_cmt = match_comment_prefixes(data, pos, cbuf, ncomments)
        end

        if is_cmt then
          kind_arr[row] = comment_kind
          nf_arr[row] = 0
          uniform = 0
          while data[pos] ~= 0 do
            pos = pos + 1
          end
          pos = pos + 1
        elseif data[pos] == 0 then
          kind_arr[row] = single_kind
          nf_arr[row] = 0
          uniform = 0
          pos = pos + 1
        else
          local col = 0
          local s = pos
          local i = pos
          local hi = false
          local inq = false
          local is_holder = false

          while true do
            local k = cls[data[i]]
            while k == 0 do
              i = i + 1
              k = cls[data[i]]
            end
            if k == 4 then
              break
            elseif inq then
              if k == 2 then
                if data[i + 1] == q then
                  i = i + 2
                else
                  inq = false
                  i = i + 1
                end
              else
                if k == 3 then
                  hi = true
                end
                i = i + 1
              end
            elseif k == 1 then
              local w
              if hi then
                w = wide_worker(data, s, i)
                if w < 0 then
                  has_slow = 1
                  break
                end
              else
                w = i - s
              end
              if col >= bmax_cap then
                bmax, bmax_cap = grow_bmax(col)
                if bmax == nil then
                  has_slow = 1
                  break
                end
              end
              local cur = bmax[col]
              if w >= cur then
                if w > cur then
                  bmax[col] = w
                end
                is_holder = true
              end
              col = col + 1
              i = i + 1
              s = i
              hi = false
            elseif k == 2 then
              inq = true
              i = i + 1
            else
              hi = true
              i = i + 1
            end
          end

          if has_slow ~= 0 then
            break
          end
          if inq then
            seam = 1
            break
          end

          local w
          if hi then
            w = wide_worker(data, s, i)
            if w < 0 then
              has_slow = 1
              break
            end
          else
            w = i - s
          end
          if col >= bmax_cap then
            bmax, bmax_cap = grow_bmax(col)
            if bmax == nil then
              has_slow = 1
              break
            end
          end
          local cur = bmax[col]
          if w >= cur then
            if w > cur then
              bmax[col] = w
            end
            is_holder = true
          end

          local rnf = col + 1
          if rnf > nc then
            nc = rnf
          end
          kind_arr[row] = single_kind
          nf_arr[row] = rnf
          if is_holder then
            local wi = rshift(row, 5)
            holders[wi] = bor(holders[wi], lshift(1, band(row, 31)))
          end
          if uniform_nf == -1 then
            uniform_nf = rnf
          elseif rnf ~= uniform_nf then
            uniform = 0
          end
          pos = i + 1
        end
      end

      job.nc = nc
      job.uniform = (uniform ~= 0 and uniform_nf >= 0) and 1 or 0
      job.uniform_nf = uniform_nf >= 0 and uniform_nf or 0
      job.seam = seam
      job.has_slow = has_slow
      signal_done()
    end
  end)

  if not ok then
    job.had_error = 1
    signal_done()
  end
end

-- Persistent lazy worker pool (created on first large scan, cleaned up on VimLeavePre).
local pool = nil

local function shutdown_pool()
  local p = pool
  if not p then
    return
  end
  pool = nil
  local n = p.nworkers
  local token = not IS_WIN and ffi.new("uint8_t[1]", 1) or nil

  for w = 0, n - 1 do
    p.jobs[w].stop = 1
    if IS_WIN then
      k32.SetEvent(p.go_handles[w])
    else
      local fd = p.go_write_fds[w]
      while true do
        local r = C.write(fd, token, 1)
        if r >= 0 or ffi.errno() ~= EINTR then
          break
        end
      end
    end
  end

  for w = 1, n do
    pcall(uv.thread_join, p.threads[w])
  end

  for w = 0, n - 1 do
    if IS_WIN then
      k32.CloseHandle(p.go_handles[w])
      k32.CloseHandle(p.done_handles[w])
    else
      C.close(p.go_read_fds[w])
      C.close(p.go_write_fds[w])
      C.close(p.done_read_fds[w])
      C.close(p.done_write_fds[w])
    end
    if p.data_bufs[w] ~= nil then
      C.free(p.data_bufs[w])
    end
    if p.jobs[w].bmax_ptr ~= 0 then
      C.free(ffi.cast("void *", ffi.cast("uintptr_t", p.jobs[w].bmax_ptr)))
    end
  end
  C.free(p.jobs)
end

local function create_pool()
  local nworkers = tonumber(os.getenv("CSVVIEW_WORKERS"))
  if not nworkers then
    local cpus = (uv.available_parallelism and uv.available_parallelism()) or 4
    nworkers = math.max(2, math.min(8, cpus - 1))
  else
    nworkers = math.max(1, math.min(16, math.floor(nworkers)))
  end

  local jobs_raw = C.malloc(ffi.sizeof("CsvViewLuaWorkerJob") * nworkers)
  if jobs_raw == nil then
    return nil
  end
  local jobs = ffi.cast("CsvViewLuaWorkerJob *", jobs_raw)
  ffi.fill(jobs, ffi.sizeof("CsvViewLuaWorkerJob") * nworkers, 0)

  local p = {
    nworkers = nworkers,
    jobs = jobs,
    threads = {},
    data_bufs = {},
    data_caps = {},
    go_handles = IS_WIN and {} or nil,
    done_handles = IS_WIN and ffi.new("void *[?]", nworkers) or nil,
    go_read_fds = not IS_WIN and {} or nil,
    go_write_fds = not IS_WIN and {} or nil,
    done_read_fds = not IS_WIN and {} or nil,
    done_write_fds = not IS_WIN and {} or nil,
    pollfds = not IS_WIN and ffi.new("struct csvview_pollfd[?]", nworkers) or nil,
    token = not IS_WIN and ffi.new("uint8_t[1]") or nil,
  }

  local cw_u64 = ptr_to_u64(width_table_ref)
  local created = 0
  local init_ok = pcall(function()
    for w = 0, nworkers - 1 do
      local data = C.malloc(INITIAL_SLOT_CAP)
      local bmax = C.malloc(INITIAL_BMAX_CAP * 4)
      if data == nil or bmax == nil then
        if data ~= nil then
          C.free(data)
        end
        if bmax ~= nil then
          C.free(bmax)
        end
        error("malloc failed")
      end

      if IS_WIN then
        local go_ev = k32.CreateEventA(nil, 0, 0, nil)
        local done_ev = k32.CreateEventA(nil, 0, 0, nil)
        if go_ev == nil or done_ev == nil then
          if go_ev ~= nil then
            k32.CloseHandle(go_ev)
          end
          if done_ev ~= nil then
            k32.CloseHandle(done_ev)
          end
          C.free(data)
          C.free(bmax)
          error("CreateEventA failed")
        end
        p.go_handles[w] = go_ev
        p.done_handles[w] = done_ev
        jobs[w].sync_go = ptr_to_u64(go_ev)
        jobs[w].sync_done = ptr_to_u64(done_ev)
      else
        local go_fds = ffi.new("int[2]")
        local done_fds = ffi.new("int[2]")
        if C.pipe(go_fds) ~= 0 then
          C.free(data)
          C.free(bmax)
          error("pipe failed")
        end
        if C.pipe(done_fds) ~= 0 then
          C.close(go_fds[0])
          C.close(go_fds[1])
          C.free(data)
          C.free(bmax)
          error("pipe failed")
        end
        p.go_read_fds[w] = go_fds[0]
        p.go_write_fds[w] = go_fds[1]
        p.done_read_fds[w] = done_fds[0]
        p.done_write_fds[w] = done_fds[1]
        p.pollfds[w].fd = done_fds[0]
        p.pollfds[w].events = POLLIN
        p.pollfds[w].revents = 0
        jobs[w].sync_go = go_fds[0]
        jobs[w].sync_done = done_fds[1]
      end

      p.data_bufs[w] = ffi.cast("uint8_t *", data)
      p.data_caps[w] = INITIAL_SLOT_CAP
      jobs[w].cw_ptr = cw_u64
      jobs[w].data_ptr = ptr_to_u64(data)
      jobs[w].data_cap = INITIAL_SLOT_CAP
      jobs[w].bmax_ptr = ptr_to_u64(bmax)
      jobs[w].bmax_cap = INITIAL_BMAX_CAP
      jobs[w].is_win = IS_WIN and 1 or 0
      jobs[w].stop = 0
      jobs[w].had_error = 0

      local lo, hi = u64_split(ptr_to_u64(jobs + w))
      p.threads[w + 1] = uv.new_thread(worker_entry, lo, hi, COMMENT, SINGLE)
      created = w + 1
    end
  end)

  if not init_ok then
    p.nworkers = created
    pool = p
    shutdown_pool()
    M.available = false
    return nil
  end

  pool = p
  vim.api.nvim_create_autocmd("VimLeavePre", {
    once = true,
    callback = shutdown_pool,
  })
  return pool
end

local function ensure_slot_cap(p, w, need)
  if need <= p.data_caps[w] then
    return p.data_bufs[w]
  end
  local ncap = p.data_caps[w]
  while ncap < need do
    ncap = ncap * 2
  end
  local grown = C.realloc(p.data_bufs[w], ncap)
  if grown == nil then
    return nil
  end
  local typed = ffi.cast("uint8_t *", grown)
  p.data_bufs[w] = typed
  p.data_caps[w] = ncap
  p.jobs[w].data_ptr = ptr_to_u64(typed)
  p.jobs[w].data_cap = ncap
  return typed
end

local function signal_worker(p, w)
  if IS_WIN then
    k32.SetEvent(p.go_handles[w])
  else
    p.token[0] = 1
    local fd = p.go_write_fds[w]
    while true do
      local r = C.write(fd, p.token, 1)
      if r >= 0 or ffi.errno() ~= EINTR then
        break
      end
    end
  end
end

local function wait_any_worker(p)
  if IS_WIN then
    local res = k32.WaitForMultipleObjects(p.nworkers, p.done_handles, 0, 0xFFFFFFFF)
    if res < p.nworkers then
      return res
    end
    return -1
  end
  local n = p.nworkers
  local pfds = p.pollfds
  while true do
    for w = 0, n - 1 do
      pfds[w].revents = 0
    end
    local r = C.poll(pfds, n, -1)
    if r > 0 then
      for w = 0, n - 1 do
        if pfds[w].revents ~= 0 then
          local fd = p.done_read_fds[w]
          while true do
            local rr = C.read(fd, p.token, 1)
            if rr >= 0 or ffi.errno() ~= EINTR then
              break
            end
          end
          return w
        end
      end
    elseif r < 0 and ffi.errno() ~= EINTR then
      return -1
    end
  end
end

local function pack_comment_prefixes(scanner)
  local nc = scanner._ncomments
  if nc == 0 then
    return nil, 0
  end
  local prefixes = scanner._comment_prefixes
  local total = 0
  for k = 1, nc do
    total = total + 2 + #prefixes[k]
  end
  local raw = C.malloc(total)
  if raw == nil then
    return nil, -1
  end
  local buf = ffi.cast("uint8_t *", raw)
  local o = 0
  for k = 1, nc do
    local pfx = prefixes[k]
    local plen = #pfx
    buf[o] = plen % 256
    buf[o + 1] = math.floor(plen / 256)
    o = o + 2
    ffi.copy(buf + o, pfx, plen)
    o = o + plen
  end
  return buf, nc
end

local ml_get_buf = buf_reader.get_fn
local ml_get_buf_len = buf_reader.len_fn

--- Scan a block-aligned range `[start_lnum, start_lnum + nrows - 1]` in parallel using Pure LuaJIT
--- `vim.uv.new_thread` workers and commit directly into `store`.
--- Returns the number of cleanly committed lines (`>= nrows`, always ending on a record boundary),
--- or nil if parallel scan cannot be used for this dialect/buffer so caller falls back to `Scanner`.
---@param scanner CsvView.Scanner
---@param store CsvView.Store
---@param bptr ffi.cdata*?
---@param start_lnum integer 1-based, must satisfy `(start_lnum - 1) % Store.CAP == 0`
---@param nrows integer
---@param total_lines integer
---@return integer? scanned_lines
function M.scan_range(scanner, store, bptr, start_lnum, nrows, total_lines)
  if not M.available or nrows <= 0 or not store._uniform then
    return nil
  end
  if (start_lnum - 1) % CAP ~= 0 then
    return nil
  end
  if
    scanner._delim_len ~= 1
    or scanner._quote_byte == 0
    or scanner._delim_first == 0
    or scanner._custom_is_comment
    or scanner._has_empty_comment
  then
    return nil
  end
  if bptr == nil and not scanner._is_buffer_source then
    return nil
  end

  local p = pool or create_pool()
  if not p then
    return nil
  end

  local cbuf, ncomments = pack_comment_prefixes(scanner)
  if ncomments < 0 then
    return nil
  end
  local cbuf_u64 = cbuf ~= nil and ptr_to_u64(cbuf) or ffi.new("uint64_t", 0)

  -- Pre-warm the BMP width table on the first 64 lines of this slice so workers hit Tier 1 immediately.
  local pre_n = math.min(64, nrows)
  if bptr ~= nil then
    for r = 0, pre_n - 1 do
      local lp = ml_get_buf(bptr, start_lnum + r)
      local ln = ml_get_buf_len(bptr, start_lnum + r)
      if lp ~= nil and ln > 0 then
        width_mod.prewarm_ptr(lp, ln)
      end
    end
  else
    local pre_lines = vim.api.nvim_buf_get_lines(scanner._bufnr, start_lnum - 1, start_lnum - 1 + pre_n, false)
    for r = 1, #pre_lines do
      local s = pre_lines[r]
      if #s > 0 then
        width_mod.prewarm_ptr(ffi.cast("const uint8_t *", s), #s)
      end
    end
  end

  local delim = scanner._delim_first
  local quote = scanner._quote_byte
  local comment_lines = scanner._comment_lines or 0
  local nblocks = math.floor((nrows + CAP - 1) / CAP)
  local first_bidx = math.floor((start_lnum - 1) / CAP) + 1
  local blocks = store.blocks
  local jobs = p.jobs
  local nworkers = p.nworkers
  local bufnr = scanner._bufnr

  local repair = {}
  local in_flight = 0
  local next_b = 0
  local failed = false

  local function harvest(w)
    local j = jobs[w]
    in_flight = in_flight - 1
    if j.had_error ~= 0 then
      failed = true
      return
    end
    local bidx = j.block_idx
    if j.seam ~= 0 or j.has_slow ~= 0 then
      repair[bidx] = true
      return
    end

    local block = blocks[first_bidx + bidx]
    local nc = j.nc
    if nc > 0 then
      ensure_bmax(block, nc)
      local bmax_src = ffi.cast("const int32_t *", ffi.cast("uintptr_t", j.bmax_ptr))
      ffi.copy(block.bmax, bmax_src, nc * 4)
    end
    block.bnc = nc
    ffi.copy(block.holders, j.holders, 128)
    block.stale = false
    block.all_placeholder = false

    if j.uniform ~= 0 then
      block.uniform_nf = j.uniform_nf
      block.lines = nil
      block.ncont = 0
      block.ncomment = 0
    else
      block.uniform_nf = nil
      local lines = materialize_lazy_block(block)
      local nf_arr = j.nf
      local kind_arr = j.kind
      local bn = block.n
      local ncomment = 0
      for r = 0, bn - 1 do
        local k = kind_arr[r]
        local l = lines[r]
        l.nf = nf_arr[r]
        l.aux = 0
        l.skipped = 0
        l.kind = k
        l.flags = k == COMMENT and 0 or TERMINATED
        if k == COMMENT then
          ncomment = ncomment + 1
        end
      end
      block.ncont = 0
      block.ncomment = ncomment
      if ncomment > 0 then
        store.ncomment = store.ncomment + ncomment
        store:_dirty(first_bidx + bidx)
      end
    end
  end

  local function dispatch(w, bidx)
    local blk_start = start_lnum + bidx * CAP
    local bn = math.min(CAP, nrows - bidx * CAP)
    local dst = p.data_bufs[w]
    local cap = p.data_caps[w]
    local used = 0

    if bptr ~= nil then
      for r = 0, bn - 1 do
        local lnum = blk_start + r
        local lp = ml_get_buf(bptr, lnum)
        local ln = ml_get_buf_len(bptr, lnum)
        local need = used + ln + 1
        if need > cap then
          dst = ensure_slot_cap(p, w, need)
          if dst == nil then
            repair[bidx] = true
            return false
          end
          cap = p.data_caps[w]
        end
        ffi.copy(dst + used, lp, ln + 1)
        used = need
      end
    else
      local chunk = vim.api.nvim_buf_get_lines(bufnr, blk_start - 1, blk_start - 1 + bn, false)
      for r = 1, bn do
        local str = chunk[r] or ""
        local ln = #str
        if ln > 0 and C.memchr(str, 0, ln) ~= nil then
          -- Embedded NUL in Lua string cannot use NUL-sentinel worker; repair block via exact Scanner.
          repair[bidx] = true
          return false
        end
        local need = used + ln + 1
        if need > cap then
          dst = ensure_slot_cap(p, w, need)
          if dst == nil then
            repair[bidx] = true
            return false
          end
          cap = p.data_caps[w]
        end
        ffi.copy(dst + used, str, ln)
        dst[used + ln] = 0
        used = need
      end
    end

    local j = jobs[w]
    j.nrows = bn
    j.start_lnum = blk_start
    j.comment_lines = comment_lines
    j.comment_ptr = cbuf_u64
    j.ncomments = ncomments
    j.block_idx = bidx
    j.delim = delim
    j.quote = quote
    j.had_error = 0
    in_flight = in_flight + 1
    signal_worker(p, w)
    return true
  end

  local function dispatch_next(w)
    while next_b < nblocks do
      local bidx = next_b
      next_b = next_b + 1
      if dispatch(w, bidx) then
        return true
      end
    end
    return false
  end

  for w = 0, nworkers - 1 do
    if not dispatch_next(w) then
      break
    end
  end

  while in_flight > 0 do
    local w = wait_any_worker(p)
    if w < 0 then
      failed = true
      break
    end
    harvest(w)
    if not failed then
      dispatch_next(w)
    end
  end

  if cbuf ~= nil then
    C.free(cbuf)
  end

  if failed then
    shutdown_pool()
    M.available = false
    return nil
  end

  -- Repair any blocks flagged with multiline seams or slow/unseen widths in ascending order.
  local slice_end = start_lnum + nrows - 1
  local repaired_end = start_lnum - 1
  for bidx = 0, nblocks - 1 do
    local blk_start = start_lnum + bidx * CAP
    local blk_end = math.min(slice_end, blk_start + CAP - 1)
    if repair[bidx] then
      if repaired_end < blk_end then
        local cur_start = math.max(blk_start, repaired_end + 1)
        local next_line = scanner:scan_bulk_range(cur_start, blk_end, total_lines, store, bptr)
        repaired_end = next_line - 1
      end
    elseif repaired_end >= blk_start then
      -- An earlier multiline seam spilled into this already-committed block.
      -- `commit_structure` updated its lines/counts; mark stale so `_recompute_globals` verifies exact `bmax`/`bnc`.
      blocks[first_bidx + bidx].stale = true
    end
  end

  return math.max(nrows, repaired_end - start_lnum + 1)
end

M._shutdown = shutdown_pool

return M
