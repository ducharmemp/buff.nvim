vim.opt.runtimepath:append(vim.fn.getcwd())
local count = 0
local function check(condition, message)
  count = count + 1
  if tonumber(vim.env.BUFF_COUNTERFACTUAL) == count then condition = not condition end
  assert(condition, message)
end
local function run()
  local Transport = require('buff.transport')
  local original = Transport.start
  local version, exits, transports = {}, {}, 0
  Transport.start = function()
    transports = transports + 1
    local index = transports
    return {
      request = function(_, _, _, _, callback) version[index] = callback end,
      on = function() end,
      stop = function(_, callback) exits[#exits + 1] = callback end,
    }
  end
  local Buff = require('buff')
  local started, stopped, start_error = 0, 0, nil
  Buff.start({}, function(err) started = started + 1; start_error = err end)
  check(transports == 1 and started == 0, 'startup pending')
  Buff.stop(function() stopped = stopped + 1 end)
  check(#exits == 1 and stopped == 0 and started == 0, 'stop waits physical cleanup')
  local replacement_error
  Buff.start({}, function(err) replacement_error = err end)
  check(transports == 1 and replacement_error ~= nil, 'replacement cannot race cleanup')
  version[1](nil, {})
  check(started == 0 and Buff.controller() == nil, 'version success cannot publish cancelled startup')
  exits[1]()
  check(started == 1 and start_error ~= nil and stopped == 1, 'cleanup settles startup and stop')
  version[1]('late failure')
  check(started == 1 and stopped == 1, 'late startup callback cannot settle twice')
  Buff.start({}, function() end)
  check(transports == 2, 'replacement starts after cleanup')
  Buff.stop(function() end)
  exits[2]()
  Transport.start = original
end
if type(describe) == 'function' then
  describe('startup cancellation', function() it('waits for physical cleanup before replacement', run) end)
else
  local ok, err = xpcall(run, debug.traceback)
  if not ok then io.stderr:write(err .. '\n'); vim.cmd('cquit 1') end
  print('startup assertions: ' .. count)
  vim.cmd('qa!')
end
