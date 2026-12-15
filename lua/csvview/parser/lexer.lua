--- Byte classification and comment matching shared by the main parser and worker VMs.
--- Keep this module independent of Neovim APIs.
local bit = require("bit")
local ffi = require("ffi")
local bor, lshift = bit.bor, bit.lshift
local u8ptr_t = ffi.typeof("const uint8_t *")

local M = {}

M.CLS_ASCII = 0 -- printable ASCII (not delimiter, quote, or NUL)
M.CLS_DELIM = 1 -- single-byte field delimiter
M.CLS_QUOTE = 2 -- quote byte (higher priority than delimiter when equal)
M.CLS_WIDE = 3 -- control byte (< 0x20) or non-ASCII (>= 0x7F)
M.CLS_END = 4 -- NUL line terminator (0x00)

--- Syntax bytes such as quotes can also require display-width measurement.
---@param byte integer
---@return boolean
function M.is_wide_byte(byte)
  return byte < 0x20 or byte >= 0x7F
end

--- Populate a 256-entry byte classification table for single-byte `delim_byte` and `quote_byte`.
--- Workers use a NUL sentinel. Length-delimited input can contain NUL as data,
--- a delimiter or a quote. Quotes take precedence over delimiters.
---@param cls ffi.cdata* uint8_t[256]
---@param delim_byte integer
---@param quote_byte integer
---@param nul_terminated boolean
function M.fill_cls(cls, delim_byte, quote_byte, nul_terminated)
  for byte = 0, 255 do
    if nul_terminated and byte == 0 then
      cls[byte] = M.CLS_END
    elseif byte == quote_byte then
      cls[byte] = M.CLS_QUOTE
    elseif byte == delim_byte then
      cls[byte] = M.CLS_DELIM
    elseif M.is_wide_byte(byte) then
      cls[byte] = M.CLS_WIDE
    else
      cls[byte] = M.CLS_ASCII
    end
  end
end

---@class CsvView.Parser.Comments
---@field lines integer
---@field prefixes string[] Keep the strings alive while ptrs refers to their bytes.
---@field ptrs ffi.cdata*[]
---@field firsts integer[]

---@param opts CsvView.Options.Parser
---@return CsvView.Parser.Comments
function M.compile_comments(opts)
  local prefixes, ptrs, firsts = {}, {}, {}
  for i, prefix in ipairs(opts.comments or {}) do
    prefixes[i] = prefix
    firsts[i] = prefix:byte()
    ptrs[i] = ffi.cast(u8ptr_t, prefix)
  end
  return { lines = opts.comment_lines or 0, prefixes = prefixes, ptrs = ptrs, firsts = firsts }
end

---@param comments CsvView.Parser.Comments
---@param lnum integer
---@param line_ptr ffi.cdata*
---@param line_len integer
---@return boolean
function M.is_comment(comments, lnum, line_ptr, line_len)
  if lnum <= comments.lines then
    return true
  end
  local prefixes = comments.prefixes
  if #prefixes == 0 or line_len == 0 then
    return false
  end
  local first_byte = line_ptr[0]
  for idx = 1, #prefixes do
    if first_byte == comments.firsts[idx] then
      local prefix_len = #prefixes[idx]
      if line_len >= prefix_len then
        local prefix_ptr = comments.ptrs[idx]
        local j = 1
        while j < prefix_len and line_ptr[j] == prefix_ptr[j] do
          j = j + 1
        end
        if j == prefix_len then
          return true
        end
      end
    end
  end
  return false
end

---@param prefixes string[]
---@return ffi.cdata*? buf
---@return integer num_comments `-1` if the worker format cannot represent these prefixes or allocation fails
function M.pack_comment_prefixes(prefixes)
  local num_comments = #prefixes
  if num_comments == 0 then
    return nil, 0
  end
  local total_bytes = 0
  for idx = 1, num_comments do
    if #prefixes[idx] > 0xFFFF then
      -- Length field in the packed buffer is uint16_t; fall back to exact sequential Parser.
      return nil, -1
    end
    total_bytes = total_bytes + 2 + #prefixes[idx]
  end
  local ok, buf = pcall(ffi.new, "uint8_t[?]", total_bytes)
  if not ok then
    return nil, -1
  end
  local offset = 0
  for idx = 1, num_comments do
    local prefix = prefixes[idx]
    local prefix_len = #prefix
    buf[offset] = prefix_len % 256
    buf[offset + 1] = math.floor(prefix_len / 256)
    offset = offset + 2
    ffi.copy(buf + offset, prefix, prefix_len)
    offset = offset + prefix_len
  end
  return buf, num_comments
end

--- Check whether the NUL-terminated line at `data[pos..]` starts with any packed comment prefix.
--- `comment_buf` encodes `num_comments` entries as `[len_lo, len_hi, bytes...]`.
---@param data ffi.cdata* const uint8_t*
---@param pos integer 0-based byte offset of line start
---@param comment_buf ffi.cdata*? const uint8_t*
---@param num_comments integer
---@return boolean
local function match_comment_prefixes(data, pos, comment_buf, num_comments)
  ---@cast comment_buf -nil
  local offset = 0
  for _ = 1, num_comments do
    local prefix_len = bor(comment_buf[offset], lshift(comment_buf[offset + 1], 8))
    offset = offset + 2
    local matched = true
    for j = 0, prefix_len - 1 do
      local data_byte = data[pos + j]
      if data_byte == 0 or data_byte ~= comment_buf[offset + j] then
        matched = false
        break
      end
    end
    if matched then
      return true
    end
    offset = offset + prefix_len
  end
  return false
end

--- Worker input uses NUL-terminated lines and length-prefixed comment markers.
function M.is_packed_comment(data, pos, lnum, comment_lines, comment_buf, num_comments)
  return lnum <= comment_lines
    or (num_comments > 0 and data[pos] ~= 0 and match_comment_prefixes(data, pos, comment_buf, num_comments))
end

return M
