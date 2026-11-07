vim.opt.runtimepath:append(vim.fn.getcwd())
local Operations = require('buff.operations')
local count = 0
local function check(condition, message)
  count = count + 1
  if tonumber(vim.env.BUFF_COUNTERFACTUAL) == count then condition = not condition end
  assert(condition, message)
end
local function wait(predicate)
  assert(vim.wait(2000, predicate, 5), 'callback deadline')
end
local function run()
  local finish, calls, observed = nil, {}, 0
  local owner = {}
  local first = Operations.submit({ action = 'first', owner = owner }, function(done)
    calls[#calls + 1] = 'first'
    finish = done
  end, function() observed = observed + 1 end)
  local cancelled = Operations.submit({ action = 'cancelled' }, function() calls[#calls + 1] = 'cancelled' end)
  cancelled.cancel_observation()
  check(Operations.operation(cancelled.id).outcome == 'cancelled', 'queued cancellation settles')
  wait(function() return finish ~= nil end)
  first.cancel_observation()
  check(Operations.operation(first.id).state == 'running', 'observer cancellation retains ownership')
  local second = Operations.submit({ action = 'second' }, function(done)
    calls[#calls + 1] = 'second'
    done({ outcome = 'succeeded', completed_steps = 1, effect = 'completed' })
  end)
  check(#calls == 1, 'queued operation cannot overlap')
  finish({ outcome = 'succeeded' })
  wait(function() return Operations.operation(second.id).state == 'completed' end)
  check(observed == 0, 'cancelled observer remains detached')
  check(#calls == 2 and calls[2] == 'second', 'queue resumes after completion')
  local result = Operations.operation(second.id)
  check(result.effect == 'completed' and result.completed_steps == 1, 'effect metadata retained')
  local notification
  Operations.observe(second.id, function(record) notification = record end)
  wait(function() return notification ~= nil end)
  check(notification.id == second.id and notification._job == nil, 'late observer sees public record')
  Operations.uncertain({ code = 'deadline', message = 'unresolved' })
  local denied = Operations.submit({ action = 'effect' }, function() calls[#calls + 1] = 'denied' end)
  wait(function() return Operations.operation(denied.id).state == 'completed' end)
  check(Operations.operation(denied.id).outcome == 'rejected' and #calls == 2, 'barrier denies dispatch')
  local recovery = Operations.submit({ action = 'stop', recovery = true }, function(done) done({ outcome = 'succeeded' }) end)
  wait(function() return Operations.operation(recovery.id).state == 'completed' end)
  check(Operations.operation(recovery.id).outcome == 'succeeded', 'recovery bypasses barrier')
  Operations.replaced()
  check(Operations.status().barrier == nil, 'replacement clears barrier')
  local repeated = 0
  local once = Operations.submit({ action = 'once' }, function(done)
    done({ outcome = 'succeeded' })
    done({ outcome = 'failed' })
  end, function() repeated = repeated + 1 end)
  wait(function() return repeated > 0 end)
  check(repeated == 1 and Operations.operation(once.id).outcome == 'succeeded', 'completion is once')
  for _ = 1, 270 do Operations.submit({ action = 'bounded' }, function(done) done({ outcome = 'succeeded' }) end) end
  wait(function() return Operations.status().queued == 0 and Operations.status().active == nil end)
  check(Operations.operation(first.id) == nil, 'old outcomes expire')
  local between, late = nil, 0
  between = Operations.submit({ action = 'between' }, function(done)
    done({ outcome = 'succeeded' })
    between.cancel_observation()
  end, function() late = late + 1 end)
  wait(function() return Operations.operation(between.id).state == 'completed' end)
  vim.wait(20, function() return false end, 5)
  check(late == 0, 'cancel between completion and delivery suppresses callback')
  local release_finish
  Operations.submit({ action = 'hold' }, function(done) release_finish = done end)
  wait(function() return release_finish ~= nil end)
  local owned = {}
  for _ = 1, 3 do
    owned[#owned + 1] = Operations.submit({ action = 'owned', owner = owner }, function() error('released dispatch') end)
  end
  Operations.release(owner)
  check(Operations.operation(owned[1].id).outcome == 'cancelled' and Operations.operation(owned[3].id).outcome == 'cancelled', 'release cancels every queued owned operation')
  release_finish({ outcome = 'succeeded' })
  local delivered, other = 0, 0
  local completed = Operations.submit({ action = 'delivery', owner = owner }, function(done) done({ outcome = 'succeeded' }) end)
  wait(function() return Operations.operation(completed.id).state == 'completed' end)
  Operations.observe(completed.id, function() delivered = delivered + 1 end)
  local other_owner = {}
  local independent = Operations.submit({ action = 'independent', owner = other_owner }, function(done) done({ outcome = 'succeeded' }) end)
  Operations.observe(independent.id, function() other = other + 1 end)
  Operations.release(owner)
  wait(function() return other == 1 end)
  check(delivered == 0, 'release suppresses already scheduled secondary observation')
  check(other == 1, 'release preserves other owner observation')
  local huge = Operations.submit({ action = 'huge' }, function(done)
    done({ outcome = 'succeeded', effect = 'completed', value = string.rep('x', 1048577) })
  end)
  wait(function() return Operations.operation(huge.id).state == 'completed' end)
  local bounded = Operations.operation(huge.id)
  check(bounded.value == nil and bounded.retention.truncated and bounded.effect == 'completed', 'oversize result reports omitted payload without losing effect')
  local retained = {}
  for i = 1, 12 do
    retained[i] = Operations.submit({ action = 'bytes' }, function(done)
      done({ outcome = 'succeeded', value = string.rep('x', 800000) })
    end)
  end
  wait(function() return Operations.operation(retained[12].id).state == 'completed' end)
  check(Operations.operation(retained[1].id) == nil and Operations.operation(retained[12].id).value ~= nil, 'aggregate payload bytes evict old records')
end
if type(describe) == 'function' then
  describe('operation scheduler', function() it('serializes ownership and retains bounded outcomes', run) end)
else
  local ok, err = xpcall(run, debug.traceback)
  if not ok then io.stderr:write(err .. '\n'); vim.cmd('cquit 1') end
  print('operations assertions: ' .. count)
  vim.cmd('qa!')
end
