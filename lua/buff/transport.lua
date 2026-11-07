local M = {}
local uv = vim.uv or vim.loop

local function schedule(fn, ...)
  local args = { ... }
  vim.schedule(function() fn(unpack(args)) end)
end

function M.connect(write, close, opts)
  opts = opts or {}
  local self = { dead = false, pending = {}, listeners = {}, next_id = 0, buffer = "" }

  local function uncertain(message)
    local detail = { code = 'unknown', message = message, outcome = 'unknown' }
    require('buff.operations').uncertain(detail)
    return detail
  end

  function self:finish(reason)
    if self.dead then return end
    self.dead = true
    for id, request in pairs(self.pending) do
      self.pending[id] = nil
      request.timer:stop()
      request.timer:close()
      local detail = request.effect and uncertain(reason) or { code = 'disconnected', message = reason, outcome = 'failed' }
      schedule(request.callback, reason .. (request.effect and " (unknown outcome)" or ""), nil, detail)
    end
    close()
    if self.on_close then schedule(self.on_close, reason) end
  end

  function self:request(method, params, session, callback, effect)
    callback = callback or function() end
    if self.dead then schedule(callback, "browser is closed"); return end
    self.next_id = self.next_id + 1
    local id = self.next_id
    local timer = uv.new_timer()
    self.pending[id] = { callback = callback, timer = timer, effect = effect }
    timer:start(opts.timeout or 5000, 0, function()
      local request = self.pending[id]
      if not request then return end
      self.pending[id] = nil
      timer:stop()
      timer:close()
      local message = 'CDP deadline exceeded: ' .. method
      local detail = effect and uncertain(message) or { code = 'deadline', message = message, outcome = 'failed' }
      schedule(callback, message .. (effect and " (unknown outcome)" or ""), nil, detail)
    end)
    local message = { id = id, method = method, params = params and next(params) and params or vim.empty_dict() }
    if session then message.sessionId = session end
    local ok, err = pcall(write, vim.json.encode(message) .. "\0", function(write_err)
      if write_err then self:finish("CDP write failed: " .. tostring(write_err)) end
    end)
    if not ok then self:finish("CDP write failed: " .. tostring(err)) end
  end

  function self:feed(chunk)
    if self.dead then return end
    self.buffer = self.buffer .. chunk
    while true do
      local boundary = self.buffer:find("\0", 1, true)
      if not boundary then
        if #self.buffer > (opts.max_message or 32 * 1024 * 1024) then self:finish("CDP message exceeds limit") end
        return
      end
      if boundary - 1 > (opts.max_message or 32 * 1024 * 1024) then self:finish("CDP message exceeds limit"); return end
      local raw = self.buffer:sub(1, boundary - 1)
      self.buffer = self.buffer:sub(boundary + 1)
      local ok, message = pcall(vim.json.decode, raw)
      if not ok or type(message) ~= "table" then self:finish("invalid CDP JSON"); return end
      if message.id then
        local request = self.pending[message.id]
        if request then
          self.pending[message.id] = nil
          request.timer:stop()
          request.timer:close()
          if message.error then
            schedule(request.callback, "CDP: " .. tostring(message.error.message))
          else
            schedule(request.callback, nil, message.result or {})
          end
        end
      elseif message.method then
        for _, listener in pairs(self.listeners) do
          schedule(function()
            if not self.dead then listener(message.method, message.params or {}, message.sessionId) end
          end)
        end
      end
    end
  end

  function self:on(listener)
    local key = {}
    self.listeners[key] = listener
    return function() self.listeners[key] = nil end
  end

  function self:stop(callback)
    self:finish("browser stopped")
    if callback then schedule(callback, nil, true) end
  end

  return self
end

