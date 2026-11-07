vim.opt.runtimepath:append(vim.fn.getcwd())
local checks = 0
local function check(condition, message)
  checks = checks + 1
  if tonumber(vim.env.BUFF_COUNTERFACTUAL) == checks then condition = not condition end
  assert(condition, message)
end
local function wait(predicate) assert(vim.wait(2000, predicate, 5), 'deadline') end
local function run()
  local Transport = require('buff.transport')
  local original = Transport.start
  local transport = { requests = {} }
  function transport:request(method, params, session, cb)
    self.requests[#self.requests + 1] = { method = method, cb = cb }
  end
  function transport:on(cb) self.listener = cb end
  function transport:stop(cb) if cb then cb() end end
  Transport.start = function() return transport end
  local backend
  require('buff.backends.cdp').start({ timeout = 30 }, function(err, value) assert(not err); backend = value end)
  transport.requests[1].cb(nil, {})
  wait(function() return backend end)
  local result, calls = nil, 0
  backend.close_tab('tab', function(err, value, detail) calls = calls + 1; result = { err = err, value = value, detail = detail } end)
  transport.requests[#transport.requests].cb(nil, { success = true })
  check(result == nil, 'close acknowledgement waits for absence')
  transport.requests[#transport.requests].cb(nil, { targetInfos = { { type = 'page', targetId = 'tab' } } })
  check(result == nil, 'listed target prevents close completion')
  local count = #transport.requests
  wait(function() return #transport.requests > count end)
  transport.requests[#transport.requests].cb(nil, { targetInfos = {} })
  check(calls == 1 and result.value == true and not result.err, 'absence completes close once')
  result = nil
  backend.close_tab('late', function(err, value, detail) result = { err = err, value = value, detail = detail } end)
  transport.requests[#transport.requests].cb(nil, { success = true })
  vim.wait(40, function() return false end)
  transport.requests[#transport.requests].cb(nil, { targetInfos = { { type = 'page', targetId = 'late' } } })
  check(result.detail.outcome == 'unknown' and vim.deep_equal(require('buff.operations').status().barrier, result.detail), 'close deadline installs unknown barrier')
  require('buff.operations').replaced()
  Transport.start = original
  local event, snapshots = nil, 0
  local fake = { generation = 'close', dead = false }
  fake.watch_tabs = function(cb, done) event = cb; done(nil, function() end) end
  fake.list_tabs = function(cb) cb(nil, {}) end
  fake.snapshot = function(_, cb) snapshots = snapshots + 1; cb(nil, { document = 'doc', rows = {} }) end
  local controller = require('buff.buffers').new(fake)
  local buf = controller:open('browser://tab/page')
  wait(function() return snapshots == 1 and not controller.buffers[buf].reading end)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, { 'unsaved' })
  vim.bo[buf].modified = true
  event({ kind = 'created', id = 'tab', tab = { id = 'tab', title = 'Closed', url = 'about:blank' } })
  event({ kind = 'destroyed', id = 'tab', tab = { id = 'tab', title = 'Closed', url = 'about:blank' } })
  wait(function() return controller.buffers[buf].closed end)
  local settled
  controller:reconcile(function() settled = true end)
  wait(function() return settled end)
  check(controller.tabs.tab == nil, 'destroyed metadata cannot reinsert closed tab')
  check(snapshots == 1, 'closed view reconciliation never reattaches')
  check(controller.buffers[buf].blocked and controller.buffers[buf].error == 'tab closed', 'closed view reports blocked state')
  check(vim.bo[buf].modified and vim.api.nvim_buf_get_lines(buf, 0, -1, false)[1] == 'unsaved', 'closed view preserves edits')
  controller:stop()
end
if type(describe) == 'function' then
  describe('tab closure', function() it('waits for absence and reconciles closed views', run) end)
else
  local ok, err = xpcall(run, debug.traceback)
  if not ok then io.stderr:write(err .. '\n'); vim.cmd('cquit 1') end
  print('close assertions: ' .. checks)
  vim.cmd('qa!')
end
