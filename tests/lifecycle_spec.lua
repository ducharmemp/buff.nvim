vim.opt.runtimepath:append(vim.fn.getcwd())
local checks = 0
local function check(value, message)
  checks = checks + 1
  if tonumber(vim.env.BUFF_COUNTERFACTUAL) == checks then value = not value end
  assert(value, message)
end
local function wait(predicate) assert(vim.wait(3000, predicate, 5), 'deadline') end
local function run()
  local Buff, Queue = require('buff'), require('buff.operations')
  local cdp = require('buff.backends.cdp')
  local original = cdp.start
  local starts, stops, unsubscribed = 0, 0, 0
  local startup, cleanup
  cdp.start = function(_, callback)
    starts = starts + 1
    startup = callback
    return { stop = function(done) cleanup = function() callback('cancelled'); done() end end }
  end
  local API = require('buff.api')
  local client = API.client()
  local events = {}
  local autocmd = vim.api.nvim_create_autocmd('User', { pattern = 'BuffLifecycle', callback = function(event)
    events[#events + 1] = event.data
  end })
  local first
  client:submit({ action = 'start' }, function(value) first = value end)
  wait(function() return starts == 1 end)
  local generation = client:generation()
  check(generation == client:inspect({ kind = 'status' }).generation and events[1].state == 'starting', 'cached lifecycle generation and starting event')
  local stopped
  client:submit({ action = 'stop' }, function(value) stopped = value end)
  local replacement
  client:submit({ action = 'start' }, function(value) replacement = value end)
  vim.wait(20, function() return false end)
  check(starts == 1 and first == nil and stopped == nil, 'targetless starting stop preempts and queue waits cleanup')
  cleanup()
  wait(function() return starts == 2 end)
  check(first.outcome == 'failed' and stopped.outcome == 'succeeded', 'startup stop records settle before replacement')
  local backend = { dead = false, generation = 'fake' }
  backend.list_tabs = function(cb) cb(nil, { { id = 'tab', url = 'about:blank' } }) end
  backend.stop = function(cb) stops = stops + 1; cleanup = cb end
  backend.subscribe = function(_, _, _, cb) cb(nil, function() unsubscribed = unsubscribed + 1 end) end
  startup(nil, backend)
  wait(function() return replacement ~= nil end)
  local browser = client:inspect({ kind = 'status' }).browser
  local tab = client:inspect({ kind = 'tabs' }).tabs[1].tab
  local observing
  client:submit({ action = 'observe', target = { browser = browser, tab = tab }, kind = 'console' }, function(v) observing = v end)
  wait(function() return observing ~= nil end)
  local hold
  Queue.submit({ action = 'hold' }, function(done) hold = done end)
  wait(function() return hold ~= nil end)
  local human_stopped = false
  Buff.stop(function() human_stopped = true end)
  local stale_stop
  client:submit({ action = 'stop', target = { browser = browser } }, function(value) stale_stop = value end)
  check(stops == 0, 'human stop queues behind active operation')
  hold({ outcome = 'succeeded' })
  wait(function() return stops == 1 end)
  check(unsubscribed == 1 and client:generation() > generation, 'stop event disposes idle observations and advances generation')
  check(not human_stopped and stale_stop == nil, 'human stop owns cleanup until completion')
  cleanup()
  wait(function() return stale_stop ~= nil end)
  check(human_stopped and stale_stop.outcome == 'failed' and stops == 1, 'queued stale browser stop cannot affect replacement generation')
  check(events[#events].state == 'stopped', 'stopped lifecycle event')
  local stop_without_target
  client:submit({ action = 'stop' }, function(value) stop_without_target = value end)
  wait(function() return stop_without_target ~= nil end)
  check(stop_without_target.outcome == 'failed', 'stopped targetless stop rejects')
  local blocked_start
  Queue.submit({ action = 'hold_start' }, function(done) blocked_start = done end)
  wait(function() return blocked_start ~= nil end)
  Buff.start({}, function() end)
  check(starts == 2, 'human start waits behind active operation')
  blocked_start({ outcome = 'succeeded' })
  wait(function() return starts == 3 end)
  Buff.stop(function() end)
  cleanup()
  wait(function() return Queue.status().active == nil end)
  check(Buff.state() == 'stopped', 'human startup preemption settles queue')
  client:release()
  vim.api.nvim_del_autocmd(autocmd)
  cdp.start = original
end
if type(describe) == 'function' then
  describe('shared lifecycle', function() it('serializes cleanup and validates stop generations', run) end)
else
  local ok, err = xpcall(run, debug.traceback)
  if not ok then io.stderr:write(err .. '\n'); vim.cmd('cquit 1') end
  print('lifecycle assertions: ' .. checks)
  vim.cmd('qa!')
end
