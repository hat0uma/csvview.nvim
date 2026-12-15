-- Usage:
--   nvim -l scripts/perfcompare.lua <base_ref> <head_ref>
--   nvim -l scripts/perfcompare.lua main HEAD
--   PERFCHECK_LINES=50000 PERFCHECK_ITERS=5 nvim -l scripts/perfcompare.lua HEAD .
--
--   nvim -l scripts/perfcompare.lua HEAD~1 HEAD tests/fixtures/test.csv
--
--  Specifying "." will measure the current working tree (including uncommitted changes) as is.
--  The optional third argument benchmarks that file instead of generated data (PERFCHECK_FILE).
--  Both refs are measured with this working tree's scripts/perfcheck.lua, so the harness is identical
--  and refs whose perfcheck.lua predates a harness feature can still be compared.

local stderr = io.stderr
local base_ref = arg[1]
local head_ref = arg[2]
local bench_file = arg[3] and vim.fn.fnamemodify(arg[3], ":p") or nil
if not base_ref or not head_ref then
  stderr:write("Usage: nvim -l scripts/perfcompare.lua <base_ref> <head_ref> [csv_file]\n")
  os.exit(1)
end

local function run_cmd(cmd, opts)
  local res = vim.system(cmd, vim.tbl_extend("force", { text = true }, opts or {})):wait()
  if res.code ~= 0 then
    error(
      string.format("Command failed (%d): %s\n%s", res.code, table.concat(cmd, " "), res.stderr or res.stdout or "")
    )
  end
  return vim.trim(res.stdout or "")
end

local repo_root = run_cmd({ "git", "rev-parse", "--show-toplevel" })

local function resolve_label(ref)
  if ref == "." then
    return "WORKTREE"
  end
  local short = run_cmd({ "git", "-C", repo_root, "rev-parse", "--short", ref })
  return ref == short and short or string.format("%s (%s)", ref, short)
end

local tmp_root = vim.fn.tempname()
vim.fn.mkdir(tmp_root, "p")
local created_worktrees = {}

local function cleanup()
  for _, dir in ipairs(created_worktrees) do
    vim.system({ "git", "-C", repo_root, "worktree", "remove", "--force", dir }):wait()
  end
  pcall(vim.fs.rm, tmp_root, { recursive = true, force = true })
end

local function prepare_dir(ref, slot)
  if ref == "." then
    return repo_root
  end
  local dir = vim.fs.joinpath(tmp_root, "wt_" .. slot)
  run_cmd({ "git", "-C", repo_root, "worktree", "add", "--detach", dir, ref })
  table.insert(created_worktrees, dir)
  return dir
end

local perf_script = vim.fs.joinpath(repo_root, "scripts", "perfcheck.lua")
if vim.fn.filereadable(perf_script) ~= 1 then
  stderr:write("scripts/perfcheck.lua not found in " .. repo_root .. "\n")
  os.exit(1)
end
if bench_file and vim.fn.filereadable(bench_file) ~= 1 then
  stderr:write("File not readable: " .. bench_file .. "\n")
  os.exit(1)
end

local function run_perfcheck(work_dir, slot)
  local json_path = vim.fs.joinpath(tmp_root, "result_" .. slot .. ".json")
  local isolated = vim.fs.joinpath(tmp_root, "xdg_" .. slot)
  vim.fn.mkdir(isolated, "p")

  local cmd = {
    vim.v.progpath,
    "--headless",
    "--clean",
    "-c",
    "luafile " .. vim.fn.fnameescape(perf_script),
    "-c",
    "qa!",
  }

  -- The PERFCHECK_* environment variables of the parent process are automatically inherited, and only the specified keys are overwritten.
  local res = vim
    .system(cmd, {
      cwd = work_dir,
      text = true,
      env = {
        NVIM_APPNAME = "csvview_perf_" .. slot,
        XDG_CONFIG_HOME = isolated,
        XDG_DATA_HOME = isolated,
        XDG_STATE_HOME = isolated,
        XDG_CACHE_HOME = isolated,
        PERFCHECK_JSON = json_path,
        PERFCHECK_PLUGIN_DIR = work_dir,
        PERFCHECK_FILE = bench_file,
      },
    })
    :wait()

  if res.code ~= 0 then
    error(string.format("perfcheck failed for %s (%d):\n%s\n%s", slot, res.code, res.stdout or "", res.stderr or ""))
  end

  local f = assert(io.open(json_path, "r"))
  local content = f:read("*a")
  f:close()
  return vim.json.decode(content)
