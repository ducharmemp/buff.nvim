local M = {}

local config = { chrome = nil, headless = false, args = {}, timeout = 5000 }
local function validate(opts)
  assert(type(opts) == "table", "buff: options must be a table")
  for key in pairs(opts) do
    assert(key == "chrome" or key == "headless" or key == "args" or key == "timeout", "buff: unknown setting " .. tostring(key))
  end
  if opts.chrome ~= nil then assert(type(opts.chrome) == "string" and opts.chrome ~= "", "buff: chrome must be a path") end
  if opts.headless ~= nil then assert(type(opts.headless) == "boolean", "buff: headless must be a boolean") end
  if opts.timeout ~= nil then assert(type(opts.timeout) == "number" and opts.timeout > 0, "buff: timeout must be positive") end
  if opts.args ~= nil then
    assert(type(opts.args) == "table" and vim.islist(opts.args), "buff: args must be a list")
    for _, arg in ipairs(opts.args) do
      assert(type(arg) == "string", "buff: arguments must be strings")
      assert(not arg:match("^%-%-user%-data%-dir") and not arg:match("^%-%-remote%-debugging") and not arg:match("^%-%-no%-sandbox"), "buff: profile, debugging and sandbox flags cannot be overridden")
    end
  end
end
local controller
local starting = false
local start_epoch = 0

local function notify(message, level)
  vim.notify("buff: " .. tostring(message), level or vim.log.levels.ERROR)
end

local function event(name, data)
  vim.api.nvim_exec_autocmds("User", { pattern = "Buff" .. name, data = data or {} })
end

function M.setup(opts)
  opts = opts or {}
  validate(opts)
  if opts.chrome ~= nil then config.chrome = opts.chrome end
  if opts.headless ~= nil then config.headless = opts.headless end
  if opts.args ~= nil then config.args = vim.deepcopy(opts.args) end
  if opts.timeout ~= nil then config.timeout = opts.timeout end
  return M
end

function M.start(opts, callback)
  opts = opts or {}
  validate(opts)
  if controller and not controller.backend.dead then
    if callback then callback(nil, controller) end
    return controller
  end
  if starting then
    local err = "Chrome startup is already in progress"
    if callback then callback(err) else notify(err) end
    return nil
  end
  starting = true
  start_epoch = start_epoch + 1
  local epoch = start_epoch
  local settings = vim.tbl_extend("force", config, opts)
  settings.args = vim.deepcopy(settings.args)
  settings.executable = settings.chrome
  require("buff.backends.cdp").start(settings, function(err, backend)
    if epoch ~= start_epoch then
      if backend then backend.stop(function() end) end
      return
    end
    starting = false
    if err then
      if callback then callback(err) else notify(err) end
      event("Error", { error = err })
      return
    end
    if controller then controller:stop() end
    controller = require("buff.buffers").new(backend)
    event("Start", { generation = backend.generation })
    if callback then callback(nil, controller) else M.tabs() end
  end)
end

function M.stop(callback)
  if starting then
    start_epoch = start_epoch + 1
    starting = false
  end
  if not controller then
    if callback then callback() end
    return
  end
  local current = controller
  controller = nil
  current:stop()
  current.backend.stop(function(err)
    event("Stop", { error = err })
    if callback then callback(err) elseif err then notify(err) end
  end)
end

function M.open(uri)
  if not controller or controller.backend.dead then
    notify("start Chrome with :BuffStart")
    return
  end
  local ok, result = pcall(controller.open, controller, uri)
  if not ok then notify(result); return end
  vim.api.nvim_win_set_buf(0, result)
  return result
end

function M.tabs()
  return M.open("browser://tabs")
end

function M.action(name)
  if not controller then return notify("start Chrome with :BuffStart") end
  local ok, err = pcall(controller.action, controller, name)
  if not ok then notify(err) end
end

function M.controller()
  return controller
end

function M.config()
  return vim.deepcopy(config)
end

return M
