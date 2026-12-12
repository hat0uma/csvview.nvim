local util = require("csvview.util")

local str_byte = string.byte
local str_sub = string.sub

--- @class CsvView.Parser.Source
--- @field get_line fun(self: CsvView.Parser.Source, lnum:integer):string?
--- @field get_line_count fun(self: CsvView.Parser.Source):integer
--- @field invalidate? fun(self: CsvView.Parser.Source)

--- Source that reads lines from a buffer in chunks
--- @class CsvView.Parser.BufferSource: CsvView.Parser.Source
--- @field private _bufnr integer
--- @field private _chunk_size integer
--- @field private _cache string[]?
--- @field private _cache_start integer
--- @field private _cache_end integer
--- @field private _total_lines integer?
local BufferSource = {}
BufferSource.__index = BufferSource

--- New buffer source
---@param bufnr integer
---@param chunk_size integer
---@return CsvView.Parser.BufferSource
function BufferSource:new(bufnr, chunk_size)
  local obj = setmetatable({}, self)
  obj._bufnr = bufnr
  obj._chunk_size = chunk_size
  obj._cache = nil
  obj._cache_start = 0
  obj._cache_end = -1
  obj._total_lines = nil
  return obj
end

--- Get line
---@param lnum integer
---@return string?
function BufferSource:get_line(lnum)
  -- Check if line is in current cache
  local cache = self._cache
  if cache and lnum >= self._cache_start and lnum <= self._cache_end then
    return cache[lnum - self._cache_start + 1]
  end

  -- Ensure total_lines is initialized
  local total_lines = self:get_line_count()

  -- Cache miss: Fetch next chunk (e.g., 100 lines)
  local start_row = lnum - 1
  local end_row = math.min(start_row + self._chunk_size, total_lines)

  cache = vim.api.nvim_buf_get_lines(self._bufnr, start_row, end_row, true)
  self._cache = cache
  self._cache_start = lnum
  self._cache_end = lnum + #cache - 1

  return cache[1]
end

---@return integer
function BufferSource:get_line_count()
  local total_lines = self._total_lines
  if total_lines then
    return total_lines
  end

  total_lines = vim.api.nvim_buf_line_count(self._bufnr)
  self._total_lines = total_lines
  return total_lines
end

function BufferSource:invalidate()
  self._cache = nil
  self._cache_start = 0
  self._cache_end = -1
  self._total_lines = nil
end

--- Source that reads lines from a list of lines
--- @class CsvView.Parser.LinesSource: CsvView.Parser.Source
--- @field private _lines string[]
local LinesSource = {}
LinesSource.__index = LinesSource

---@param lines string[]
---@return CsvView.Parser.LinesSource
function LinesSource:new(lines)
  return setmetatable({ _lines = lines }, self)
end

---@param lnum integer
---@return string?
function LinesSource:get_line(lnum)
  return self._lines[lnum]
end

---@return integer
function LinesSource:get_line_count()
  return #self._lines
end

---@class CsvView.Parser.FieldInfo
---@field start_pos integer 1-based start position of the fields
---@field text string|string[] the text of the field. if the field is a quoted field, it will be a string array.

---@class CsvView.Parser
---@field private _quote_char integer
---@field private _delim_str string
---@field private _is_comment_line fun(lnum:integer, line:string): boolean
---@field private _max_lookahead integer
---@field private _source CsvView.Parser.Source
local CsvViewParser = {}
CsvViewParser.__index = CsvViewParser

--- Create a new CsvView.Parser.
---@param bufnr integer Buffer number.
---@param opts CsvView.InternalOptions Options for parsing.
---@param quote_char string Quote character
---@param delimiter string Delimiter string.
---@return CsvView.Parser
function CsvViewParser:new(bufnr, opts, quote_char, delimiter)
  return CsvViewParser:new_with_source(
    quote_char:byte(),
    delimiter,
    util.create_is_comment(opts),
    opts.parser.max_lookahead,
    BufferSource:new(bufnr, 1000)
  )
end

--- Create a new CsvView.Parser from lines.
---@param quote_char integer Quote character byte.
---@param delimiter string Delimiter string.
---@param is_comment fun(lnum:integer, line:string): boolean
---@param max_lookahead integer Maximum number of lines to look ahead for multi-line fields.
---@param source CsvView.Parser.Source Source for getting lines.
---@return CsvView.Parser
function CsvViewParser:new_with_source(quote_char, delimiter, is_comment, max_lookahead, source)
  local obj = setmetatable({}, self)
  obj._quote_char = quote_char
  obj._delim_str = delimiter
  obj._is_comment_line = is_comment
  obj._max_lookahead = max_lookahead
  obj._source = source
  return obj
end

function CsvViewParser:invalidate_cache()
  if self._source.invalidate then
    self._source:invalidate()
  end
end

function CsvViewParser:delimiter_length()
  return #self._delim_str
end

function CsvViewParser:line_count()
  return self._source:get_line_count()
end

local function append_field(fields, col, line, first, last)
  local text = str_sub(line, first, last)
  local field = fields[col]
  if not field then
    fields[col] = { start_pos = first, text = text }
  elseif type(field.text) == "table" then
    table.insert(field.text, text)
  else
    field.text = { field.text, text }
  end
end

--- Extract field text for delimiter and header detection.
---@param lnum integer
---@return boolean is_comment
---@return CsvView.Parser.FieldInfo[] fields
---@return integer endlnum
function CsvViewParser:parse_line(lnum)
  local source = self._source
  local line = source:get_line(lnum)
  local fields = {}
  if not line then
    return false, fields, lnum
  end
  if self._is_comment_line(lnum, line) then
    return true, fields, lnum
  end
  if #line == 0 then
    return false, fields, lnum
  end

  local limit = math.min(lnum + self._max_lookahead, source:get_line_count())
  local delimiter = self._delim_str
  local delim_first = str_byte(delimiter)
  local col, quoted = 1, false
  while true do
    local first, pos = 1, 1
    while pos <= #line do
      local byte = str_byte(line, pos)
      if byte == self._quote_char then
        if quoted and str_byte(line, pos + 1) == byte then
          pos = pos + 1
        else
          quoted = not quoted
        end
        pos = pos + 1
      elseif not quoted and byte == delim_first and str_sub(line, pos, pos + #delimiter - 1) == delimiter then
        append_field(fields, col, line, first, pos - 1)
        col = col + 1
        pos = pos + #delimiter
        first = pos
      else
        pos = pos + 1
      end
    end
    append_field(fields, col, line, first, #line)
    if not quoted or lnum >= limit then
      return false, fields, lnum
    end
    lnum = lnum + 1
    line = assert(source:get_line(lnum))
  end
end

CsvViewParser.BufferSource = BufferSource
CsvViewParser.LinesSource = LinesSource

return CsvViewParser
