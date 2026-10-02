local M = {}

local FILETYPES = { "c", "cpp" }
local BUILD_DIR = "build"
local QF_TITLE = "C build"

local mason_codelldb = vim.fn.stdpath("data") .. "/mason/bin/codelldb"

-- gcc/clang diagnostics with severity first, then the stock patterns (make directory tracking etc.)
local errorformat = table.concat({
  "%f:%l:%c: fatal %trror: %m",
  "%f:%l:%c: %trror: %m",
  "%f:%l:%c: %tarning: %m",
  "%f:%l:%c: %tote: %m",
  vim.go.errorformat,
}, ",")

local building = false
local run = { win = nil, buf = nil, job = nil }
local last_program = {}

local function sh_quote(s)
  return "'" .. s:gsub("'", [['\'']]) .. "'"
end

-- Outermost dir containing one of markers, bounded by the git root (or $HOME)
local function outermost(markers, file)
  local git = vim.fs.root(file, ".git")
  local found = vim.fs.find(markers, {
    upward = true,
    path = vim.fs.dirname(file),
    stop = git and vim.fs.dirname(git) or vim.uv.os_homedir(),
    limit = math.huge,
  })
  return found[#found] and vim.fs.dirname(found[#found])
end

local function detect_project(bufnr)
  local file = vim.api.nvim_buf_get_name(bufnr)
  if file == "" or vim.bo[bufnr].buftype ~= "" then
    vim.notify("Current buffer is not a file", vim.log.levels.ERROR)
    return nil
  end

  local root = outermost({ "CMakeLists.txt" }, file)
  if root then
    return { kind = "cmake", name = vim.fs.basename(root), root = root, out_dir = root .. "/" .. BUILD_DIR }
  end

  root = outermost({ "GNUmakefile", "makefile", "Makefile" }, file)
  if root then
    return { kind = "make", name = vim.fs.basename(root), root = root, out_dir = root }
  end

  if file:match("%.h[hpx]*$") then
    vim.notify("No CMakeLists.txt or Makefile found for this header", vim.log.levels.ERROR)
    return nil
  end

  return {
    kind = "file",
    name = vim.fs.basename(file),
    root = vim.fs.dirname(file),
    source = file,
    program = vim.fn.fnamemodify(file, ":r"),
    compiler = vim.bo[bufnr].filetype == "cpp" and "c++" or "cc",
  }
end

-- Indent width clangd's formatting (format on save) will use: IndentWidth from the nearest
-- .clang-format, else its base style's width (LLVM's 2 when there is no config)
local function indent_width(bufnr)
  local file = vim.api.nvim_buf_get_name(bufnr)
  local config = vim.fs.find({ ".clang-format", "_clang-format" }, {
    upward = true,
    path = vim.fs.dirname(file),
  })[1]
  local width = 2
  if config then
    for _, line in ipairs(vim.fn.readfile(config)) do
      local style = line:match("^BasedOnStyle:%s*['\"]?(%a+)")
      if style == "WebKit" or style == "Microsoft" then
        width = 4
      end
      local indent = line:match("^IndentWidth:%s*(%d+)")
      if indent then
        return tonumber(indent)
      end
    end
  end
  return width
end

