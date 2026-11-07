local M = {}
local Buff = require('buff')
local Queue = require('buff.operations')
local current, browser, generation
local tabs, reverse, documents, snapshots = {}, {}, {}, {}
local revision = 0
local snapshot_limit = 1048576
local snapshot_total = 8388608
local snapshot_order = {}
local observations, views = {}, setmetatable({}, { __mode = 'k' })

local disposal_listeners = setmetatable({}, { __mode = 'k' })
local function dispose(identity)
  local item = observations[identity]
  if not item then return end
  observations[identity] = nil
  if item.unsubscribe then item.unsubscribe() end
  for callback in pairs(disposal_listeners[item.owner] or {}) do pcall(callback, identity) end
end

local function sync()
  local controller = Buff.controller()
  if controller and (controller.backend.dead or (controller.backend.is_dead and controller.backend.is_dead())) then controller = nil end
  if controller ~= current or generation ~= Buff.generation() then
    generation = Buff.generation()
    for identity in pairs(observations) do dispose(identity) end
    observations, views, tabs, reverse, documents, snapshots = {}, setmetatable({}, { __mode = 'k' }), {}, {}, {}, {}
    snapshot_order = {}
    current, browser = controller, controller and Queue.identity() or nil
    revision = revision + 1
  end
  return controller
end

vim.api.nvim_create_autocmd('User', { pattern = 'BuffLifecycle', callback = function() sync() end })
vim.api.nvim_create_autocmd('User', { pattern = 'BuffTabDestroyed', callback = function(event)
  if event.data.controller ~= tostring(current) then return end
  local id = event.data.id
  for identity, item in pairs(observations) do if item.tab == id then dispose(identity) end end
  if reverse[id] then tabs[reverse[id]] = nil end
  reverse[id], documents[id], snapshots[id] = nil, nil, nil
end })
local function tab_identity(id)
  if not reverse[id] then reverse[id] = Queue.identity(); tabs[reverse[id]] = id end
  return reverse[id]
end

local function view_list()
  local result = {}
  if current then
    for buf, state in pairs(current.buffers) do
      if not views[state] then views[state] = Queue.identity() end
      result[#result + 1] = { view = views[state], tab = state.id and tab_identity(state.id), kind = state.view,
        bufnr = buf, modified = vim.bo[buf].modified, stale = state.stale, blocked = state.blocked, error = state.error }
    end
  end
  return result
end

local function status()
  sync()
  local scheduler = Queue.status()
  return { version = 1, state = Buff.state(), browser = browser, generation = Buff.generation(), uncertainty = scheduler.barrier,
    scheduler = { active = scheduler.active, queued = scheduler.queued } }
end

