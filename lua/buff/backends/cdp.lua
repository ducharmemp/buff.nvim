local M = {}
local Transport = require("buff.transport")
local serial = 0

local function reply(callback, err, result)
  vim.schedule(function() callback(err, result) end)
end

function M.start(opts, callback)
  opts = opts or {}
  local transport, start_err, failed_transport = Transport.start(opts)
  if not transport then
    if not failed_transport then reply(callback, start_err); return end
    local resource = {}
    function resource.stop(done) failed_transport:stop(done) end
    resource.stop(function(cleanup_err) callback(cleanup_err or start_err, nil, cleanup_err and resource or nil) end)
    return resource
  end
  serial = serial + 1
  local backend = { generation = tostring(vim.uv.hrtime()) .. ":" .. serial, dead = false }
  local tabs, subscriptions, attaching = {}, {}, {}
  local watchers, known_pages, disconnects = {}, {}, {}
  function backend:is_dead() return backend.dead or transport.dead end
  function backend:on_disconnect(callback)
    local key = {}
    disconnects[key] = callback
    if backend:is_dead() then callback('browser disconnected') end
    return function() disconnects[key] = nil end
  end
  local discovery = { state = "disabled", callbacks = {} }
  local function request(method, params, session, cb, effect)
    transport:request(method, params, session, cb, effect)
  end
  local function notify(kind, id, tab)
    for _, watcher in pairs(watchers) do
      if not watcher.removed then watcher.callback({ kind = kind, id = id, tab = tab }) end
    end
  end
  local function stop_watching()
    local old = watchers
    watchers = {}
    for _, watcher in pairs(old) do watcher.removed = true end
  end
  local function unresolved(navigation, reason)
    local detail = { code = 'navigation_unresolved', outcome = 'unknown', message = reason }
    require('buff.operations').uncertain(detail)
    navigation.finish(reason .. ' (unknown outcome)', nil, detail)
  end
  local function fail_navigations(reason)
    for _, tab in pairs(tabs) do
      if tab.navigation then unresolved(tab.navigation, reason) end
    end
  end
  transport.on_close = function(reason)
    if backend.dead then return end
    backend.dead = true
    fail_navigations(reason or "browser disconnected")
    local callbacks = disconnects
    disconnects = {}
    for _, callback in pairs(callbacks) do callback(reason or 'browser disconnected') end
    subscriptions = {}
    notify("disconnected")
    stop_watching()
  end
  local function invalidate(tab)
    tab.epoch = tab.epoch + 1
    tab.identities = {}
    tab.node_identities = {}
  end
  local function target_tab(info)
    return { id = info.targetId, url = info.url, title = info.title }
  end
  transport:on(function(method, params, session)
    for id, tab in pairs(tabs) do
      if tab.session == session then
        if method == "DOM.documentUpdated" or (method == "Page.frameNavigated" and not params.frame.parentId) then invalidate(tab) end
        local navigation = tab.navigation
        if navigation then
          if method == "Page.frameNavigated" and not params.frame.parentId then
            navigation.loader = params.frame.loaderId
            navigation.frame = params.frame.id
          elseif method == "Page.loadEventFired" and navigation.loader then
            navigation.loaded[navigation.loader] = navigation.frame
            navigation.complete()
          end
        end
        for _, sub in pairs(subscriptions) do
          if sub.id == id and ((sub.kind == "console" and method == "Runtime.consoleAPICalled")
            or (sub.kind == "network" and method:match("^Network%."))) then sub.callback({ method = method, params = params }) end
        end
      end
      if (method == "Target.detachedFromTarget" and params.sessionId == tab.session)
        or (method == "Target.targetDestroyed" and params.targetId == id) then
        if tab.navigation then unresolved(tab.navigation, 'navigation target disconnected') end
        invalidate(tab)
        tabs[id] = nil
      end
    end
    if method == "Target.targetCreated" then
      local info = params.targetInfo or {}
      if info.type == "page" then
        known_pages[info.targetId] = target_tab(info)
        notify("created", info.targetId, known_pages[info.targetId])
      end
    elseif method == "Target.targetInfoChanged" then
      local info = params.targetInfo or {}
      if known_pages[info.targetId] and info.type == "page" then
        known_pages[info.targetId] = target_tab(info)
        notify("changed", info.targetId, known_pages[info.targetId])
      end
    elseif method == "Target.targetDestroyed" then
      local id = params.targetId
      if known_pages[id] then
        local tab = known_pages[id]
        known_pages[id] = nil
        notify("destroyed", id, tab)
      end
    end
  end)
  local function attach(id, cb)
    if backend.dead or transport.dead then reply(cb, "browser is closed"); return end
    if tabs[id] then reply(cb, nil, tabs[id]); return end
    if attaching[id] then attaching[id][#attaching[id] + 1] = cb; return end
    attaching[id] = { cb }
    local function finish(err, tab)
      local callbacks = attaching[id] or {}
      attaching[id] = nil
      if not err then tabs[id] = tab end
      for _, done in ipairs(callbacks) do done(err, tab) end
    end
    request("Target.attachToTarget", { targetId = id, flatten = true }, nil, function(err, result)
      if err then finish(err); return end
      local tab = { session = result.sessionId, epoch = 0, identities = {}, node_identities = {} }
      local methods = { "Page.enable", "DOM.enable", "Runtime.enable" }
      local function enable(index)
        if not methods[index] then finish(nil, tab); return end
        request(methods[index], {}, tab.session, function(enable_err)
          if enable_err then finish(enable_err) else enable(index + 1) end
        end)
      end
      enable(1)
    end)
  end

  function backend:list_tabs(cb)
    request("Target.getTargets", {}, nil, function(err, result, detail)
      if err then cb(err, nil, detail); return end
      local result_tabs = {}
      for _, target in ipairs(result.targetInfos) do
        if target.type == "page" then result_tabs[#result_tabs + 1] = target_tab(target) end
      end
      table.sort(result_tabs, function(a, b) return a.id < b.id end)
      cb(nil, result_tabs)
    end)
  end

  function backend:watch_tabs(on_change, cb)
    if type(on_change) ~= "function" then reply(cb, "watch callback must be a function"); return end
    if backend.dead or transport.dead then reply(cb, "browser is closed"); return end
    local key, watcher = {}, { callback = on_change }
    watchers[key] = watcher
    local function complete(err)
      if err then watchers[key] = nil; watcher.removed = true; cb(err); return end
      if backend.dead or transport.dead or watcher.removed then cb("browser is closed"); return end
      local done = false
      cb(nil, function()
        if done then return end
        done = true
        watcher.removed = true
        watchers[key] = nil
      end)
    end
    if discovery.state == "enabled" then reply(complete, nil); return end
    discovery.callbacks[#discovery.callbacks + 1] = complete
    if discovery.state == "enabling" then return end
    discovery.state = "enabling"
    request("Target.setDiscoverTargets", { discover = true }, nil, function(err)
      local callbacks = discovery.callbacks
      discovery.callbacks = {}
      if err then discovery.state = "disabled" else discovery.state = "enabled" end
      for _, done in ipairs(callbacks) do done(err) end
    end)
  end

  function backend:new_tab(url, cb)
    request("Target.createTarget", { url = url or "about:blank" }, nil, function(err, result, detail)
      if err then cb(err, nil, detail); return end
      cb(nil, { id = result.targetId, url = url or "about:blank", title = "" })
    end, true)
  end

  function backend:navigate(id, url, cb)
    attach(id, function(err, tab)
      if err then cb(err); return end
      if tab.navigation then cb("navigation already in progress"); return end
      invalidate(tab)
      local navigation = { loaded = {} }
      local timer = vim.uv.new_timer()
      local done = false
      function navigation.finish(nav_err, result, detail)
        if done then return end
        done = true
        tab.navigation = nil
        timer:stop()
        timer:close()
        cb(nav_err, result, detail)
      end
      function navigation.complete()
        local result = navigation.result
        if result and (not result.loaderId or navigation.loaded[result.loaderId] == result.frameId) then
          navigation.finish(nil, result)
        end
      end
      tab.navigation = navigation
      timer:start(opts.timeout or 5000, 0, vim.schedule_wrap(function()
        if done or backend:is_dead() then return end
        local detail = { code = 'navigation_deadline', outcome = 'unknown', message = 'CDP navigation load deadline exceeded' }
        require('buff.operations').uncertain(detail)
        navigation.finish(detail.message .. ' (unknown outcome)', nil, detail)
      end))
      request("Page.navigate", { url = url }, tab.session, function(nav_err, result, detail)
        if done then return end
        if nav_err then navigation.finish(nav_err, nil, detail)
        elseif result.errorText then navigation.finish(result.errorText)
        elseif result.isDownload then navigation.finish("navigation became a download; page load not observed")
        else navigation.result = result; navigation.complete() end
      end, true)
    end)
  end

  function backend:close_tab(id, cb)
    request("Target.closeTarget", { targetId = id }, nil, function(err, result, detail)
      if err then cb(err, nil, detail); return end
      if not result.success then cb("target did not close"); return end
      local deadline = vim.uv.hrtime() + (opts.timeout or 5000) * 1000000
      local function confirm()
        if backend:is_dead() then return end
        backend:list_tabs(function(list_err, value, list_detail)
          if backend:is_dead() then return end
          if list_err then
            local failure = list_detail or { code = 'close_unresolved', outcome = 'unknown', message = tostring(list_err) }
            failure.outcome = 'unknown'
            require('buff.operations').uncertain(failure)
            cb(list_err, nil, failure)
            return
          end
          for _, item in ipairs(value) do
            if item.id == id then
              if vim.uv.hrtime() < deadline then vim.defer_fn(confirm, 10); return end
              local failure = { code = 'close_deadline', outcome = 'unknown', message = 'target close deadline exceeded' }
              require('buff.operations').uncertain(failure)
              cb(failure.message, nil, failure)
              return
            end
          end
          if tabs[id] then invalidate(tabs[id]); tabs[id] = nil end
          cb(nil, true)
        end)
      end
      confirm()
    end, true)
  end

  function backend:snapshot(id, cb)
    attach(id, function(err, tab)
      if err then cb(err); return end
      local epoch = tab.epoch
      request("Accessibility.getFullAXTree", {}, tab.session, function(tree_err, tree)
        if tree_err then cb(tree_err); return end
        if epoch ~= tab.epoch then cb("document changed during snapshot"); return end
        local document = backend.generation .. ":" .. id .. ":" .. epoch
        local rows = {}
        for _, node in ipairs(tree.nodes) do
          local role = node.role and node.role.value
          if not node.ignored and node.backendDOMNodeId and role ~= "generic" and role ~= "none" and role ~= "InlineTextBox" then
            tab.node_identities = tab.node_identities or {}
            local identity = tab.node_identities[node.backendDOMNodeId]
            if not identity then identity = {}; tab.node_identities[node.backendDOMNodeId] = identity end
            tab.identities[identity] = { node = node.backendDOMNodeId, epoch = epoch }
            local row = { identity = identity, role = role, name = node.name and node.name.value or "", value = node.value and node.value.value }
            for _, property in ipairs(node.properties or {}) do
              if property.name == "checked" then row.checked = property.value.value == "true" or property.value.value == true
              elseif property.name == "level" then row.level = property.value.value
              elseif property.name == "url" then row.url = property.value.value
              elseif property.name == "editable" then row.editable = property.value.value == true
              elseif property.name == "disabled" then row.disabled = property.value.value == true
              elseif property.name == "readonly" then row.readonly = property.value.value == true end
            end
            if role == "checkbox" then row.kind = "checkbox"; row.editable = not row.disabled and not row.readonly
            elseif role == "combobox" then row.kind = "select"; row.editable = not row.disabled and not row.readonly
            elseif role == "textbox" or role == "searchbox" then row.kind = "text"; row.editable = not row.disabled and not row.readonly end
            if node.properties then
              for _, property in ipairs(node.properties) do
                if property.name == "protected" and property.value.value == true then row.editable = false; row.value = nil end
              end
            end
            rows[#rows + 1] = row
          end
        end
        cb(nil, { document = document, rows = rows })
      end)
    end)
  end

  local function call_node(id, identity, declaration, args, cb)
    attach(id, function(err, tab)
      if err then cb(err); return end
      local node = tab.identities[identity]
      if not node or node.epoch ~= tab.epoch then cb("stale node identity"); return end
      request("DOM.resolveNode", { backendNodeId = node.node }, tab.session, function(resolve_err, result)
        if resolve_err then cb(resolve_err); return end
        request("Runtime.callFunctionOn", { objectId = result.object.objectId, functionDeclaration = declaration,
          arguments = args, returnByValue = true }, tab.session, function(call_err, output, detail)
          request("Runtime.releaseObject", { objectId = result.object.objectId }, tab.session, function() end)
          if call_err then cb(call_err, nil, detail)
          elseif output.exceptionDetails then
            local message = "node action failed: " .. (output.exceptionDetails.exception and output.exceptionDetails.exception.description or output.exceptionDetails.text)
            cb(message, nil, { code = 'javascript_exception', message = message, outcome = 'failed', effect = 'dispatched' })
          else cb(nil, output.result.value) end
        end, true)
      end)
    end)
  end

  function backend:set_control(id, node, kind, value, cb)
    call_node(id, node, [[function(kind, value) {
      if (!this.isConnected) throw new Error('stale node identity');
      if (kind === 'checkbox') {
        if (this.tagName !== 'INPUT' || this.type !== 'checkbox' || this.disabled || typeof value !== 'boolean') throw new Error('unsupported checkbox');
        if (this.checked !== value) this.click();
        if (this.checked !== value) throw new Error('checkbox state did not change');
      } else if (kind === 'text' || kind === 'select') {
        if (this.disabled || this.readOnly || this.type === 'password') throw new Error('control cannot be edited');
        if (kind === 'select' && (this.tagName !== 'SELECT' || this.multiple || !Array.from(this.options).some(option => option.value === String(value)))) throw new Error('unsupported select value');
        if (kind === 'text' && !(this.tagName === 'TEXTAREA' || (this.tagName === 'INPUT' && ['text','search','email','url','tel'].includes(this.type)))) throw new Error('unsupported text control');
        let proto = this; let descriptor;
        while (proto && !descriptor) { descriptor = Object.getOwnPropertyDescriptor(proto, 'value'); proto = Object.getPrototypeOf(proto); }
        if (!descriptor || !descriptor.set) throw new Error('invalid value control');
        descriptor.set.call(this, String(value));
        this.dispatchEvent(new Event('input', {bubbles:true}));
        this.dispatchEvent(new Event('change', {bubbles:true}));
        if (this.value !== String(value)) throw new Error('control value did not change');
      } else throw new Error('unsupported control kind');
      return true;
    }]], { { value = kind }, { value = value } }, cb)
  end

  function backend:activate(id, node, cb)
    call_node(id, node, [[function() {
      if (!this.isConnected) throw new Error('stale node identity');
      this.click(); return true;
    }]], {}, cb)
  end

  function backend:evaluate(id, expression, cb)
    attach(id, function(err, tab)
      if err then cb(err); return end
      request("Runtime.evaluate", { expression = expression, returnByValue = true, awaitPromise = true }, tab.session, function(eval_err, result, detail)
        if eval_err then cb(eval_err, nil, detail)
        elseif result.exceptionDetails then
          local message = "evaluation failed: " .. (result.exceptionDetails.exception and result.exceptionDetails.exception.description or result.exceptionDetails.text)
          cb(message, nil, { code = 'javascript_exception', message = message, outcome = 'failed', effect = 'dispatched' })
        else cb(nil, result.result.value) end
      end, true)
    end)
  end

  function backend:subscribe(id, kind, on_event, cb)
    if kind ~= "console" and kind ~= "network" then reply(cb, "unsupported event kind"); return end
    attach(id, function(err, tab)
      if err then cb(err); return end
      local function subscribe()
        if backend:is_dead() then cb('browser is closed'); return end
        local key = {}
        subscriptions[key] = { id = id, kind = kind, callback = on_event }
        cb(nil, function() subscriptions[key] = nil end)
      end
      if kind == "network" then
        request("Network.enable", {}, tab.session, function(enable_err) if enable_err then cb(enable_err) else subscribe() end end)
      else subscribe() end
    end)
  end

  function backend:stop(cb)
    self.dead = true
    fail_navigations("browser stopped")
    stop_watching()
    subscriptions = {}
    transport:stop(cb)
  end

  for _, name in ipairs({ "is_dead", "on_disconnect", "list_tabs", "watch_tabs", "new_tab", "navigate", "close_tab", "snapshot", "set_control", "activate", "evaluate", "subscribe", "stop" }) do
    local method = backend[name]
    backend[name] = function(first, ...)
      if first == backend then return method(backend, ...) end
      return method(backend, first, ...)
    end
  end

  local startup_done, startup_cancelled = false, false
  local resource = {}
  local function complete(err, value, cleanup)
    if startup_done then return end
    startup_done = true
    callback(err, value, cleanup)
  end
  function resource.stop(done)
    startup_cancelled = true
    backend:stop(function(err)
      complete(err or 'Chrome startup stopped', nil, err and resource or nil)
      if done then done(err) end
    end)
  end
  request("Browser.getVersion", {}, nil, function(err)
    if startup_cancelled or startup_done then return end
    if err or backend:is_dead() then
      backend:stop(function(cleanup_err)
        complete(cleanup_err or err or 'browser disconnected during startup', nil, cleanup_err and resource or nil)
      end)
    else complete(nil, backend) end
  end)
  return resource
end

return M
