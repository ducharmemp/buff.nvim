vim.opt.runtimepath:append(vim.fn.getcwd())
local checks = 0
local function check(condition, message)
  checks = checks + 1
  if tonumber(vim.env.BUFF_COUNTERFACTUAL) == checks then condition = not condition end
  assert(condition, message)
end
local function wait(predicate) assert(vim.wait(3000, predicate, 5), 'deadline') end
local function run()
  local Buff = require('buff')
  local backend = { generation = 'api-test', dead = false }
  local node, document = {}, {}
  local calls, pending = 0, nil
  backend.snapshot = function(_, cb) cb(nil, { document = document, rows = { { identity = node, role = 'textbox', kind = 'text', editable = true } } }) end
  backend.list_tabs = function(cb) cb(nil, { { id = 'tab', url = 'about:blank', title = '' } }) end
  backend.evaluate = function(_, _, cb) calls = calls + 1; pending = cb end
  local external
  backend.watch_tabs = function(callback, ready) external = callback; ready(nil, function() end) end
  local controller = require('buff.buffers').new(backend)
  controller.tabs.tab = { id = 'tab', url = 'about:blank' }
  local original_controller, original_state = Buff.controller, Buff.state
  Buff.controller = function() return controller end
  Buff.state = function() return 'running' end
  local API = require('buff.api')
  local a, b = API.client({ interaction = 'noninteractive' }), API.client({ interaction = 'noninteractive' })
  check(API.version() == 1, 'version')
  local browser = a:inspect({ kind = 'status' }).browser
  local tab = a:inspect({ kind = 'tabs' }).tabs[1].tab
  check(type(browser) == 'table' and type(tab) == 'table', 'opaque browser and tab')
  local target = { browser = browser, tab = tab }
  local function submit(client, request)
    local result
    client:submit(request, function(value) result = value end)
    wait(function() return result ~= nil end)
    return result
  end
  local snap = submit(a, { action = 'snapshot', target = target }).value
  check(snap.rows[1].node == node, 'node identity preserved')
  check(type(snap.document) == 'table', 'opaque document')
  check(a:inspect({ kind = 'snapshot', target = target }).document == snap.document, 'cached document identity')
  check(snap.current == false and snap.freshness == 'captured', 'cached captures never claim current external DOM')
  external({ kind = 'changed', id = 'tab' })
  check(a:inspect({ kind = 'snapshot', target = target }).freshness == 'stale', 'human or external invalidation marks capture stale')
  check(submit(a, { action = 'stop' }).error.message == 'browser target required unless starting', 'running stop needs explicit browser')
  check(submit(a, { action = 'stop', target = { browser = {} } }).error.message == 'browser replaced', 'wrong browser stop rejects')
  local huge = submit(a, { action = 'evaluate', target = target, source = string.rep('x', 1048577), sequence = 0 })
  check(huge.outcome == 'failed' and calls == 0, 'oversize request rejected before dispatch')
  local first = a:submit({ action = 'evaluate', target = target, source = 'one', sequence = 1 })
  wait(function() return pending ~= nil end)
  local second = b:submit({ action = 'evaluate', target = target, source = 'two', sequence = 1 })
  first.cancel_observation()
  check(calls == 1 and a:operation(first.id).state == 'running', 'cancel keeps active ownership')
  second.cancel_observation()
  check(b:operation(second.id).outcome == 'cancelled', 'queued cancellation')
  pending(nil, 42)
  wait(function() return a:operation(first.id).state == 'completed' end)
  check(a:operation(first.id).value.result == 42, 'raw evaluation result')
  check(a:inspect({ kind = 'snapshot', target = target }).revision > snap.revision, 'evaluation refreshes retained snapshot')
  local opened = submit(a, { action = 'view', kind = 'page', target = target })
  check(opened.outcome == 'succeeded' and not controller.buffers[opened.value.bufnr].reading, 'view completes its initial read')
  local duplicate = submit(a, { action = 'evaluate', target = target, source = 'one', sequence = 1 })
  check(duplicate.outcome == 'failed' and calls == 1, 'duplicate sequence prevents dispatch')
  document = {}
  local stale = submit(a, { action = 'activate', target = { browser = browser, tab = tab, node = node, document = snap.document } })
  check(stale.outcome == 'failed', 'replacement document rejects node')
  local third = a:submit({ action = 'evaluate', target = target, source = 'late', sequence = 2 })
  wait(function() return calls == 2 end)
  pending('deadline', nil, { code = 'deadline', outcome = 'unknown', message = 'deadline' })
  wait(function() return a:operation(third.id).state == 'completed' end)
  check(a:operation(third.id).effect == 'unknown', 'structured unknown propagated')
  local blocked = submit(b, { action = 'evaluate', target = target, source = 'blocked', sequence = 2 })
  check(blocked.outcome == 'rejected' and calls == 2, 'unknown barrier blocks effects')
  a:release()
  check(a:operation(first.id) == nil and b:operation(blocked.id) ~= nil, 'release isolation')
  check(a:inspect({ kind = 'status' }).state == 'running', 'release does not stop browser')
  b:release()
  require('buff.operations').replaced()
  local bounded_client = API.client()
  backend.snapshot = function(_, cb)
    cb(nil, { document = document, rows = { { identity = node, name = string.rep('x', 1048577) } } })
  end
  local oversized = submit(bounded_client, { action = 'snapshot', target = target }).value
  check(oversized.truncated and #oversized.rows == 0 and oversized.bytes > oversized.limit, 'oversize snapshot omitted with truncation metadata')
  check(#bounded_client:inspect({ kind = 'snapshot', target = target }).rows == 0, 'cached snapshot obeys byte cap')
  bounded_client:release()
  controller:stop()
  require('buff.operations').replaced()
  Buff.controller, Buff.state = original_controller, original_state
end
if type(describe) == 'function' then
  describe('public API', function() it('preserves identities and serializes clients through completion', run) end)
else
  local ok, err = xpcall(run, debug.traceback)
  if not ok then io.stderr:write(err .. '\n'); vim.cmd('cquit 1') end
  print('api assertions: ' .. checks)
  vim.cmd('qa!')
end
