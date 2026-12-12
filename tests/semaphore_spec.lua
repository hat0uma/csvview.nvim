local Semaphore = require("csvview.semaphore")
local uv = vim.uv

describe("semaphore", function()
  if not Semaphore.available then
    return
  end

  ---@type CsvView.Semaphore.Backend[]
  local backends = {}
  for _, name in ipairs({ "uv", "win32", "posix" }) do
    if Semaphore.has_backend(name) then
      backends[#backends + 1] = name
    end
  end

  it("exposes at least one supported backend", function()
    assert.is_true(#backends >= 1)
    assert.is_not_nil(Semaphore.backend)
    assert.is_true(Semaphore.has_backend(assert(Semaphore.backend)))
  end)

  for _, backend in ipairs(backends) do
    describe("backend: " .. backend, function()
      it("supports initial counts, post, trywait, wait, and idempotent close", function()
        assert.is_nil(Semaphore.new(-1, { backend = backend }))

        local s0 = assert(Semaphore.new(0, { backend = backend }))
        assert.is_false(s0:trywait())

        s0:post()
        s0:post()
        assert.is_true(s0:trywait())
        s0:wait()
        assert.is_false(s0:trywait())

        s0:close()
        s0:close()
        s0:post()
        s0:wait()
        assert.is_false(s0:trywait())

        local s2 = assert(Semaphore.new(2, { backend = backend }))
        assert.is_true(s2:trywait())
        assert.is_true(s2:trywait())
        assert.is_false(s2:trywait())
        s2:close()
      end)

      it("synchronizes across vim.uv.new_thread workers", function()
        local ffi = require("ffi")
        local go_sem = assert(Semaphore.new(0, { backend = backend }))
        local done_sem = assert(Semaphore.new(0, { backend = backend }))
        local bc = assert(Semaphore.worker_factory_bc(backend))

        local shared = ffi.new("int32_t[2]", 0, 0)
        local two32 = ffi.new("uint64_t", 4294967296)
        local addr = ffi.cast("uint64_t", ffi.cast("uintptr_t", shared))
        local lo = tonumber(addr % two32)
        local hi = tonumber(addr / two32)

        local th = uv.new_thread(function(a_lo, a_hi, sem_bc, go_h, done_h)
          -- Runs in a new Lua state, which has no access to the outer `ffi`.
          ---@diagnostic disable-next-line: duplicate-require
          local f = require("ffi")
          local t32 = f.new("uint64_t", 4294967296)
          local ptr = f.cast("int32_t *", f.cast("uintptr_t", f.new("uint64_t", a_hi) * t32 + f.new("uint64_t", a_lo)))
          local attach = assert(loadstring(sem_bc))(f)
          local go = attach(go_h)
          local done = attach(done_h)
          while true do
            go:wait()
            local v = ptr[0]
            if v < 0 then
              break
            end
            ptr[1] = v * 3 + 1
            done:post()
          end
        end, lo, hi, bc, go_sem:export(), done_sem:export())

        for i = 1, 16 do
          shared[0] = i
          go_sem:post()
          done_sem:wait()
          assert.equals(i * 3 + 1, shared[1])
        end

        shared[0] = -1
        go_sem:post()
        uv.thread_join(assert(th))

        go_sem:close()
        done_sem:close()
      end)
    end)
  end
end)
