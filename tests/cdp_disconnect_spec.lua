vim.opt.runtimepath:append(vim.fn.getcwd())
local checks = 0
local function check(value, message)
  checks = checks + 1
  if tonumber(vim.env.BUFF_COUNTERFACTUAL) == checks then value = not value end
  assert(value, message)
end
local function run()
  local Buff, Transport, Queue = require('buff'), require('buff.transport'), require('buff.operations')
  local start, defer, new_timer = Transport.start, vim.defer_fn, vim.uv.new_timer
  local transport, deferred, deadline
  Transport.start = function()
    transport = { dead = false }
    function transport:on() end
    function transport:stop(callback) self.dead = true; callback() end
    function transport:request(method, _, _, callback)
      if self.dead then callback('browser is closed'); return end
      if method == 'Target.getTargets' then callback(nil, { targetInfos = { { type = 'page', targetId = 'tab' } } })
      elseif method == 'Target.closeTarget' then callback(nil, { success = true })
      elseif method == 'Target.attachToTarget' then callback(nil, { sessionId = 'session' })
      elseif method == 'Page.navigate' then callback(nil, { loaderId = 'loader', frameId = 'frame' })
      else callback(nil, {}) end
    end
    return transport
  end
  vim.defer_fn = function(callback) deferred = callback end
  Buff._start({}, function(err) assert(not err) end)
  local old = transport
  local close_calls = 0
  Buff.controller().backend.close_tab('tab', function() close_calls = close_calls + 1 end)
  check(type(deferred) == 'function' and close_calls == 0, 'close confirmation held before disconnect')
  old.dead = true
  old.on_close('lost')
  Buff._start({}, function(err) assert(not err) end)
  check(transport ~= old and Queue.status().barrier == nil, 'close replacement begins with clear barrier')
  deferred()
  check(Queue.status().barrier == nil, 'stale close confirmation cannot contaminate replacement barrier')
  check(close_calls == 0, 'stale close confirmation cannot publish completion')
  vim.uv.new_timer = function()
    return { start = function(_, _, _, callback) deadline = callback end, stop = function() end, close = function() end }
  end
  local navigation_calls = 0
  Buff.controller().backend.navigate('tab', 'https://example.test', function() navigation_calls = navigation_calls + 1 end)
  check(type(deadline) == 'function' and navigation_calls == 0, 'navigation deadline held before disconnect')
  old = transport
  old.dead = true
  old.on_close('lost')
  check(navigation_calls == 1, 'disconnect settles navigation once')
  Buff._start({}, function(err) assert(not err) end)
  check(transport ~= old and Queue.status().barrier == nil, 'navigation replacement begins with clear barrier')
  deadline()
  vim.wait(20, function() return false end, 1)
  check(Queue.status().barrier == nil, 'stale navigation deadline cannot contaminate replacement barrier')
  check(navigation_calls == 1, 'stale navigation deadline cannot repeat completion')
  vim.uv.new_timer, vim.defer_fn, Transport.start = new_timer, defer, start
  Buff._stop(function(err) assert(not err) end)
end
if type(describe) == 'function' then
  describe('CDP disconnect callbacks', function() it('isolates replacement from held deferred work', run) end)
else
  local ok, err = xpcall(run, debug.traceback)
  if not ok then io.stderr:write(err .. '\n'); vim.cmd('cquit 1') end
  print('cdp disconnect assertions: ' .. checks)
  vim.cmd('qa!')
end
