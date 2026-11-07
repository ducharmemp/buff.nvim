vim.opt.runtimepath:append(vim.fn.getcwd())
local checks = 0
local function check(value, message)
  checks = checks + 1
  if tonumber(vim.env.BUFF_COUNTERFACTUAL) == checks then value = not value end
  assert(value, message)
end
local function wait(predicate) assert(vim.wait(3000, predicate, 5), 'deadline') end
local function run()
  local Buff, Transport = require('buff'), require('buff.transport')
  local original = Transport.start
  local transport, version, cleanup
  Transport.start = function()
    transport = { dead = false }
    function transport:request(method, _, _, callback)
      if method == 'Browser.getVersion' then version = callback
      elseif method == 'Target.getTargets' then callback(nil, { targetInfos = { { type = 'page', targetId = 'tab' } } }) end
    end
    function transport:on() end
    function transport:stop(callback) cleanup = callback end
    return transport
  end
  local started, failure
  Buff._start({}, function(err) started, failure = true, err end)
  transport.dead = true
  version(nil, {})
  check(not started and Buff.controller() == nil, 'dead transport version success waits cleanup without adoption')
  cleanup('profile removal failed')
  check(started and failure and failure:find('profile removal failed', 1, true) ~= nil, 'dead startup reports cleanup failure')
  local failed_transport = transport
  local retry_error
  Buff._start({}, function(err) retry_error = err end)
  check(transport == failed_transport and retry_error == nil, 'dead startup replacement waits cleanup retry')
  cleanup('profile removal failed again')
  check(retry_error and retry_error:find('profile removal failed again', 1, true) ~= nil and transport == failed_transport,
    'dead startup failed retry blocks replacement')
  Buff._start({}, function(err) assert(not err) end)
  check(transport == failed_transport, 'dead startup successful retry waits before replacement')
  cleanup()
  check(transport ~= failed_transport, 'dead startup replacement begins after cleanup succeeds')
  version(nil, {})
  local controller = Buff.controller()
  local API = require('buff.api')
  local client = API.client()
  controller.tabs.tab = { id = 'tab' }
  local browser = client:inspect({ kind = 'status' }).browser
  local tab = client:inspect({ kind = 'tabs' }).tabs[1].tab
  local registration, emit, disposed, unsubscribed = nil, nil, 0, 0
  controller.backend.subscribe = function(_, _, callback, done) emit, registration = callback, done end
  client:on_observation_disposed(function() disposed = disposed + 1 end)
  local observation
  client:submit({ action = 'observe', kind = 'console', target = { browser = browser, tab = tab } }, function(value) observation = value end)
  wait(function() return registration ~= nil end)
  local generation = Buff.generation()
  local stop_events = 0
  local autocmd = vim.api.nvim_create_autocmd('User', { pattern = 'BuffStop', callback = function() stop_events = stop_events + 1 end })
  transport.dead = true
  transport.on_close('lost')
  wait(function() return observation ~= nil end)
  check(Buff.generation() == generation + 1 and Buff.state() == 'stopped', 'disconnect advances stopped lifecycle')
  check(Buff.controller() == controller and disposed == 1, 'dead controller retained for cleanup and observation disposed')
  check(client:inspect({ kind = 'status' }).browser == nil and #client:inspect({ kind = 'tabs' }).tabs == 0 and #client:inspect({ kind = 'views' }).views == 0, 'dead resources absent from live API')
  registration(nil, function() unsubscribed = unsubscribed + 1 end)
  registration(nil, function() unsubscribed = unsubscribed + 1 end)
  emit({ late = true })
  check(unsubscribed == 1 and observation.value == nil, 'late registration cleans once without publication')
  transport.on_close('duplicate')
  check(Buff.generation() == generation + 1, 'duplicate close cannot advance generation')
  local stopped
  Buff._stop(function() stopped = true end)
  check(not stopped, 'dead controller cleanup waits')
  cleanup(); cleanup()
  check(stopped and Buff.controller() == nil and stop_events == 1, 'cleanup releases dead controller without duplicate stop event')
  vim.api.nvim_del_autocmd(autocmd)
  client:release()
  client:release()
  Transport.start = original
  local queued, queued_cleanup, queued_error
  Transport.start = function()
    queued = Transport.connect(function() end, function() end, { timeout = 1000 })
    queued.stop = function(_, callback) queued_cleanup = callback end
    return queued
  end
  Buff._start({}, function(err) queued_error = err end)
  queued:feed(vim.json.encode({ id = 1, result = {} }) .. '\0')
  queued:finish('closed before version callback')
  wait(function() return queued_cleanup ~= nil end)
  check(Buff.controller() == nil and queued_error == nil, 'queued version success cannot adopt transport closed before close notification')
  queued_cleanup()
  check(queued_error ~= nil, 'queued version disconnect settles after cleanup')
  Transport.start = original
  local CDP = require('buff.backends.cdp')
  local original_start = CDP.start
  local adopted, cleanup_dead
  CDP.start = function(_, callback)
    local dead_backend = { dead = true, stop = function(done) cleanup_dead = done end }
    callback(nil, dead_backend)
    callback(nil, dead_backend)
    return { stop = function() end }
  end
  Buff._start({}, function(err) adopted = err end)
  check(Buff.controller() == nil and Buff.state() == 'starting' and adopted == nil, 'dead pre-adoption backend retains cleanup ownership')
  cleanup_dead('pre-adoption profile removal failed')
  check(adopted and adopted:find('pre-adoption profile removal failed', 1, true) ~= nil, 'pre-adoption cleanup reports failure')
  local retry_failure
  Buff._start({}, function(err) retry_failure = err end)
  check(retry_failure == nil and Buff.controller() == nil, 'pre-adoption replacement waits retry')
  cleanup_dead('pre-adoption retry failed')
  check(retry_failure == 'pre-adoption retry failed' and Buff.controller() == nil, 'pre-adoption failed retry blocks replacement')
  local stopped
  Buff._stop(function(err) stopped = not err end)
  cleanup_dead()
  check(stopped and Buff.state() == 'stopped', 'pre-adoption cleanup succeeds on retry')
  local replacement_starts = 0
  CDP.start = function() replacement_starts = replacement_starts + 1 end
  Buff._start({})
  check(replacement_starts == 1, 'pre-adoption replacement allowed after cleanup succeeds')
  CDP.start = original_start
end
if type(describe) == 'function' then
  describe('disconnect lifecycle', function() it('rejects dead adoption and disposes live resources', run) end)
else
  local ok, err = xpcall(run, debug.traceback)
  if not ok then io.stderr:write(err .. '\n'); vim.cmd('cquit 1') end
  print('disconnect assertions: ' .. checks)
  vim.cmd('qa!')
end
