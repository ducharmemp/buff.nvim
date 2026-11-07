vim.opt.runtimepath:append(vim.fn.getcwd())
local count = 0
local function check(value, message)
  count = count + 1
  if tonumber(vim.env.BUFF_COUNTERFACTUAL) == count then value = not value end
  assert(value, message)
end
local function wait(fn) assert(vim.wait(5000, fn, 5), 'deadline') end
local function run()
  local Buff, Queue = require('buff'), require('buff.operations')
  local backend = { dead = false, generation = 'regression' }
  local node, document = {}, {}
  local calls, subscriptions, disposed = 0, {}, 0
  local page = { document = document, rows = { { identity = node, role = 'link', name = 'Link', url = 'https://old.test/' } } }
  backend.list_tabs = function(cb) calls = calls + 1; cb(nil, { { id = 'tab', url = 'about:blank' } }) end
  backend.snapshot = function(_, cb) calls = calls + 1; cb(nil, page) end
  backend.subscribe = function(_, _, cb, ready)
    subscriptions[#subscriptions + 1] = cb
    ready(nil, function() disposed = disposed + 1 end)
  end
  local external
  backend.watch_tabs = function(cb, ready) external = cb; ready(nil, function() end) end
  local controller = require('buff.buffers').new(backend)
  controller.tabs.tab = { id = 'tab', url = 'about:blank' }
  local original = Buff.controller
  Buff.controller = function() return controller end
  local API = require('buff.api')
  local a, b = API.client(), API.client()
  local target = { browser = a:inspect().browser, tab = a:inspect({ kind = 'tabs' }).tabs[1].tab }
  local function submit(client, request)
    local result
    client:submit(request, function(value) result = value end)
    wait(function() return result ~= nil end)
    return result
  end
  local snap = submit(a, { action = 'snapshot', target = target }).value
  snap.rows[1].name = 'corrupt'
  local cached = b:inspect({ kind = 'snapshot', target = target })
  check(cached.rows[1].name == 'Link', 'callback snapshot detached')
  cached.rows[1].name = 'second corruption'
  check(a:inspect({ kind = 'snapshot', target = target }).rows[1].name == 'Link', 'two client cache isolation')
  check(cached.rows[1].node == node and cached.document == snap.document and cached.tab == target.tab, 'opaque identities survive copies')
  backend.evaluate = function(_, _, cb) cb(nil, { nested = { value = 'retained' } }) end
  local result = submit(a, { action = 'evaluate', sequence = 1, source = 'x', target = target })
  result.value.result.nested.value = 'corrupt'
  local retained = a:operation(result.id)
  check(retained.value.result.nested.value == 'retained', 'completion record detached')
  retained.value.result.nested.value = 'corrupt again'
  check(a:inspect({ kind = 'result', operation = result.id }).result.nested.value == 'retained', 'nested operation inspection detached')
  local observations = {}
  for _, client in ipairs({ a, b }) do
    local observation = submit(client, { action = 'observe', kind = 'console', target = target }).value.observation
    observations[#observations + 1] = observation
    subscriptions[#subscriptions]({ nested = { value = 'event' } })
    local events = client:inspect({ kind = 'events', observation = observation })
    events.events[1].value.nested.value = string.rep('x', 1048577)
    events.events[2] = {}
    local fresh = client:inspect({ kind = 'events', observation = observation })
    check(#fresh.events == 1 and fresh.events[1].value.nested.value == 'event' and fresh.dropped == 0, 'event copy preserves accounting')
  end
  for _, kind in ipairs({ 'eval', 'console', 'network', 'result' }) do
    local opened = submit(a, { action = 'view', kind = kind == 'result' and 'eval' or kind, target = target })
    assert(opened.value, vim.inspect(opened))
    if kind == 'result' then
      vim.api.nvim_buf_set_lines(opened.value.bufnr, 0, -1, false, { '42' })
      vim.api.nvim_buf_call(opened.value.bufnr, function() vim.cmd('write') end)
      wait(function() return controller.buffers[opened.value.bufnr].result_buffer ~= nil end)
      for _, view in ipairs(a:inspect({ kind = 'views' }).views) do
        if view.kind == 'result' then opened.value = { view = view.view, bufnr = view.bufnr }; break end
      end
    end
    local buf = opened.value.bufnr
    vim.bo[buf].modifiable = true
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, { 'preserve ' .. kind })
    for _, action in ipairs({ 'refresh_view', 'discard_view' }) do
      local before = calls
      local outcome = submit(a, { action = action, target = { view = opened.value.view } })
      check(outcome.outcome == 'failed', action .. ' rejects ' .. kind)
      check(vim.api.nvim_buf_get_lines(buf, 0, -1, false)[1] == 'preserve ' .. kind and calls == before, action .. ' preserves content and dispatch ' .. kind)
    end
  end
  local opened = submit(a, { action = 'view', kind = 'page', target = target })
  local buf = opened.value.bufnr
  vim.api.nvim_set_current_buf(buf)
  local state = controller.buffers[buf]
  local line
  for index, record in pairs(state.records) do if record.identity == node then line = index end end
  assert(line)
  vim.api.nvim_win_set_cursor(0, { line, 0 })
  local navigated
  backend.navigate = function(_, url, cb) navigated = url; cb(nil, {}) end
  page.rows[1].url = 'https://fresh.test/'
  controller:action('follow', buf)
  wait(function() return Queue.status().active == nil and Queue.status().queued == 0 end)
  check(navigated == 'https://fresh.test/', 'human follows fresh URL')
  navigated = nil
  page.rows = {}
  controller:action('follow', buf)
  wait(function() return Queue.status().active == nil and Queue.status().queued == 0 end)
  check(navigated == nil and state.error ~= nil, 'removed link rejects before navigation')
  local first_node, second_node = {}, {}
  page.rows = { { identity = first_node, role = 'link', name = 'First', url = 'https://first.test/' },
    { identity = second_node, role = 'link', name = 'Second', url = 'https://second.test/' } }
  controller:action('refresh', buf)
  wait(function() return Queue.status().active == nil and Queue.status().queued == 0 end)
  local first_line, second_line
  for _, mark in ipairs(vim.api.nvim_buf_get_extmarks(buf, -1, 0, -1, {})) do
    local record = state.records[mark[1]]
    if record and record.identity == first_node then first_line = mark[2] + 1 end
    if record and record.identity == second_node then second_line = mark[2] + 1 end
  end
  assert(first_line and second_line)
  local release
  Queue.submit({ action = 'hold' }, function(done) release = done end)
  wait(function() return release ~= nil end)
  vim.api.nvim_win_set_cursor(0, { first_line, 0 })
  controller:action('follow', buf)
  vim.api.nvim_win_set_cursor(0, { second_line, 0 })
  release({ outcome = 'succeeded' })
  wait(function() return Queue.status().active == nil and Queue.status().queued == 0 end)
  check(navigated == 'https://first.test/', 'queued follow uses row selected at invocation')
  for _ = 3, 128 do submit(a, { action = 'observe', kind = 'console', target = target }) end
  check(submit(a, { action = 'observe', kind = 'console', target = target }).outcome == 'failed', 'observation capacity enforced')
  local notified = {}
  a:on_observation_disposed(function(id) notified[id] = true end)
  b:on_observation_disposed(function(id) notified[id] = true end)
  external({ kind = 'destroyed', id = 'tab' })
  wait(function() return notified[observations[1]] == true end)
  check(notified[observations[2]] == true and disposed >= 2, 'destroyed tab disposes both clients without mutation')
  check(not pcall(a.inspect, a, { kind = 'events', observation = observations[1] }), 'destroyed observation unavailable')
  controller.tabs.tab = { id = 'tab', url = 'about:blank' }
  local replacement_target = { browser = a:inspect().browser, tab = a:inspect({ kind = 'tabs' }).tabs[1].tab }
  check(submit(a, { action = 'observe', kind = 'console', target = replacement_target }).outcome == 'succeeded', 'destroyed observations release capacity')
  a:release(); b:release(); controller:stop(); Buff.controller = original
  for _, mode in ipairs({ 'human', 'api' }) do
    for _, failure in ipairs({ false, true }) do
      local Adapter = require('buff.backends.cdp')
      local old_start = Adapter.start
      local starts, cleanup = 0, nil
      Adapter.start = function(_, cb)
        starts = starts + 1
        cb(nil, { dead = false, generation = 'replace', list_tabs = function(done) done(nil, {}) end,
          stop = function(done) cleanup = done end })
      end
      local first
      Buff._start({}, function(_, value) first = value end)
      first.backend.dead = true
      local done
      local client = API.client()
      if mode == 'api' then client:submit({ action = 'start' }, function(value) done = value end)
      else Buff.start({}, function(err) done = { outcome = err and 'failed' or 'succeeded' } end) end
      wait(function() return cleanup ~= nil end)
      check(starts == 1 and done == nil, mode .. ' dead replacement waits cleanup')
      cleanup(failure and 'cleanup failed' or nil)
      wait(function() return done ~= nil end)
      check(starts == (failure and 1 or 2) and done.outcome == (failure and 'failed' or 'succeeded'), mode .. ' cleanup result gates replacement')
      client:release()
      Buff._stop(function() end)
      cleanup()
      Adapter.start = old_start
    end
  end
end
if type(describe) == 'function' then
  describe('review regressions', function() it('isolates retained data and validates lifecycle and targets', run) end)
else
  local ok, err = xpcall(run, debug.traceback)
  if not ok then io.stderr:write(err .. '\n'); vim.cmd('cquit 1') end
  print('regression assertions: ' .. count)
  vim.cmd('qa!')
end
