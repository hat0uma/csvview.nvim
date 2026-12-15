local Semaphore = require("csvview.semaphore")
local WorkerPool = require("csvview.worker_pool")

---@class CsvView.Tests.PoolJob
---@field input integer
---@field output integer
---@field fail integer

describe("worker pool", function()
  if not WorkerPool.available then
    return
  end

  local TEST_JOB_CDEF = [[
    typedef struct {
      int32_t input;
      int32_t output;
      uint8_t fail;
    } CsvViewTestPoolJob;
  ]]

  local function test_factory()
    return function(job)
      if job.fail ~= 0 then
        error("simulated worker failure")
      end
      job.output = job.input * job.input + 1
    end
  end

  it("cleans up when new_thread returns nil after a successful start", function()
    local original = vim.uv.new_thread
    local calls, freed = 0, 0
    vim.uv.new_thread = function(...)
      calls = calls + 1
      if calls == 2 then
        return nil, "resource unavailable", "EAGAIN"
      end
      return original(...)
    end
    local ok, pool = pcall(WorkerPool.new, {
      workers = 2,
      job_cdef = TEST_JOB_CDEF,
      job_type = "CsvViewTestPoolJob",
      worker_factory = test_factory,
      on_slot_free = function()
        freed = freed + 1
      end,
    })
    vim.uv.new_thread = original
    if ok and pool then
      pool:shutdown()
    end
    assert.is_true(ok)
    assert.equals(2, calls)
    assert.is_nil(pool)
    assert.equals(2, freed)
  end)

  for _, backend in ipairs({ "uv", "win32", "posix" }) do
    if Semaphore.has_backend(backend) then
      it("dispatches jobs in parallel across multiple workers (" .. backend .. " backend)", function()
        local inited = 0
        local freed = 0
        ---@type CsvView.WorkerPool<CsvView.Tests.PoolJob>
        local pool = assert(WorkerPool.new({
          workers = 4,
          job_cdef = TEST_JOB_CDEF,
          job_type = "CsvViewTestPoolJob",
          worker_factory = test_factory,
          sync_backend = backend,
          on_slot_init = function()
            inited = inited + 1
          end,
          on_slot_free = function()
            freed = freed + 1
          end,
        }))

        assert.equals(4, pool:worker_count())
        assert.equals(4, inited)

        local results = {}
        local next_val = 1
        local total = 32

        while next_val <= total do
          local slot = pool:acquire()
          if not slot then
            break
          end
          slot.job.input = next_val
          slot.job.fail = 0
          pool:submit(slot)
          next_val = next_val + 1
        end

        assert.equals(4, pool:in_flight())
        assert.is_nil(pool:acquire())

        while pool:in_flight() > 0 do
          local completed = assert(pool:wait_any())
          assert.is_true(completed.ok)
          results[completed.job.input] = completed.job.output
          if next_val <= total then
            completed.job.input = next_val
            completed.job.fail = 0
            pool:submit(completed)
            next_val = next_val + 1
          else
            pool:release(completed)
          end
        end

        for i = 1, total do
          assert.equals(i * i + 1, results[i])
        end

        pool:shutdown()
        assert.equals(4, freed)
        -- Shutdown must be idempotent
        pool:shutdown()
        assert.equals(4, freed)
      end)
    end
  end

  it("supports single-worker mode and surfaces worker errors cleanly", function()
    ---@type CsvView.WorkerPool<CsvView.Tests.PoolJob>
    local pool = assert(WorkerPool.new({
      workers = 1,
      job_cdef = TEST_JOB_CDEF,
      job_type = "CsvViewTestPoolJob",
      worker_factory = test_factory,
    }))

    local slot = assert(pool:acquire())
    slot.job.input = 7
    slot.job.fail = 0
    pool:submit(slot)
    local done1 = assert(pool:wait_any())
    assert.is_true(done1.ok)
    assert.equals(50, done1.job.output)

    done1.job.fail = 1
    pool:submit(done1)
    local done2 = assert(pool:wait_any())
    assert.is_false(done2.ok)
    pool:release(done2)

    pool:shutdown()
    assert.is_nil(pool:acquire())
    assert.is_nil(pool:wait_any())
    pool:submit(done2)
  end)

  it("signals failed jobs when workers cannot decode the shared configuration", function()
    local encode = vim.mpack.encode
    local calls = 0
    ---@diagnostic disable-next-line: duplicate-set-field
    vim.mpack.encode = function()
      calls = calls + 1
      return "\xc1" -- Reserved MessagePack byte
    end
    local ok, pool = pcall(WorkerPool.new, {
      workers = 2,
      job_cdef = TEST_JOB_CDEF,
      job_type = "CsvViewTestPoolJob",
      worker_factory = test_factory,
    })
    vim.mpack.encode = encode
    assert(ok and pool)
    for _ = 1, 2 do
      pool:submit(assert(pool:acquire()))
    end
    for _ = 1, 2 do
      local slot = assert(pool:wait_any())
      assert.is_false(slot.ok)
      pool:release(slot)
    end
    pool:shutdown()
    assert.equals(1, calls)
  end)

  it("invokes on_slot_free for partially initialized slots when M.new aborts mid-loop", function()
    local inited = {}
    local freed = {}
    local pool = WorkerPool.new({
      workers = 3,
      job_cdef = TEST_JOB_CDEF,
      job_type = "CsvViewTestPoolJob",
      worker_factory = test_factory,
      on_slot_init = function(slot)
        inited[slot.id] = true
        if slot.id == 1 then
          error("simulated slot init failure")
        end
      end,
      on_slot_free = function(slot)
        freed[slot.id] = true
      end,
    })

    assert.is_nil(pool)
    assert.is_true(inited[0])
    assert.is_true(inited[1])
    assert.is_true(freed[0])
    assert.is_true(freed[1])
    assert.is_nil(freed[2])
  end)
end)
