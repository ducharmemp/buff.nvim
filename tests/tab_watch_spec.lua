vim.opt.runtimepath:append(vim.fn.getcwd())
local Backend = require("buff.backends.cdp")
local original_start = require("buff.transport").start
local count = 0
local function check(condition, message)
  count = count + 1
  if tonumber(vim.env.BUFF_COUNTERFACTUAL) == count then condition = not condition end
  assert(condition, message)
end
local function wait(predicate)
  assert(vim.wait(2000, predicate, 5), "callback deadline")
end
local function run()
  local transport, backend, ready
  require("buff.transport").start = function()
    transport = { dead = false, listeners = {}, requests = {} }
    function transport:request(method, params, session, cb)
      self.requests[#self.requests + 1] = { method = method, params = params, session = session, cb = cb }
    end
    function transport:on(listener) self.listeners[#self.listeners + 1] = listener end
    function transport:stop(cb) self.dead = true; if self.on_close then self.on_close() end; if cb then cb(nil, true) end end
    function transport:emit(method, params, session)
      for _, listener in ipairs(self.listeners) do listener(method, params or {}, session) end
    end
    return transport
  end
  Backend.start({ timeout = 100 }, function(err, value) assert(not err); backend, ready = value, true end)
  wait(function() return transport and #transport.requests == 1 end)
  transport.requests[1].cb(nil, {})
  wait(function() return ready end)
  local events_a, events_b, off_a, off_b
  backend.watch_tabs(backend, function(event) events_a = events_a or {}; events_a[#events_a + 1] = event end,
    function(err, off) assert(not err); off_a = off end)
  backend:watch_tabs(function(event) events_b = events_b or {}; events_b[#events_b + 1] = event end,
    function(err, off) assert(not err); off_b = off end)
  wait(function() return #transport.requests == 2 end)
  check(transport.requests[2].method == "Target.setDiscoverTargets" and transport.requests[2].params.discover == true, "discovery requested once")
  local info = { targetId = "page-1", type = "page", url = "https://a", title = "A" }
  transport:emit("Target.targetCreated", { targetInfo = info })
  transport.requests[2].cb(nil, {})
  wait(function() return off_a and off_b end)
  check(#transport.requests == 2, "concurrent watchers share discovery")
  check(events_a[1].kind == "created" and events_a[1].id == "page-1" and events_a[1].tab.url == "https://a", "created event shape")
  info = { targetId = "page-1", type = "page", url = "https://b", title = "B" }
  transport:emit("Target.targetInfoChanged", { targetInfo = info })
  check(events_a[2].kind == "changed" and events_a[2].tab.title == "B", "changed event shape")
  off_a(); off_a()
  transport:emit("Target.targetDestroyed", { targetId = "page-1" })
  check(#events_a == 2 and events_b[3].kind == "destroyed" and events_b[3].tab.url == "https://b", "destroyed event preserves page info")
  off_b()
  transport:emit("Target.targetCreated", { targetInfo = { targetId = "ignored", type = "page", url = "https://ignored", title = "Ignored" } })
  check(#events_a == 2 and #events_b == 3, "unsubscribe prevents later notifications")
  local live_events, off_live
  backend:watch_tabs(function(event) live_events = live_events or {}; live_events[#live_events + 1] = event end,
    function(err, off) assert(not err); off_live = off end)
  wait(function() return off_live end)
  check(#transport.requests == 2, "later watcher reuses enabled discovery")
  transport:emit("Target.targetCreated", { targetInfo = { targetId = "worker", type = "service_worker", url = "https://worker", title = "Worker" } })
  transport:emit("Target.targetInfoChanged", { targetInfo = { targetId = "worker", type = "service_worker", url = "https://worker", title = "Changed" } })
  transport:emit("Target.targetDestroyed", { targetId = "worker" })
  check(live_events == nil, "non-page targets are filtered")
  local function navigate(url)
    local outcome = { count = 0 }
    local before_requests = #transport.requests
    backend:navigate('page-1', url or 'https://navigation', function(err, result, detail)
      outcome.count = outcome.count + 1
      outcome.err, outcome.result, outcome.detail = err, result, detail
    end)
    wait(function() return #transport.requests > before_requests or outcome.count > 0 end)
    return outcome
  end
  local function last_request(method)
    wait(function() return transport.requests[#transport.requests].method == method end)
    return transport.requests[#transport.requests]
  end
  local first = navigate()
  last_request('Target.attachToTarget').cb(nil, { sessionId = 'session' })
  for _, method in ipairs({ 'Page.enable', 'DOM.enable', 'Runtime.enable' }) do last_request(method).cb(nil, {}) end
  local response = last_request('Page.navigate')
  response.cb(nil, { loaderId = 'loader-1', frameId = 'frame' })
  check(first.count == 0, 'navigation acknowledgement does not complete load')
  transport:emit('Page.loadEventFired', {}, 'other-session')
  transport:emit('Page.loadEventFired', {}, 'session')
  check(first.count == 0, 'unmatched load and other session cannot complete navigation')
  transport:emit('Page.frameNavigated', { frame = { id = 'frame', loaderId = 'other-loader' } }, 'session')
  transport:emit('Page.loadEventFired', {}, 'session')
  check(first.count == 0, 'wrong loader cannot complete navigation')
  transport:emit('Page.frameNavigated', { frame = { id = 'frame', loaderId = 'loader-1' } }, 'session')
  transport:emit('Page.loadEventFired', {}, 'session')
  check(first.count == 1 and first.result.loaderId == 'loader-1', 'matching load completes navigation')
  transport:emit('Page.loadEventFired', {}, 'session')
  check(first.count == 1, 'load completion removes pending navigation')
  local early = navigate()
  response = last_request('Page.navigate')
  transport:emit('Page.frameNavigated', { frame = { id = 'frame', loaderId = 'early-loader' } }, 'session')
  transport:emit('Page.loadEventFired', {}, 'session')
  check(early.count == 0, 'early load waits for acknowledgement')
  response.cb(nil, { loaderId = 'early-loader', frameId = 'frame' })
  check(early.count == 1 and not early.err, 'event before response completes after acknowledgement')
  local same = navigate('https://navigation#fragment')
  last_request('Page.navigate').cb(nil, { frameId = 'frame' })
  check(same.count == 1 and not same.err, 'same document response completes without load event')
  local rejected = navigate()
  last_request('Page.navigate').cb(nil, { errorText = 'net::ERR_FAILED' })
  check(rejected.count == 1 and rejected.err == 'net::ERR_FAILED', 'navigation error returned')
  local protocol = navigate()
  last_request('Page.navigate').cb('protocol failure')
  check(protocol.count == 1 and protocol.err == 'protocol failure', 'request failure returned')
  local download = navigate()
  last_request('Page.navigate').cb(nil, { isDownload = true })
  check(download.err == 'navigation became a download; page load not observed', 'download does not claim page load')
  local expired = navigate()
  response = last_request('Page.navigate')
  response.cb(nil, { loaderId = 'never-loaded', frameId = 'frame' })
  wait(function() return expired.count > 0 end)
  check(expired.count == 1 and expired.err:find('unknown outcome', 1, true), 'load deadline reports uncertain outcome')
  response.cb(nil, { frameId = 'frame' })
  transport:emit('Page.frameNavigated', { frame = { id = 'frame', loaderId = 'never-loaded' } }, 'session')
  transport:emit('Page.loadEventFired', {}, 'session')
  check(expired.count == 1, 'late response and load after deadline ignored')
  require('buff.operations').replaced()
  local detached = navigate()
  local overlapping = navigate()
  check(overlapping.count == 1 and overlapping.err == 'navigation already in progress', 'overlapping navigation rejected without replacing pending operation')
  last_request('Page.navigate').cb(nil, { loaderId = 'detach', frameId = 'frame' })
  transport:emit('Target.detachedFromTarget', { sessionId = 'session' })
  check(detached.count == 1 and detached.err:find('unknown outcome', 1, true), 'detach fails pending navigation')
  check(detached.detail.outcome == 'unknown' and vim.deep_equal(require('buff.operations').status().barrier, detached.detail), 'detach installs structured barrier')
  require('buff.operations').replaced()
  local disconnected = navigate()
  last_request('Target.attachToTarget').cb(nil, { sessionId = 'session-2' })
  for _, method in ipairs({ 'Page.enable', 'DOM.enable', 'Runtime.enable' }) do last_request(method).cb(nil, {}) end
  response = last_request('Page.navigate')
  response.cb(nil, { loaderId = 'disconnect', frameId = 'frame' })
  transport.on_close()
  check(disconnected.count == 1 and disconnected.err:find('unknown outcome', 1, true), 'disconnect fails pending navigation')
  check(disconnected.detail.outcome == 'unknown' and vim.deep_equal(require('buff.operations').status().barrier, disconnected.detail), 'disconnect installs structured barrier')
  response.cb(nil, { frameId = 'frame' })
  check(disconnected.count == 1, 'disconnect ignores late acknowledgement')
  check(backend.dead and #live_events == 1 and live_events[1].kind == "disconnected", "unexpected disconnect reaches active watcher")
  transport.on_close()
  transport:emit("Target.targetCreated", { targetInfo = { targetId = "after-close", type = "page" } })
  check(#live_events == 1, "disconnect notifies once and removes watchers")
  off_live(); off_live()
  local dead_error
  backend:watch_tabs(function() end, function(err) dead_error = err end)
  wait(function() return dead_error end)
  check(dead_error == "browser is closed", "dead backend rejects watching")
  require("buff.transport").start = original_start

  local failed_transport, failed_backend, failed_ready
  require("buff.transport").start = function()
    failed_transport = { listeners = {}, requests = {} }
    function failed_transport:request(method, _, _, cb) self.requests[#self.requests + 1] = { method = method, cb = cb } end
    function failed_transport:on(listener) self.listeners[#self.listeners + 1] = listener end
    function failed_transport:stop() end
    return failed_transport
  end
  Backend.start({}, function(err, value) assert(not err); failed_backend, failed_ready = value, true end)
  wait(function() return #failed_transport.requests == 1 end)
  failed_transport.requests[1].cb(nil, {})
  wait(function() return failed_ready end)
  local watch_err, second_error, rejected_events
  failed_backend:watch_tabs(function() rejected_events = true end, function(err) watch_err = err end)
  failed_backend:watch_tabs(function() rejected_events = true end, function(err) second_error = err end)
  wait(function() return #failed_transport.requests == 2 end)
  failed_transport.requests[2].cb("discovery failed")
  wait(function() return watch_err and second_error end)
  check(watch_err == "discovery failed" and second_error == "discovery failed", "discovery failure reaches every pending watcher")
  for _, listener in ipairs(failed_transport.listeners) do listener("Target.targetCreated", { targetInfo = { targetId = "failed", type = "page" } }) end
  check(not rejected_events, "failed watchers are removed")
  local recovered, recovered_events
  failed_backend:watch_tabs(function(event) recovered_events = recovered_events or {}; recovered_events[#recovered_events + 1] = event end,
    function(err, off) assert(not err); recovered = off end)
  wait(function() return #failed_transport.requests == 3 end)
  check(failed_transport.requests[3].method == "Target.setDiscoverTargets", "failed discovery can be retried")
  failed_transport.requests[3].cb(nil, {})
  wait(function() return recovered end)
  local stopped_count, stopped_error = 0
  failed_backend:navigate('stop-page', 'https://stop', function(err) stopped_count = stopped_count + 1; stopped_error = err end)
  failed_transport.requests[4].cb(nil, { sessionId = 'stop-session' })
  for index = 5, 7 do failed_transport.requests[index].cb(nil, {}) end
  failed_transport.requests[8].cb(nil, { loaderId = 'stop-loader', frameId = 'stop-frame' })
  failed_backend:stop()
  check(stopped_count == 1 and stopped_error == 'browser stopped (unknown outcome)', 'explicit stop fails load wait')
  failed_transport.requests[8].cb(nil, { frameId = 'stop-frame' })
  check(stopped_count == 1, 'explicit stop removes pending navigation')
  for _, listener in ipairs(failed_transport.listeners) do listener("Target.targetCreated", { targetInfo = { targetId = "stopped", type = "page" } }) end
  check(recovered_events == nil, "explicit stop removes active watchers without disconnect event")
  recovered(); recovered()
  require("buff.transport").start = original_start
end
if type(describe) == "function" then
  describe("CDP tab watching", function() it("discovers tabs and handles watcher lifecycle", run) end)
else
  local ok, err = xpcall(run, debug.traceback)
  require("buff.transport").start = original_start
  if not ok then io.stderr:write(err .. "\n"); vim.cmd("cquit 1") end
  print("tab watch assertions: " .. count)
  vim.cmd("qa!")
end
