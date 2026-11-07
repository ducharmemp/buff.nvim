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
  local original_controller, original_generation, original_state = Buff.controller, Buff.generation, Buff.state
  local controller, generation = nil, 0
  Buff.controller = function() return controller end
  Buff.generation = function() return generation end
  Buff.state = function() return controller and not controller.backend.dead and 'running' or 'stopped' end
  local API = require('buff.api')
  local function submit(client, request)
    local result
    client:submit(request, function(value) result = value end)
    wait(function() return result ~= nil end)
    return result
  end
  for _, stage in ipairs({ 'action', 'list', 'snapshot', 'reconcile', 'navigate_list', 'initial_snapshot', 'node_snapshot', 'view' }) do
    Queue.replaced()
    generation = generation + 1
    local backend = { dead = false }
    local listeners, held, hold_stage = {}, nil, false
    backend.on_disconnect = function(callback)
      listeners[callback] = true
      return function() listeners[callback] = nil end
    end
    local function complete(name, callback, value)
      if hold_stage and stage == name then held = function() callback(nil, value) end
      else callback(nil, value) end
    end
    backend.list_tabs = function(callback) complete(stage == 'navigate_list' and 'navigate_list' or 'list', callback, { { id = 'tab' } }) end
    local document, node = {}, {}
    backend.snapshot = function(_, callback)
      complete(stage == 'initial_snapshot' and 'initial_snapshot' or stage == 'node_snapshot' and 'node_snapshot' or 'snapshot', callback,
        { document = document, rows = { { identity = node, kind = 'text', editable = true } } })
    end
    backend.evaluate = function(_, _, callback) complete('action', callback, 42) end
    backend.navigate = function(_, _, callback) callback(nil, true) end
    backend.activate = function(_, _, callback) callback(nil, true) end
    controller = { backend = backend, tabs = { tab = { id = 'tab' } }, buffers = {} }
    controller.reconcile = function(_, callback) complete(stage == 'view' and 'view' or 'reconcile', callback) end
    local client = API.client()
    local browser = client:inspect({ kind = 'status' }).browser
    local tab = client:inspect({ kind = 'tabs' }).tabs[1].tab
    local target = { browser = browser, tab = tab }
    local capture = submit(client, { action = 'snapshot', target = target }).value
    local state = { buf = vim.api.nvim_create_buf(false, true), id = 'tab', view = 'page' }
    controller.buffers[state.buf] = state
    local view = client:inspect({ kind = 'views' }).views[1].view
    controller.action = function() end
    hold_stage = true
    local request = { action = 'evaluate', source = '42', sequence = 1, target = target }
    if stage == 'navigate_list' then request = { action = 'navigate', url = 'about:blank', target = target }
    elseif stage == 'initial_snapshot' then request = { action = 'snapshot', target = target }
    elseif stage == 'node_snapshot' then request = { action = 'activate', target = { browser = browser, tab = tab, document = capture.document, node = node } }
    elseif stage == 'view' then request = { action = 'view', command = 'help', target = { browser = browser, view = view } } end
    local deliveries, result = 0, nil
    local operation = client:submit(request, function(value) deliveries = deliveries + 1; result = value end)
    wait(function() return held ~= nil end)
    backend.dead = true
    for callback in pairs(listeners) do callback('lost') end
    wait(function() return result ~= nil end)
    local expected = stage == 'initial_snapshot' or stage == 'view'
    check(result.outcome == (expected and 'failed' or 'unknown'), stage .. ' disconnect outcome')
    check((Queue.status().barrier ~= nil) == not expected, stage .. ' preserves uncertainty barrier')
    local execution_generation = generation
    generation = generation + 1
    Queue.replaced()
    local replacement_document = {}
    local replacement_state = { buf = vim.api.nvim_create_buf(false, true), id = 'replacement', view = 'page' }
    controller = { backend = { dead = false, snapshot = function(_, callback)
      callback(nil, { document = replacement_document, rows = {} })
    end }, tabs = { replacement = { id = 'replacement', title = 'replacement' } }, buffers = { [replacement_state.buf] = replacement_state } }
    local replacement_browser = client:inspect({ kind = 'status' }).browser
    local replacement_tab = client:inspect({ kind = 'tabs' }).tabs[1].tab
    local replacement_view = client:inspect({ kind = 'views' }).views[1].view
    local replacement_target = { browser = replacement_browser, tab = replacement_tab }
    local replacement_capture = submit(client, { action = 'snapshot', target = replacement_target }).value
    held(); held()
    vim.wait(20, function() return false end)
    check(deliveries == 1 and client:operation(operation.id).outcome == result.outcome, stage .. ' late callbacks settle once')
    check(client:inspect({ kind = 'status' }).browser == replacement_browser and client:inspect({ kind = 'tabs' }).tabs[1].tab == replacement_tab
      and client:inspect({ kind = 'views' }).views[1].view == replacement_view
      and client:inspect({ kind = 'snapshot', target = replacement_target }).document == replacement_capture.document,
      stage .. ' late callback preserves replacement resources')
    check(controller.tabs.replacement.title == 'replacement' and controller.buffers[replacement_state.buf] == replacement_state
      and controller.tabs.tab == nil, stage .. ' late callback preserves replacement controller')
    check(client:operation(operation.id).resource_generation == execution_generation and result.resource_generation == execution_generation
      and result.resource_generation ~= generation, stage .. ' original operation history retains execution generation')
    vim.api.nvim_buf_delete(replacement_state.buf, { force = true })
    client:release()
    vim.api.nvim_buf_delete(state.buf, { force = true })
  end
  Queue.replaced()
  generation = generation + 1
  local registration, emit, cleanups, disposals = nil, nil, 0, 0
  local backend = { dead = false }
  backend.subscribe = function(_, _, callback, done) emit, registration = callback, done end
  controller = { backend = backend, tabs = { tab = { id = 'tab' } }, buffers = {} }
  local client = API.client()
  local target = { browser = client:inspect({ kind = 'status' }).browser, tab = client:inspect({ kind = 'tabs' }).tabs[1].tab }
  client:on_observation_disposed(function() disposals = disposals + 1 end)
  local published = 0
  client:submit({ action = 'observe', kind = 'console', target = target }, function() published = published + 1 end)
  wait(function() return registration ~= nil end)
  client:release()
  check(disposals == 1, 'release disposes pending observation')
  registration(nil, function() cleanups = cleanups + 1 end)
  registration(nil, function() cleanups = cleanups + 1 end)
  emit({ late = true })
  wait(function() return Queue.status().active == nil end)
  check(cleanups == 1 and published == 0, 'released late registration cleans once without publication')
  Buff.controller, Buff.generation, Buff.state = original_controller, original_generation, original_state
end
if type(describe) == 'function' then
  describe('disconnect reconciliation', function() it('settles at every asynchronous stage without restoring resources', run) end)
else
  local ok, err = xpcall(run, debug.traceback)
  if not ok then io.stderr:write(err .. '\n'); vim.cmd('cquit 1') end
  print('disconnect reconciliation assertions: ' .. checks)
  vim.cmd('qa!')
end
