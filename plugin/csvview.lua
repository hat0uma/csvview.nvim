local Cmdline = require("csvview.cmdline")
local csvview = require("csvview")

--- Options built from command arguments; create_empty_opts() always provides both sections.
---@class CsvView.CmdlineOptions: CsvView.Options
---@field parser CsvView.Options.Parser
---@field view CsvView.Options.View

local cmdline = Cmdline:new({
  {
    name = "delimiter",
    ---@param options CsvView.CmdlineOptions
    ---@param value string
    set = function(options, value)
      options.parser.delimiter = value
    end,
  },
  {
    name = "quote_char",
    ---@param options CsvView.CmdlineOptions
    ---@param value string
    set = function(options, value)
      options.parser.quote_char = value
    end,
  },
  {
    name = "comment",
    ---@param options CsvView.CmdlineOptions
    ---@param value string
    set = function(options, value)
      options.parser.comments = { value }
    end,
  },
  {
    name = "comment_lines",
    ---@param options CsvView.CmdlineOptions
    ---@param value string
    set = function(options, value)
      options.parser.comment_lines = tonumber(value)
    end,
  },
  {
    name = "display_mode",
    ---@param options CsvView.CmdlineOptions
    ---@param value string
    set = function(options, value)
      -- Unknown modes are reported by config validation.
      options.view.display_mode = value --[[@as CsvView.Options.View.DisplayMode]]
    end,
    candidates = { "highlight", "border" },
  },
  {
    name = "header_lnum",
    ---@param options CsvView.CmdlineOptions
    ---@param value string
    set = function(options, value)
      if value == "false" or value == "none" then
        options.view.header_lnum = false
      elseif value == "true" or value == "auto" then
        options.view.header_lnum = true
      else
        options.view.header_lnum = tonumber(value)
      end
    end,
    candidates = { "none", "auto", "" },
  },
  {
    name = "max_column_width",
    ---@param options CsvView.CmdlineOptions
    ---@param value string
    set = function(options, value)
      local width = tonumber(value)
      if value == "false" or value == "none" or width == 0 then
        options.view.max_column_width = false
      else
        -- Invalid widths are reported by config validation.
        options.view.max_column_width = width or value --[[@as integer]]
      end
    end,
    candidates = { "none", "" },
  },
  {
    name = "sticky_columns",
    ---@param options CsvView.CmdlineOptions
    ---@param value string
    set = function(options, value)
      local count = tonumber(value) or 0
      options.view.sticky_columns = { enabled = count >= 1, count = math.max(count, 1) }
    end,
    candidates = { "0", "1", "2", "3" },
  },
})

---@return CsvView.CmdlineOptions
local function create_empty_opts()
  return {
    parser = {},
    view = {},
  }
end

vim.api.nvim_create_user_command("CsvViewEnable", function(opts)
  local bufnr = vim.api.nvim_get_current_buf()
  local cmdopts = cmdline:parse(opts.args, create_empty_opts())
  csvview.enable(bufnr, cmdopts)
end, {
  desc = "[csvview] Enable csvview",
  nargs = "?",
  complete = function(arg_lead, cmd_line, cursor_pos)
    return cmdline:complete(arg_lead, cmd_line, cursor_pos)
  end,
})

vim.api.nvim_create_user_command("CsvViewDisable", function()
  csvview.disable()
end, {
  desc = "[csvview] Disable csvview",
})

vim.api.nvim_create_user_command("CsvViewToggle", function(opts)
  local bufnr = vim.api.nvim_get_current_buf()
  local cmdopts = cmdline:parse(opts.args, create_empty_opts())
  csvview.toggle(bufnr, cmdopts)
end, {
  desc = "[csvview] Toggle csvview",
  nargs = "?",
  complete = function(arg_lead, cmd_line, cursor_pos)
    return cmdline:complete(arg_lead, cmd_line, cursor_pos)
  end,
})

vim.api.nvim_create_user_command("CsvViewInfo", function(opts)
  local show_debug = opts.bang
  local bufnr = vim.api.nvim_get_current_buf()
  csvview.info(bufnr, show_debug)
end, {
  desc = "[csvview] Show info of csvview",
  bang = true,
})