local function snapshot(id, value)
  local previous = documents[id]
  if not previous or previous.raw ~= value.document then documents[id] = { raw = value.document, identity = Queue.identity() } end
  local rows = {}
  for _, row in ipairs(value.rows) do
    local copy = {}
    for key, field in pairs(row) do if key ~= 'identity' then copy[key] = Queue.copy(field) end end
    copy.node = row.identity and Queue.identity(row.identity)
    rows[#rows + 1] = copy
  end
  revision = revision + 1
  local result = { browser = browser, tab = tab_identity(id), document = documents[id].identity, rows = rows, revision = revision }
  result.controller_revision = current and current.cache_revision
  result.freshness = 'captured'
  result.current = false
  result.bytes = Queue.size(result)
  if result.bytes > snapshot_limit then
    result.rows = {}
    result.truncated = true
    result.limit = snapshot_limit
  end
  snapshots[id] = result
  for i = #snapshot_order, 1, -1 do if snapshot_order[i] == id then table.remove(snapshot_order, i) end end
  snapshot_order[#snapshot_order + 1] = id
  local bytes = 0
  for _, value in pairs(snapshots) do bytes = bytes + Queue.size(value) end
  while bytes > snapshot_total or #snapshot_order > 256 do
    local oldest = table.remove(snapshot_order, 1)
    bytes = bytes - Queue.size(snapshots[oldest])
    snapshots[oldest] = nil
  end
  return result
end

function M.version() return 1 end

function M.client(options)
  options = options or {}
  assert(options.interaction == nil or options.interaction == 'noninteractive', 'unsupported interaction mode')
  local client, released, sequence = {}, false, 0
  local owned = setmetatable({}, { __mode = 'k' })

  function client:inspect(request)
    sync()
    request = request or { kind = 'status' }
    local kind = request.kind
    if kind == 'status' then return status() end
    if kind == 'operation' then return self:operation(request.operation) end
    if kind == 'result' then local record = self:operation(request.operation); return record and record.value end
    if kind == 'views' then return { views = view_list() } end
    if kind == 'tabs' then
      local result = {}
      if current then
        for id, tab in pairs(current.tabs) do result[#result + 1] = { tab = tab_identity(id), url = tab.url, title = tab.title } end
      end
      return { browser = browser, tabs = result, revision = revision }
    end
    if kind == 'snapshot' then
      local target = request.target or {}
      if target.browser and target.browser ~= browser then return nil end
      local value = snapshots[tabs[target.tab]]
      if value and value.controller_revision ~= (current and current.cache_revision) then
        value.freshness = 'stale'
      end
      return Queue.copy(value)
    end
    if kind == 'events' then
      local item = observations[request.observation]
      assert(item and item.owner == client, 'observation expired or unknown')
      return { browser = browser, tab = tab_identity(item.tab), observation = request.observation, kind = item.kind,
        events = Queue.copy(item.events), dropped = item.dropped, revision = item.sequence }
    end
    error('unknown inspection kind')
  end

  function client:generation() return Buff.generation() end

  function client:operation(id)
    if not owned[id] then return nil end
    return Queue.operation(id)
  end

  function client:observe(id, callback)
    assert(owned[id], 'operation expired or unknown')
    return Queue.observe(id, callback)
  end

  function client:on_observation_disposed(callback)
    assert(not released, 'client released')
    disposal_listeners[client] = disposal_listeners[client] or {}
    disposal_listeners[client][callback] = true
    return function() if disposal_listeners[client] then disposal_listeners[client][callback] = nil end end
  end
  function client:release()
    released = true
    Queue.release(client)
    for id, item in pairs(observations) do
      if item.owner == client then dispose(id) end
    end
    disposal_listeners[client] = nil
    owned = {}
  end

  function client:submit(request, callback)
    assert(not released, 'client released')
    assert(type(request) == 'table' and type(request.action) == 'string', 'action required')
    local action = request.action
    local request_error
    if Queue.size(request) > 1048576 then
      request_error = 'request exceeds 1048576 byte retention limit'
      action = action:sub(1, 128)
      request = { action = action, sequence = request.sequence }
    end
    local target = request.target or {}
    local sequence_error
    if action == 'evaluate' then
      if type(request.sequence) ~= 'number' or request.sequence % 1 ~= 0 or request.sequence <= sequence then
        sequence_error = 'evaluation sequence must increase'
      else sequence = request.sequence end
    end
    local stopped, stop_error
    sync()
    local stop_generation = Buff.generation()
    local stop_starting = action == 'stop' and Buff.state() == 'starting' and not target.browser
    local stop_invalid = action == 'stop' and not target.browser and not stop_starting
    if stop_starting and not request_error then
      Buff._stop(function(err) stopped, stop_error = true, err end)
    end
    local operation = Queue.submit({ action = action, owner = client, recovery = action == 'stop' or action == 'start' }, function(done)
      sync()
      local current, operation_generation = current, Buff.generation()
      local effect = 'none'
      local settled, completing, disconnect_off = false, false, nil
      local function live()
        sync()
        return current ~= nil and Buff.controller() == current and Buff.generation() == operation_generation
          and not current.backend.dead and not (current.backend.is_dead and current.backend.is_dead())
      end
      local function settle(result)
        if settled then return end
        settled = true
        result.resource_generation = operation_generation
        if disconnect_off then disconnect_off(); disconnect_off = nil end
        done(result)
      end
      local function lost()
        if settled then return end
        local unknown = effect ~= 'none' or Queue.status().barrier ~= nil
        settle({ outcome = unknown and 'unknown' or 'failed', effect = unknown and 'unknown' or 'none',
          error = { code = 'browser_disconnected', message = 'browser disconnected', outcome = unknown and 'unknown' or 'failed' },
          reconciliation = { state = 'completed', views = {} } })
      end
      local function guard(callback)
        local called = false
        return function(...)
          if called or settled then return end
          called = true
          if not live() then lost(); return end
          callback(...)
        end
      end
      if current and current.backend.on_disconnect and action ~= 'stop' and action ~= 'start' then
        disconnect_off = current.backend.on_disconnect(lost)
      end
      local function complete(err, value, detail)
        if settled or completing then return end
        completing = true
        if action ~= 'stop' and action ~= 'start' and current and not live() then lost(); return end
        if detail and detail.effect then effect = detail.effect end
        if detail and detail.outcome == 'unknown' then effect = 'unknown' end
        local uncertainty = detail and detail.outcome == 'unknown' or Queue.status().barrier ~= nil
        local outcome = err and (uncertainty and 'unknown' or 'failed') or 'succeeded'
        local function finish()
          settle({ outcome = outcome, value = value, effect = err and (uncertainty and 'unknown' or effect) or effect,
            error = err and (detail or { code = 'operation_failed', message = tostring(err) }),
            completed_steps = effect == 'completed' and 1 or 0,
            reconciliation = { state = 'completed', views = view_list() } })
        end
        if current and effect ~= 'none' and action ~= 'stop' then
          current.backend.list_tabs(guard(function(list_err, values)
            if not list_err then
              current.tabs = {}
              for _, tab in ipairs(values) do current.tabs[tab.id] = tab end
              for token, id in pairs(tabs) do
                if not current.tabs[id] then
                  tabs[token], reverse[id], documents[id], snapshots[id] = nil, nil, nil, nil
                  for identity, item in pairs(observations) do
                    if item.tab == id then
                      dispose(identity)
                    end
                  end
                end
              end
            end
            local ids = {}
            for id in pairs(snapshots) do ids[#ids + 1] = id end
            local function refresh(index)
              local id = ids[index]
              if not id then current:reconcile(guard(finish)); return end
              current.backend.snapshot(id, guard(function(snapshot_err, value)
                if snapshot_err then snapshots[id] = nil else snapshot(id, value) end
                refresh(index + 1)
              end))
            end
            refresh(1)
          end))
        else finish() end
      end
      local function reject(message) complete(message) end
      if request_error then reject(request_error); return end
      if sequence_error then reject(sequence_error); return end
      if action == 'start' then
        local old = current
        Buff._start(request.options, function(err)
          sync()
          current, operation_generation = Buff.controller(), Buff.generation()
          if not err and current ~= old then Queue.replaced() end
          effect = err and 'none' or 'completed'
          if err then complete(err); return end
          if not live() then lost(); return end
          if current.backend.on_disconnect then disconnect_off = current.backend.on_disconnect(lost) end
          current.backend.list_tabs(guard(function(list_err, value)
            if value then current.tabs = {}; for _, tab in ipairs(value) do current.tabs[tab.id] = tab; tab_identity(tab.id) end end
            complete(list_err, status())
          end))
        end)
        return
      end
      if target.browser and target.browser ~= browser then reject('browser replaced'); return end
      if action == 'stop' then
        if stop_invalid then reject('browser target required unless starting'); return end
        if not stop_starting and stop_generation ~= Buff.generation() then reject('browser replaced'); return end
        local function finish(err) sync(); effect = err and 'unknown' or 'completed'; complete(err, status()) end
        if stopped then finish(stop_error) else Buff._stop(finish) end
        return
      end
      if not current or current.backend.dead then reject('browser is stopped'); return end
      if target.browser and target.browser ~= browser then reject('browser replaced'); return end
      local id = target.tab and tabs[target.tab]
      if target.tab and not id then reject('tab expired or unknown'); return end
      local backend = setmetatable({}, { __index = function(_, key)
        local value = current.backend[key]
        if type(value) ~= 'function' then return value end
        return function(...)
          local args = { ... }
          local callback = args[#args]
          if type(callback) == 'function' and key ~= 'subscribe' then args[#args] = guard(callback) end
          return value(unpack(args))
        end
      end })
      if action == 'evaluate' or action == 'navigate' or action == 'close_tab' or action == 'new_tab'
        or action == 'set_control' or action == 'activate' or action == 'follow' then
        current.cache_revision = (current.cache_revision or 0) + 1
        effect = 'dispatched'
      end
      local function changed(err, value, detail)
        if not err then effect = 'completed' end
        complete(err, value, detail)
      end
      if action == 'new_tab' then
        backend.new_tab(request.url, function(err, value, detail)
          if err then complete(err, nil, detail); return end
          current.tabs[value.id] = value
          changed(nil, { tab = tab_identity(value.id) })
        end)
      elseif action == 'navigate' or action == 'close_tab' then
        if not id then reject('tab required'); return end
        local function finished(err, _, detail)
          if err then complete(err, nil, detail); return end
          backend.list_tabs(function(list_err, value)
            if value then current.tabs = {}; for _, tab in ipairs(value) do current.tabs[tab.id] = tab end end
            effect = 'completed'; complete(list_err, { tab = target.tab })
          end)
        end
        if action == 'navigate' then backend.navigate(id, request.url, finished) else backend.close_tab(id, finished) end
      elseif action == 'snapshot' then
        if not id then reject('tab required'); return end
        backend.snapshot(id, function(err, value, detail) complete(err, value and snapshot(id, value), detail) end)
      elseif action == 'evaluate' then
        if not id or type(request.source) ~= 'string' then reject('tab and source required'); return end
        backend.evaluate(id, request.source, function(err, value, detail) changed(err, { result = value }, detail) end)
      elseif action == 'set_control' or action == 'activate' or action == 'follow' then
        if not id or not target.node or not target.document then reject('tab, document and node required'); return end
        backend.snapshot(id, function(err, value)
          if err then complete(err); return end
          local fresh = snapshot(id, value)
          if fresh.document ~= target.document then reject('document replaced'); return end
          local row
          for _, item in ipairs(fresh.rows) do if item.node == target.node then row = item end end
          if not row then reject('node expired or unknown'); return end
          if action == 'set_control' then
            if request.kind ~= row.kind or not row.editable then reject('unsupported control'); return end
            backend.set_control(id, target.node, request.kind, request.value, changed)
          elseif action == 'follow' then
            if not row.url then reject('node has no URL'); return end
            backend.navigate(id, row.url, changed)
          else backend.activate(id, target.node, changed) end
        end)
      elseif action == 'observe' then
        if not id then reject('tab required'); return end
        local count = 0
        for _ in pairs(observations) do count = count + 1 end
        if count >= 128 then reject('observation limit reached'); return end
        local identity = Queue.identity()
        local item = { owner = client, tab = id, kind = request.kind, events = {}, dropped = 0, sequence = 0, bytes = 0 }
        observations[identity] = item
        local registered = false
        backend.subscribe(id, request.kind, function(value)
          if observations[identity] ~= item or not live() then return end
          item.sequence = item.sequence + 1
          local size = #vim.json.encode(value)
          if size > 262144 then item.dropped = item.dropped + 1; return end
          item.events[#item.events + 1] = { sequence = item.sequence, value = Queue.copy(value) }
          item.bytes = item.bytes + size
          while #item.events > 2000 or item.bytes > 1048576 do
            local removed = table.remove(item.events, 1)
            item.bytes = item.bytes - #vim.json.encode(removed.value)
            item.dropped = item.dropped + 1
          end
        end, function(err, unsubscribe)
          if registered then return end
          registered = true
          if err or released or observations[identity] ~= item or not live() then
            if unsubscribe then unsubscribe() end
            dispose(identity)
            if not live() then lost(); return end
            complete(err or 'observation disposed')
            return
          end
          item.unsubscribe = unsubscribe
          complete(nil, { observation = identity })
        end)
      elseif action == 'unobserve' then
        local item = observations[request.observation]
        if not item or item.owner ~= client then reject('observation expired or unknown'); return end
        dispose(request.observation)
        complete()
      elseif action == 'view' or action == 'refresh_view' or action == 'discard_view' then
        local state
        for candidate, identity in pairs(views) do if identity == target.view then state = candidate end end
        if action == 'view' and (request.command == nil or request.command == 'open') then
          if request.kind ~= 'tabs' and not id then reject('tab required'); return end
          local buf = current:open(request.kind == 'tabs' and 'browser://tabs' or 'browser://' .. id .. '/' .. request.kind, false, true)
          state = current.buffers[buf]
          views[state] = views[state] or Queue.identity()
          vim.api.nvim_win_set_buf(0, buf)
        elseif not state then reject('view expired or unknown'); return
        elseif action == 'refresh_view' or action == 'discard_view' then
          if action == 'refresh_view' and vim.bo[state.buf].modified then reject('view has unsaved edits'); return end
          current:refresh_view(state, action == 'discard_view', guard(function(err) complete(err, { view = target.view, bufnr = state.buf }) end))
          return
        else
          if request.command ~= 'help' and request.command ~= 'next' and request.command ~= 'previous' then reject('unsupported view command'); return end
          vim.api.nvim_win_set_buf(0, state.buf)
          current:action(request.command, state.buf)
        end
        current:reconcile(guard(function() complete(nil, { view = views[state], bufnr = state.buf }) end))
      elseif action == 'export' then
        local lines = {}
        if request.observation then
          local item = observations[request.observation]
          if not item or item.owner ~= client then reject('observation expired or unknown'); return end
          for _, event in ipairs(item.events) do lines[#lines + 1] = vim.json.encode(event.value) end
        else
          local state
          for candidate, identity in pairs(views) do if identity == target.view then state = candidate end end
          if not state or (state.view ~= 'console' and state.view ~= 'network') then reject('log view required'); return end
          lines = vim.api.nvim_buf_get_lines(state.buf, 0, -1, false)
        end
        local fd, err = vim.uv.fs_open(request.path, 'wx', 384)
        if not fd then reject(err); return end
        local data = table.concat(lines, '\n') .. '\n'
        local bytes, failure = vim.uv.fs_write(fd, data, 0)
        vim.uv.fs_close(fd)
        effect = bytes == #data and 'completed' or 'partial'
        complete(failure or (bytes ~= #data and 'incomplete export' or nil), { path = request.path, bytes = bytes or 0 })
      else reject('unsupported action: ' .. action) end
    end, callback)
    owned[operation.id] = true
    for id in pairs(owned) do if not Queue.operation(id) then owned[id] = nil end end
    return operation
  end
  return client
end

return M
