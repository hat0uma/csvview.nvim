local util = require("csvview.util")
local hrtime = vim.uv.hrtime

---@class CsvView.Scheduler.Task
---@field step fun(self: CsvView.Scheduler.Task, units: integer, budget_ns?: number): boolean
---@field finish fun(self: CsvView.Scheduler.Task, err: string?)
---@field with_context? fun(self: CsvView.Scheduler.Task, fn: fun(): boolean): boolean

---@class CsvView.Scheduler.Job
---@field _task CsvView.Scheduler.Task
---@field _granularity integer Units passed to each step()
---@field _budget_ns number Time budget of one slice
---@field _generation integer Bumped by wake(); stale slices compare against it
---@field _active boolean
---@field _flushing? boolean
local Job = {}
Job.__index = Job

function Job:is_idle()
  return not self._active
end

function Job:_finish(err)
  self._active = false
  self._task:finish(err)
end

function Job:cancel()
  if self._active then
    self:_finish("cancelled")
  end
end

function Job:_step_slice(generation, budget_ns)
  local function run()
    local start = hrtime()
    repeat
      if self._task:step(self._granularity, budget_ns) then
        return true
      end
    until not self._active or generation ~= self._generation or hrtime() - start >= budget_ns
    return false
  end
  if self._task.with_context then
    return self._task:with_context(run)
  end
  return run()
end

function Job:_run_slice(generation)
  if not self._active or generation ~= self._generation then
    return
  end

  local ok, done = xpcall(self._step_slice, util.wrap_stacktrace, self, generation, self._budget_ns)
  if not self._active or generation ~= self._generation then
    return
  end
  if not ok then
    self:_finish(util.format_error(done --[[@as CsvView.Error]]))
  elseif done then
    self:_finish()
  else
    vim.schedule(function()
      self:_run_slice(generation)
    end)
  end
end

--- Start a slice immediately when the job is idle.
function Job:wake()
  if self._active then
    return
  end
  self._generation = self._generation + 1
  self._active = true
  self:_run_slice(self._generation)
end

--- Finish the current generation synchronously.
function Job:flush()
  if not self._active or self._flushing then
    return
  end
  self._flushing = true
  local finished, callback_error = pcall(function()
    while self._active do
      local generation = self._generation
      local ok, err = xpcall(self._step_slice, util.wrap_stacktrace, self, generation, math.huge)
      if self._active and generation == self._generation then
        self:_finish(not ok and util.format_error(err --[[@as CsvView.Error]]) or nil)
      end
    end
  end)
  self._flushing = false
  if not finished then
    error(callback_error)
  end
end

local M = {}

---@param task CsvView.Scheduler.Task
---@param opts { granularity: integer, budget_ns?: number, defer?: boolean }
---@return CsvView.Scheduler.Job
function M.run(task, opts)
  local job = setmetatable({
    _task = task,
    _granularity = opts.granularity,
    _budget_ns = opts.budget_ns or 8e6,
    _generation = 0,
    _active = false,
  }, Job)
  if not opts.defer then
    job:wake()
  end
  return job
end

return M
