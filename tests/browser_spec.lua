vim.opt.runtimepath:append(vim.fn.getcwd())
local resolve = require("buff.browser").resolve
local count = 0
local function check(condition, message)
  count = count + 1
  if tonumber(vim.env.BUFF_COUNTERFACTUAL) == count then condition = not condition end
  assert(condition, ("browser check %d: %s"):format(count, message))
end

describe("browser discovery", function()
  local original, paths, mac, result, executable, calls, fail
  local bundle = "/Users/test/Apps/Google Chrome.app/Contents/MacOS/Google Chrome"

  before_each(function()
    original = { env = vim.env.BUFF_CHROME, exepath = vim.fn.exepath, has = vim.fn.has, executable = vim.fn.executable, system = vim.system }
    paths, mac, result, executable, calls, fail = {}, true, { code = 0, stdout = bundle .. "\n" }, true, 0, nil
    vim.env.BUFF_CHROME = nil
    vim.fn.exepath = function(name) return paths[name] or "" end
    vim.fn.has = function(feature) return feature == "mac" and mac and 1 or 0 end
    vim.fn.executable = function(path) return executable and path == bundle and 1 or 0 end
    vim.system = function(cmd)
      calls = calls + 1
      if fail == "spawn" then error("osascript unavailable") end
      return { wait = function()
        if fail == "wait" then error("wait failed") end
        if cmd[1] ~= "/usr/bin/osascript" or cmd[2] ~= "-l" or cmd[3] ~= "JavaScript" then return { code = 1 } end
        if result.registered then
          for i = 6, #cmd do
            if result.registered[cmd[i]] then return { code = 0, stdout = result.registered[cmd[i]] .. "\n" } end
          end
          return { code = 0, stdout = "" }
        end
        return result
      end }
    end
  end)

  after_each(function()
    vim.env.BUFF_CHROME = original.env
    vim.fn.exepath, vim.fn.has, vim.fn.executable, vim.system = original.exepath, original.has, original.executable, original.system
  end)

  it("prefers explicit and environment overrides to executable discovery", function()
    paths.chromium = "/bin/chromium"
    vim.env.BUFF_CHROME = "/environment/browser"
    check(resolve("/configured/browser") == "/configured/browser", "configured override wins")
    check(resolve("") == "/environment/browser", "empty configuration uses BUFF_CHROME")
    check(calls == 0, "overrides skip bundle lookup")
  end)

  it("tries PATH candidates in order before bundle discovery", function()
    vim.env.BUFF_CHROME = ""
    local names = { "chromium", "chromium-browser", "google-chrome" }
    for _, name in ipairs(names) do paths[name] = "/bin/" .. name end
    for _, name in ipairs(names) do
      check(resolve() == paths[name], "PATH selects " .. name)
      paths[name] = nil
    end
    check(calls == 0, "PATH hits skip bundle lookup")
  end)

  it("uses the registered executable path only on macOS", function()
    mac = false
    check(resolve() == nil, "missing browser outside macOS")
    check(calls == 0, "non-macOS skips osascript")
    mac = true
    check(resolve() == bundle, "returns bundle executable with spaces")
    executable = false
    check(resolve() == nil, "rejects non-executable bundle path")
  end)

  it("requests registered Chromium before Chrome", function()
    local chromium = "/opt/Chromium.app/Contents/MacOS/Chromium"
    result.registered = { ["org.chromium.Chromium"] = chromium, ["com.google.Chrome"] = bundle }
    vim.fn.executable = function(path) return (path == chromium or path == bundle) and 1 or 0 end
    check(resolve() == chromium, "registered Chromium wins")
    result.registered["org.chromium.Chromium"] = nil
    check(resolve() == bundle, "registered Chrome alone")
  end)

  it("returns no browser when the bundle lookup fails", function()
    result.code = 1
    check(resolve() == nil, "failed lookup discards stdout")
    result = { code = 0, stdout = "\n" }
    check(resolve() == nil, "empty lookup result")
    fail = "spawn"
    check(resolve() == nil, "osascript spawn error")
    fail = "wait"
    check(resolve() == nil, "osascript wait error")
  end)
end)
