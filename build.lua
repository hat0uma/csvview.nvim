-- Build script for csvview.nvim's optional native SIMD/multithreaded scanner.
-- Usage:
--   nvim --headless -u NONE -l build.lua
--   (or in lazy.nvim: build = "nvim --headless -u NONE -l build.lua")
--
-- On x86_64 with GCC/Clang, AVX2+PCLMULQDQ functions are compiled with per-function
-- target attributes and dispatched at runtime, so the resulting library runs safely
-- on both AVX2 and pre-AVX2 CPUs. If no C compiler is available, csvview.nvim
-- automatically falls back to its pure LuaJIT engine with zero loss of functionality.

local script = debug.getinfo(1, "S").source:sub(2)
local root = vim.fn.fnamemodify(script, ":p:h")
local src = root .. "/csrc/csvview_native.c"
local out_dir = root .. "/build"
vim.fn.mkdir(out_dir, "p")

local is_win = vim.fn.has("win32") == 1 or vim.fn.has("win64") == 1
local is_mac = vim.fn.has("mac") == 1
local ext = is_win and "dll" or (is_mac and "dylib" or "so")
local out = out_dir .. "/csvview_native." .. ext

local function try_compile(cmd)
  local res = vim.system(cmd, { text = true }):wait()
  return res.code == 0, res.stderr or ""
end

local compilers = is_win and { "gcc", "clang" } or { "cc", "gcc", "clang" }
local last_err = "no C compiler found"

for _, cc in ipairs(compilers) do
  if vim.fn.executable(cc) == 1 then
    local cmd = { cc, "-std=c11", "-O3", "-Wall", "-Wextra", "-shared" }
    if not is_win then
      cmd[#cmd + 1] = "-fPIC"
      cmd[#cmd + 1] = "-D_POSIX_C_SOURCE=200112L"
    end
    cmd[#cmd + 1] = "-o"
    cmd[#cmd + 1] = out
    cmd[#cmd + 1] = src
    if is_win then
      cmd[#cmd + 1] = "-static-libgcc"
      cmd[#cmd + 1] = "-lsynchronization"
    else
      cmd[#cmd + 1] = "-pthread"
    end
    local ok, err = try_compile(cmd)
    if ok then
      print(string.format("[csvview build] Built %s (%s)", out, cc))
      return
    end
    last_err = err
  end
end

io.stderr:write("[csvview build] Failed to build native accelerator: " .. last_err .. "\n")
os.exit(1)