local function build_steps(project, clean)
  local jobs = tostring(vim.uv.available_parallelism())

  if project.kind == "cmake" then
    local steps = {}
    -- A failed configure still writes CMakeCache.txt, so check for the generated build system
    local generated = vim.uv.fs_stat(project.out_dir .. "/Makefile") or vim.uv.fs_stat(project.out_dir .. "/build.ninja")
    if not generated then
      steps[#steps + 1] = {
        "cmake",
        "-S",
        project.root,
        "-B",
        project.out_dir,
        "-DCMAKE_BUILD_TYPE=Debug",
        "-DCMAKE_EXPORT_COMPILE_COMMANDS=ON",
      }
    end
    local build = { "cmake", "--build", project.out_dir, "--parallel", jobs }
    if clean then
      build[#build + 1] = "--clean-first"
    end
    steps[#steps + 1] = build
    return steps
  end

  if project.kind == "make" then
    local make = { "make", "-C", project.root, "-j", jobs }
    if clean then
      make[#make + 1] = "-B"
    end
    return { make }
  end

  return { { project.compiler, "-g", "-O0", "-Wall", "-Wextra", project.source, "-o", project.program } }
end

-- Runs each step in order (stdout+stderr merged so make's directory messages stay in order)
local function exec_steps(steps, cwd, on_exit)
  local output = {}

  local function step(i)
    if i > #steps then
      return on_exit(true, output)
    end
    local cmd = table.concat(vim.tbl_map(sh_quote, steps[i]), " ") .. " 2>&1"
    vim.system({ "sh", "-c", cmd }, { cwd = cwd, text = true }, vim.schedule_wrap(function(res)
      vim.list_extend(output, vim.split(res.stdout or "", "\n", { trimempty = true }))
      if res.code ~= 0 then
        return on_exit(false, output)
      end
      step(i + 1)
    end))
  end

  step(1)
end

local function build(project, clean, on_done)
  on_done = on_done or function() end
  if building then
    vim.notify("Build already running", vim.log.levels.WARN)
    return on_done(false)
  end

  building = true
  vim.notify("Building " .. project.name .. "...", vim.log.levels.INFO)

  local cdb = project.kind == "cmake" and project.out_dir .. "/compile_commands.json"
  local had_cdb = cdb and vim.uv.fs_stat(cdb) ~= nil

  exec_steps(build_steps(project, clean), project.root, function(ok, output)
    building = false

    -- clangd doesn't pick up a compile_commands.json created after it started
    if cdb and not had_cdb and vim.uv.fs_stat(cdb) and #vim.lsp.get_clients({ name = "clangd" }) > 0 then
      vim.cmd("lsp restart clangd")
    end

    local items = vim.fn.getqflist({ lines = output, efm = errorformat }).items
    local valid = vim.tbl_filter(function(item)
      return item.valid == 1
    end, items)
    -- Failures without a parseable location (linker, cmake errors) keep the raw output
    if ok or #valid > 0 then
      items = valid
    end

    vim.fn.setqflist({}, " ", { title = QF_TITLE, items = items })
    if #items > 0 then
      local win = vim.api.nvim_get_current_win()
      require("config.quickfix").open()
      if ok then
        vim.api.nvim_set_current_win(win)
      end
    else
      vim.cmd("cclose")
    end

    if ok then
      vim.notify("Build succeeded: " .. project.name, vim.log.levels.INFO)
    else
      vim.notify("Build failed: " .. project.name, vim.log.levels.ERROR)
    end
    on_done(ok)
  end)
end

local function is_elf(path)
  local fd = vim.uv.fs_open(path, "r", 0)
  if not fd then
    return false
  end
  local magic = vim.uv.fs_read(fd, 4, 0)
  vim.uv.fs_close(fd)
  return magic == "\127ELF"
end

local function find_programs(dir)
  local programs = {}
  for name, type in vim.fs.dir(dir, {
    depth = 5,
    skip = function(sub)
      local base = vim.fs.basename(sub)
      return base ~= "CMakeFiles" and not vim.startswith(base, ".")
    end,
  }) do
    local path = dir .. "/" .. name
    if
      type == "file"
      and not vim.fs.basename(name):match("%.so[.%d]*$")
      and vim.uv.fs_access(path, "X")
      and is_elf(path)
    then
      programs[#programs + 1] = path
    end
  end
  table.sort(programs)
  return programs
end

-- Hands the executable to debug/run to cb, or nil if there is none / the pick was cancelled
local function pick_program(project, cb)
  if project.kind == "file" then
    return cb(project.program)
  end

  local programs = find_programs(project.out_dir)
  if #programs == 0 then
    vim.notify("No executable found in " .. project.out_dir, vim.log.levels.ERROR)
    return cb(nil)
  end
  if #programs == 1 then
    return cb(programs[1])
  end

  for i, program in ipairs(programs) do
    if program == last_program[project.root] then
      table.insert(programs, 1, table.remove(programs, i))
      break
    end
  end

  vim.ui.select(programs, {
    prompt = "Select executable",
    format_item = function(program)
      return vim.fs.relpath(project.out_dir, program) or program
    end,
  }, function(choice)
    if choice then
      last_program[project.root] = choice
    end
    cb(choice)
  end)
end

local function build_and_pick(project, cb)
  build(project, false, function(ok)
    if not ok then
      return cb(nil)
    end
    pick_program(project, cb)
  end)
end

-- Output pane at the bottom; focus goes back to the source window
local function open_terminal(cmd, cwd)
  local prev = vim.api.nvim_get_current_win()
  local old = run.buf
  if not (run.win and vim.api.nvim_win_is_valid(run.win)) then
    vim.cmd("botright split")
    run.win = vim.api.nvim_get_current_win()
  end

  run.buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_win_set_buf(run.win, run.buf)
  vim.api.nvim_set_current_win(run.win)
  if old and vim.api.nvim_buf_is_valid(old) then
    vim.api.nvim_buf_delete(old, { force = true })
  end

  local job
  job = vim.fn.jobstart(cmd, {
    term = true,
    cwd = cwd,
    on_exit = function()
      if run.job == job then
        run.job = nil
      end
    end,
  })
  run.job = job
  vim.api.nvim_set_current_win(prev)
end

-- Launch config whose program is resolved by building first, like easy-dotnet's debug
local function launch_config(project)
  local dap = require("dap")
  return {
    name = "Build and debug " .. project.name,
    type = "codelldb",
    request = "launch",
    cwd = project.root,
    args = {},
    stopOnEntry = false,
    terminal = "integrated",
    program = function()
      return coroutine.create(function(dap_co)
        build_and_pick(project, function(program)
          coroutine.resume(dap_co, program or dap.ABORT)
        end)
      end)
    end,
  }
end

function M.build(clean)
  local project = detect_project(0)
  if project then
    build(project, clean)
  end
end

function M.run()
  local project = detect_project(0)
  if not project then
    return
  end
  build_and_pick(project, function(program)
    if program then
      open_terminal({ program }, project.root)
    end
  end)
end

function M.debug()
  local project = detect_project(0)
  if project then
    require("dap").run(launch_config(project))
  end
end

function M.test()
  local project = detect_project(0)
  if not project then
    return
  end
  if project.kind == "file" then
    vim.notify("Tests need a CMake or Make project", vim.log.levels.ERROR)
    return
  end
  build(project, false, function(ok)
    if not ok then
      return
    end
    if project.kind == "cmake" then
      open_terminal({ "ctest", "--test-dir", project.out_dir, "--output-on-failure" }, project.root)
    else
      open_terminal({ "make", "-C", project.root, "test" }, project.root)
    end
  end)
end

function M.stop()
  local dap = require("dap")
  if dap.session() then
    dap.terminate()
  end
  if run.job then
    vim.fn.jobstop(run.job)
  end
end

local dap = require("dap")

dap.adapters.codelldb = {
  type = "executable",
  command = vim.fn.executable(mason_codelldb) == 1 and mason_codelldb or "codelldb",
}

-- F5 without a session in a C/C++ buffer goes through the same build + debug flow as \cd
dap.providers.configs["c-project"] = function(bufnr)
  if not vim.tbl_contains(FILETYPES, vim.bo[bufnr].filetype) then
    return {}
  end
  local project = detect_project(bufnr)
  return project and { launch_config(project) } or {}
end

-- nvim-dap kills codelldb right after `terminated`, before it sends its terminal helper
-- (codelldb-launch) the final message, so the helper prints `Error: Error("EOF while parsing ...")`.
-- The debuggee opens the terminal's tty itself, so only the helper's own stderr is silenced.
dap.listeners.before.initialize["c-project"] = function(session)
  local handlers = session.config.type == "codelldb" and session.handlers and session.handlers.reverse_requests
  local run_in_terminal = handlers and handlers.runInTerminal
  if not run_in_terminal then
    return
  end
  handlers.runInTerminal = function(s, request)
    local args = request.arguments.args
    request.arguments.args = vim.list_extend({ "sh", "-c", 'exec "$@" 2>/dev/null', "codelldb-launch" }, args)
    run_in_terminal(s, request)
  end
end

-- dap-view auto-closes when a session ends; keep it open after the program exits on its own
-- so its output stays visible (\cs / \dx still close it, since those disconnect first)
local disconnected = setmetatable({}, { __mode = "k" })

dap.listeners.before.disconnect["c-project"] = function(session)
  disconnected[session] = true
end

dap.listeners.after.event_terminated["c-project"] = function(session)
  if session.config.type == "codelldb" and not disconnected[session] then
    require("dap-view").open()
  end
end

vim.api.nvim_create_autocmd("FileType", {
  group = vim.api.nvim_create_augroup("UserCDev", { clear = true }),
  pattern = FILETYPES,
  callback = function(event)
    local width = indent_width(event.buf)
    vim.bo[event.buf].shiftwidth = width
    vim.bo[event.buf].tabstop = width

    local map = function(keys, func, desc)
      vim.keymap.set("n", keys, func, { buffer = event.buf, desc = desc, silent = true })
    end

    -- Buffer-local, so they only shadow the global easy-dotnet keys in C/C++ buffers
    map("<leader>cr", M.run, "Run C project")
    map("<leader>cb", function()
      M.build(false)
    end, "Build C project")
    map("<leader>cc", function()
      M.build(true)
    end, "Clean build C project")
    map("<leader>cd", M.debug, "Debug C project")
    map("<leader>ct", M.test, "Run C tests")
    map("<leader>cs", M.stop, "Stop C run/debug session")
  end,
})

return M
