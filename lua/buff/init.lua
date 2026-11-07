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
local startup_resource
local stopping = false
local stop_callbacks = {}
local generation = 0
local scheduler = require('buff.operations')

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

local function lifecycle()
  event('Lifecycle', { state = M.state(), generation = generation })
end

local function dead(backend)
  return backend.dead or (backend.is_dead and backend.is_dead())
end

local disconnect_cleanup
local disconnected
local function bind(current)
  if disconnect_cleanup then disconnect_cleanup(); disconnect_cleanup = nil end
  disconnected = false
  if not current.backend.on_disconnect then return end
  disconnect_cleanup = current.backend.on_disconnect(function(reason)
    if controller ~= current or stopping or disconnected then return end
    disconnected = true
    generation = generation + 1
    lifecycle()
    event('Stop', { error = reason })
  end)
end

function M._start(opts, callback)
  opts = opts or {}
  validate(opts)
  if controller and not dead(controller.backend) then
    if callback then callback(nil, controller) end
    return controller
  end
  if starting or stopping then
    local err = stopping and 'Chrome cleanup is in progress' or "Chrome startup is already in progress"
    if callback then callback(err) else notify(err) end
    return nil
  end
  if startup_resource or (controller and dead(controller.backend)) then
    M._stop(function(err)
      if err then
        if callback then callback(err) else notify(err) end
      else M._start(opts, callback) end
    end)
    return nil
  end
  starting = true
  generation = generation + 1
  lifecycle()
  start_epoch = start_epoch + 1
  local epoch = start_epoch
  local startup_settled = false
  local settings = vim.tbl_extend("force", config, opts)
  settings.args = vim.deepcopy(settings.args)
  settings.executable = settings.chrome
  local resource = require("buff.backends.cdp").start(settings, function(err, backend, cleanup_resource)
    if startup_settled then return end
    startup_settled = true
    if epoch ~= start_epoch then
      if backend then backend.stop(function() end) end
      return
    end
    starting = false
    startup_resource = cleanup_resource
    if err then
      lifecycle()
      if callback then callback(err) else notify(err) end
      event("Error", { error = err })
      return
    end
    if controller then controller:stop() end
    if dead(backend) then
      starting = true
      startup_resource = { stop = backend.stop }
      local cleaned = false
      backend.stop(function(cleanup_err)
        if cleaned then return end
        cleaned = true
        starting = false
        if not cleanup_err then startup_resource = nil end
        lifecycle()
        local failure = cleanup_err or 'browser disconnected during startup'
        if callback then callback(failure) else notify(failure) end
      end)
      return
    end
    controller = require("buff.buffers").new(backend)
    bind(controller)
    scheduler.replaced()
    lifecycle()
    event("Start", { generation = backend.generation })
    if callback then callback(nil, controller) else M.tabs() end
  end)
  if not startup_settled then startup_resource = resource end
end

function M._stop(callback)
  if callback then stop_callbacks[#stop_callbacks + 1] = callback end
  if stopping then return end
  stopping = true
  local already_disconnected = disconnected
  if disconnect_cleanup then disconnect_cleanup(); disconnect_cleanup = nil end
  generation = generation + 1
  lifecycle()
  local resume = scheduler.pause()
  local completed = false
  local function complete(err)
    if completed then return end
    completed = true
    stopping = false
    lifecycle()
    resume()
    local callbacks = stop_callbacks
    stop_callbacks = {}
    if not already_disconnected then event('Stop', { error = err }) end
    for _, done in ipairs(callbacks) do done(err) end
    if err and #callbacks == 0 then notify(err) end
  end
  if startup_resource then
    startup_resource.stop(function(err)
      if completed then return end
      if not err then startup_resource = nil; starting = false end
      complete(err)
    end)
    return
  end
  if not controller then complete(); return end
  local current = controller
  controller = nil
  current:stop()
  current.backend.stop(function(err)
    if completed then return end
    if err then controller = current end
    complete(err)
  end)
end

function M.start(opts, callback)
  validate(opts or {})
  if stopping then
    local err = 'Chrome cleanup is in progress'
    if callback then callback(err) else notify(err) end
    return
  end
  return scheduler.submit({ action = 'human_start', recovery = true, immediate = true }, function(done)
    M._start(opts, function(err, value)
      done({ outcome = err and 'failed' or 'succeeded' })
      if callback then callback(err, value) elseif err then notify(err) else M.tabs() end
    end)
  end)
end

function M.stop(callback)
  if starting or stopping then return M._stop(callback) end
  return scheduler.submit({ action = 'human_stop', recovery = true, immediate = true }, function(done)
    M._stop(function(err)
      done({ outcome = err and 'unknown' or 'succeeded' })
      if callback then callback(err) elseif err then notify(err) end
    end)
  end)
end

function M.generation() return generation end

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

function M.state()
  if stopping then return 'stopping' end
  if starting then return 'starting' end
  if controller and not dead(controller.backend) then return 'running' end
  return 'stopped'
end

function M.config()
  return vim.deepcopy(config)
end

return M