function M.start(opts)
  opts = opts or {}
  local executable = opts.executable or vim.env.BUFF_CHROME
  if not executable or executable == "" then
    for _, name in ipairs({ "chromium", "chromium-browser", "google-chrome" }) do
      if vim.fn.executable(name) == 1 then executable = name; break end
    end
  end
  if not executable or executable == "" then return nil, "Chromium executable not found" end
  for _, arg in ipairs(opts.args or {}) do
    if type(arg) ~= "string" or arg:match("^%-%-user%-data%-dir") or arg:match("^%-%-remote%-debugging") or arg:match("^%-%-no%-sandbox") then
      return nil, "unsafe Chromium argument"
    end
  end
  local profile = vim.fn.tempname()
  if vim.fn.mkdir(profile, "p", 448) == 0 then return nil, "cannot create browser profile" end
  local input, output, stderr = uv.new_pipe(false), uv.new_pipe(false), uv.new_pipe(false)
  local process, self
  local exited, stop_callbacks = false, {}
  local cleanup_complete, cleanup_error = false, nil
  local cleaned = false
  local stopped = false
  local deadline, remove_profile
  local function cleanup()
    if cleaned then return end
    cleaned = true
    for _, pipe in ipairs({ input, output, stderr }) do
      if not pipe:is_closing() then pipe:close() end
    end
    if process and not exited and not process:is_closing() then
      if stopped then pcall(process.kill, process, "sigterm") else pcall(process.kill, process, "sigkill") end
    end
    if not process then schedule(function() remove_profile() end) end
  end
  self = M.connect(function(data, callback) input:write(data, callback) end, cleanup, opts)
  self.profile = profile
  self.stderr = ""
  remove_profile = function()
    vim.fn.delete(profile, "rf")
    for _ = 1, 4 do
      if vim.fn.isdirectory(profile) == 0 then break end
      vim.fn.delete(profile, "rf")
    end
    cleanup_error = vim.fn.isdirectory(profile) == 1 and ('browser profile could not be removed: ' .. profile) or nil
    cleanup_complete = true
    local callbacks = stop_callbacks
    stop_callbacks = {}
    for _, done in ipairs(callbacks) do done(cleanup_error, cleanup_error == nil) end
  end
  function self:stop(callback)
    if cleanup_complete and cleanup_error then
      cleanup_complete = false
      schedule(remove_profile)
    end
    if callback then
      if cleanup_complete then schedule(callback, cleanup_error, cleanup_error == nil)
      else stop_callbacks[#stop_callbacks + 1] = callback end
    end
    if stopped then return end
    stopped = true
    self:finish("browser stopped")
    if process and not exited and not process:is_closing() then
      pcall(process.kill, process, "sigterm")
      deadline = uv.new_timer()
      deadline:start(2000, 0, function()
        deadline:stop(); deadline:close(); deadline = nil
        if not exited and not process:is_closing() then pcall(process.kill, process, "sigkill") end
      end)
    end
  end
  local args = { "--remote-debugging-pipe", "--user-data-dir=" .. profile, "--no-first-run", "--no-default-browser-check" }
  if opts.headless == true then args[#args + 1] = "--headless=new" end
  for _, arg in ipairs(opts.args or {}) do args[#args + 1] = arg end
  args[#args + 1] = "about:blank"
  local err
  process, err = uv.spawn(executable, { args = args, stdio = { 0, 1, stderr, input, output } }, function(code, signal)
    exited = true
    if deadline then deadline:stop(); deadline:close(); deadline = nil end
    if process and not process:is_closing() then process:close() end
    self:finish("Chromium exited (" .. code .. ", " .. signal .. "): " .. self.stderr)
    schedule(remove_profile)
  end)
  if not process then
    self:finish("cannot start Chromium: " .. tostring(err))
    return nil, "cannot start Chromium: " .. tostring(err), self
  end
  self.pid = err
  output:read_start(function(read_err, data)
    if read_err then self:finish("CDP read failed: " .. tostring(read_err))
    elseif data then self:feed(data)
    else self:finish("CDP pipe closed: " .. self.stderr) end
  end)
  stderr:read_start(function(_, data) if data then self.stderr = (self.stderr .. data):sub(-8192) end end)
  return self
end

return M
