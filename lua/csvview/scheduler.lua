local util = require("csvview.util")
local hrtime = vim.uv.hrtime

---@class CsvView.Scheduler.Task
---@field step fun(self: CsvView.Scheduler.Task, units: integer, budget_ns?: number): boolean
---@field finish fun(self: CsvView.Scheduler.Task, err: string?)

---@class CsvView.Scheduler.Job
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

function Job:_step_slice(generation)
  local start = hrtime()
  repeat
    if self._task:step(self._granularity, self._budget_ns) then
      return true
    end
  until not self._active or generation ~= self._generation or hrtime() - start >= self._budget_ns
  return false
end

function Job:_run_slice(generation)
  if not self._active or generation ~= self._generation then
    return
  end

  local ok, done = xpcall(self._step_slice, util.wrap_stacktrace, self, generation)
  if not self._active or generation ~= self._generation then
    return
  end
  if not ok then
    self:_finish(util.format_error(done))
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
      local ok, err = xpcall(function()
        while self._active and generation == self._generation do
          if self._task:step(self._granularity, self._budget_ns) then
            return
          end
        end
      end, util.wrap_stacktrace)
      if self._active and generation == self._generation then
        self:_finish(not ok and util.format_error(err) or nil)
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
