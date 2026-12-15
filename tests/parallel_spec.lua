local api = vim.api
local Metrics = require("csvview.metrics")
local Parser = require("csvview.parser")
local WorkerPool = require("csvview.worker_pool")
local config = require("csvview.config")
local parallel = require("csvview.parser.parallel")

describe("parallel scan fallback", function()
  if not parallel.available then
    return
  end

  local new_pool, notify = WorkerPool.new, vim.notify
  local buf ---@type integer

  after_each(function()
    WorkerPool.new = new_pool
    vim.notify = notify
    parallel.available = true
    api.nvim_buf_delete(buf, { force = true })
  end)

  local function check_fallback(reason)
    config.setup()
    local opts = config.get({ parser = { workers = 1 } })
    buf = api.nvim_create_buf(false, true)
    local lines = {}
    for i = 1, parallel.min_lines do
      lines[i] = "a,b"
    end
    lines[#lines] = "last,longest"
    api.nvim_buf_set_lines(buf, 0, -1, false, lines)
    local messages = {}
    vim.notify = function(message, level)
      messages[#messages + 1] = { message, level }
    end

    local metrics = Metrics:new(buf, opts, Parser.new(buf, opts.parser, '"', ","))
    for _ = 1, 2 do
      metrics:compute_buffer()
      metrics:flush()
      assert.is_false(parallel.available)
      assert.equals(#lines, metrics:row_count_logical())
      assert.equals(7, metrics:column_width(2))
    end
    metrics:dispose()
    assert.equals(1, #messages)
    assert.matches(reason, messages[1][1])
    assert.equals(vim.log.levels.DEBUG, messages[1][2])
  end

  it("reports pool initialization failure once", function()
    ---@diagnostic disable-next-line: duplicate-set-field
    WorkerPool.new = function()
      return nil
    end
    check_fallback("worker pool initialization failed")
  end)

  it("reports a failed worker job once", function()
    ---@diagnostic disable-next-line: duplicate-set-field
    WorkerPool.new = function(opts)
      opts.worker_factory = function()
        return function()
          error("simulated scan failure")
        end
      end
      return new_pool(opts)
    end
    check_fallback("parallel scan failed")
  end)
end)
