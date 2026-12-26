-- Private mode: masks git identities while streaming.
--
--   :Private [on|off]     toggle, or set explicitly
--   NVIM_PRIVATE=1 nvim   force it on for one instance
--
-- The state is a flag file that is checked on every use, so it survives
-- restarts and applies to every running nvim.
local M = {}

local MASK = "*********"
local flag = vim.fs.joinpath(vim.fn.stdpath("state"), "private-mode")

function M.enabled()
  return (vim.env.NVIM_PRIVATE or "") ~= "" or vim.uv.fs_stat(flag) ~= nil
end

-- Merge subjects contain the GitHub account the branch came from
function M.scrub(text)
  text = text:gsub("(Merge pull request #%d+ from )[^/%s]+", "%1" .. MASK)
  text = text:gsub("(Merge .- of )%S+[:/]%S+", "%1" .. MASK)
  return text
end

-- Own name and email, plus the account part of every remote URL
local function identities()
  local found = {}
  local function add(id)
    if id and #id > 2 then
      found[#found + 1] = id
    end
  end

  for _, key in ipairs({ "user.name", "user.email", "github.user" }) do
    add(vim.fn.systemlist({ "git", "config", key })[1])
  end
  for _, line in ipairs(vim.fn.systemlist({ "git", "config", "--get-regexp", [[^remote\..*url$]] })) do
    local url = line:match("^%S+%s+(.+)$") or ""
    local path = url:match("^%a[%w+.-]*://[^/]*/(.+)$") or url:match("^[^/:]+:(.+)$")
    -- everything but the last segment, which is the repo itself
    for owner in (path or ""):gmatch("([^/]+)/") do
      add(owner)
    end
  end

  -- longest first, so a name inside an email doesn't leave the rest behind
  table.sort(found, function(a, b) return #a > #b end)
  return found
end

-- Redact git output lines
function M.redact(lines)
  local ids = vim.tbl_map(function(id)
    return [[\c\V]] .. vim.fn.escape(id, [[\]])
  end, identities())

  return vim.tbl_map(function(line)
    line = M.scrub(line)
    line = line:gsub("^(%s*Author:%s*).*", "%1" .. MASK)
    line = line:gsub("^(%s*Committer:%s*).*", "%1" .. MASK)
    line = line:gsub("^(%s*%a[%w-]*%-[Bb]y:%s*).*", "%1" .. MASK)
    -- raw commit headers, as shown by :Gitsigns show_commit
    line = line:gsub("^(author ).*>", "%1" .. MASK)
    line = line:gsub("^(committer ).*>", "%1" .. MASK)
    -- git blame --date=iso: "<sha> [file] (<author> <date> <line>) text"
    line = line:gsub("^([%^*?]*%x+ .-%().- +(%d%d%d%d%-%d%d%-%d%d %d%d:%d%d:%d%d [+-]%d%d%d%d +%d+%))", "%1" .. MASK .. " %2")
    for _, id in ipairs(ids) do
      line = vim.fn.substitute(line, id, MASK, "g")
    end
    return line
  end, lines)
end

-- Mask names inside gitsigns. This patches internals, so it has to run before
-- gitsigns.setup(): if an update moves one of them, the error stops gitsigns
-- from loading rather than letting names through.
function M.mask_gitsigns()
  local function wrap(mod, name, wrapper)
    local orig = mod and mod[name]
    assert(type(orig) == "function", "private mode: gitsigns internals changed: " .. name)
    mod[name] = function(...)
      return wrapper(orig, ...)
    end
  end

  -- Inline blame, blame popup and blame panel all read authors through this.
  -- It returns a copy, so the cached names come back when private mode is off.
  wrap(require("gitsigns.util"), "convert_blame_info", function(orig, info)
    local ret = orig(info)
    if M.enabled() then
      if ret.author ~= "Not Committed Yet" then
        ret.author, ret.author_mail = MASK, MASK
        ret.committer, ret.committer_mail = MASK, MASK
      end
      ret.summary = M.scrub(ret.summary)
    end
    return ret
  end)

  -- The panel reads summaries straight from the cache
  wrap(require("gitsigns.cache").CacheEntry, "get_blame", function(orig, self, lnum, opts)
    local ret = orig(self, lnum, opts)
    if lnum == nil and M.enabled() and self.blame then
      for _, info in pairs(self.blame.entries) do
        info.commit.summary = M.scrub(info.commit.summary)
      end
    end
    return ret
  end)

  -- Commit views run `git show --format=...`; plain `git show` is file content
  wrap(require("gitsigns.git.repo"), "command", function(orig, self, args, spec)
    local out, err, code = orig(self, args, spec)
    if args[1] == "show" and M.enabled() then
      for _, arg in ipairs(args) do
        if type(arg) == "string" and vim.startswith(arg, "--format=") then
          return M.redact(out), err, code
        end
      end
    end
    return out, err, code
  end)
end

local function set(on)
  if on then
    vim.fn.writefile({}, flag)
  else
    vim.fn.delete(flag)
  end

  -- Redraw the inline blame that is already on screen
  if package.loaded["gitsigns"] then
    local gs = require("gitsigns")
    gs.toggle_current_line_blame(false)
    gs.toggle_current_line_blame(true)
  end

  vim.notify("Private mode " .. (M.enabled() and "ON" or "OFF"))
end

vim.api.nvim_create_user_command("Private", function(cmd)
  if cmd.args == "" then
    set(not M.enabled())
  elseif cmd.args == "on" or cmd.args == "off" then
    set(cmd.args == "on")
  else
    vim.notify("Usage: :Private [on|off]", vim.log.levels.ERROR)
  end
end, {
  nargs = "?",
  complete = function() return { "on", "off" } end,
  desc = "Mask git identities",
})

return M