end

local function fmt_ratio(base, head)
  if base <= 0 or head <= 0 then
    return "N/A"
  end
  local ratio = base / head
  return ratio < 0.01 and "<0.01x" or string.format("%.2fx", ratio)
end

local function print_table(base_label, head_label, b, h)
  local cfg = h.config or b.config or {}
  print(
    string.format(
      "\n### Perf Compare: `%s` vs `%s` (%sLines=%s, Cols=%s, Workers=%s)\n",
      base_label,
      head_label,
      cfg.file and ("File=" .. vim.fn.fnamemodify(cfg.file, ":t") .. ", ") or "",
      tostring(cfg.lines or "?"),
      tostring(cfg.columns or "?"),
      tostring(vim.tbl_get(cfg, "opts", "parser", "workers") or "default")
    )
  )
  print("Ratio = base / head. 2.00x means half the time or half the memory.\n")
  print(string.format("| Metric | %s | %s | Ratio |", base_label, head_label))
  print("| :--- | ---: | ---: | ---: |")

  local rows = {
    { "Cold total (median)", b.cold.total_ms.median, h.cold.total_ms.median, "ms", 2 },
    { "Cold cpu (median)", b.cold.cpu_ms.median, h.cold.cpu_ms.median, "ms", 2 },
    { "Cold parse (median)", b.cold.parse_ms.median, h.cold.parse_ms.median, "ms", 2 },
    { "Cold attach (median)", b.cold.attach_ms.median, h.cold.attach_ms.median, "ms", 2 },
    { "Cold scroll (median)", b.cold.scroll_ms.median, h.cold.scroll_ms.median, "ms", 3 },
    { "Cold RSS growth (median)", b.cold.rss_kb.median, h.cold.rss_kb.median, "KB", 0 },
    { "Warm total (median)", b.warm.total_ms.median, h.warm.total_ms.median, "ms", 2 },
    { "Warm cpu (median)", b.warm.cpu_ms.median, h.warm.cpu_ms.median, "ms", 2 },
    { "Warm parse (median)", b.warm.parse_ms.median, h.warm.parse_ms.median, "ms", 2 },
    { "Warm attach (median)", b.warm.attach_ms.median, h.warm.attach_ms.median, "ms", 2 },
    { "Warm scroll (median)", b.warm.scroll_ms.median, h.warm.scroll_ms.median, "ms", 3 },
    { "Lua heap alloc (median)", b.memory.alloc_kb.median, h.memory.alloc_kb.median, "KB", 0 },
    { "Lua heap resident (median)", b.memory.resident_kb.median, h.memory.resident_kb.median, "KB", 0 },
    { "Lua heap leak (median)", b.memory.leak_kb.median, h.memory.leak_kb.median, "KB", 2 },
  }

  for _, r in ipairs(rows) do
    local fmt = "%." .. r[5] .. "f " .. r[4]
    print(string.format("| %s | %s | %s | %s |", r[1], fmt:format(r[2]), fmt:format(r[3]), fmt_ratio(r[2], r[3])))
  end
  print("")
end

local ok, err = pcall(function()
  local base_label = resolve_label(base_ref)
  local head_label = resolve_label(head_ref)

  stderr:write(string.format("[1/2] Benchmarking base: %s ...\n", base_label))
  local base_dir = prepare_dir(base_ref, "base")
  local base_res = run_perfcheck(base_dir, "base")

  stderr:write(string.format("[2/2] Benchmarking head: %s ...\n", head_label))
  local head_dir = prepare_dir(head_ref, "head")
  local head_res = run_perfcheck(head_dir, "head")

  print_table(base_label, head_label, base_res, head_res)
end)

cleanup()
if not ok then
  stderr:write("ERROR: " .. tostring(err) .. "\n")
  os.exit(1)
end
