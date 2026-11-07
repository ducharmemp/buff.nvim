vim.opt.runtimepath:append(vim.fn.getcwd())
local checks = 0
local function check(value, message)
  checks = checks + 1
  if tonumber(vim.env.BUFF_COUNTERFACTUAL) == checks then value = not value end
  assert(value, message)
end
local function wait(predicate) assert(vim.wait(3000, predicate, 5), 'callback deadline') end
local function run()
  local Buff = require('buff')
  local spawn, delete = vim.uv.spawn, vim.fn.delete
  local spawns, remove, profiles = 0, false, {}
  vim.uv.spawn = function(_, opts)
    spawns = spawns + 1
    profiles[spawns] = opts.args[2]:match('^%-%-user%-data%-dir=(.*)$')
    if spawns > 1 then check(vim.fn.isdirectory(profiles[spawns - 1]) == 0, 'replacement spawn waits prior profile deletion') end
    return nil, 'stub spawn failure'
  end
  vim.fn.delete = function(path, flags) if remove then return delete(path, flags) end; return -1 end
  local failure
  Buff._start({ chrome = vim.v.progpath }, function(err) failure = err end)
  wait(function() return failure ~= nil end)
  check(failure:find('browser profile could not be removed:', 1, true) ~= nil, 'spawn failure reports profile cleanup failure')
  check(Buff.controller() == nil and vim.fn.isdirectory(profiles[1]) == 1, 'spawn failure retains unremoved profile without controller')
  local retry_error
  Buff._start({ chrome = vim.v.progpath }, function(err) retry_error = err end)
  wait(function() return retry_error ~= nil end)
  check(retry_error:find('browser profile could not be removed:', 1, true) ~= nil, 'spawn cleanup retry reports persistent deletion failure')
  check(spawns == 1, 'failed spawn cleanup retry blocks replacement spawn')
  remove = true
  local replacement_error
  Buff._start({ chrome = vim.v.progpath }, function(err) replacement_error = err end)
  wait(function() return replacement_error ~= nil end)
  check(spawns == 2 and replacement_error:find('stub spawn failure', 1, true) ~= nil, 'successful cleanup retry permits replacement attempt')
  check(vim.fn.isdirectory(profiles[1]) == 0 and vim.fn.isdirectory(profiles[2]) == 0, 'spawn failure profiles removed after deletion recovers')
  local stopped
  Buff._stop(function(err) stopped = not err end)
  wait(function() return stopped end)
  check(Buff.state() == 'stopped', 'spawn cleanup ownership releases after deletion succeeds')
  vim.uv.spawn, vim.fn.delete = spawn, delete
end
if type(describe) == 'function' then
  describe('spawn cleanup ownership', function() it('retains failed profile deletion until retry succeeds', run) end)
else
  local ok, err = xpcall(run, debug.traceback)
  if not ok then io.stderr:write(err .. '\n'); vim.cmd('cquit 1') end
  print('spawn cleanup assertions: ' .. checks)
  vim.cmd('qa!')
end
