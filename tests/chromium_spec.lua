vim.opt.runtimepath:append(vim.fn.getcwd())
local Adapter = require("buff.backends.cdp")
local count, backend = 0, nil
local function check(condition, message)
  count = count + 1
  if tonumber(vim.env.BUFF_COUNTERFACTUAL) == count then condition = not condition end
  assert(condition, message)
end
local function call(fn, ...)
  local args, done, err, result = { ... }, false, nil, nil
  args[#args + 1] = function(e, r) err, result, done = e, r, true end
  fn(unpack(args))
  assert(vim.wait(20000, function() return done end, 5), "adapter callback deadline")
  return err, result
end
local function must(fn, ...)
  local err, result = call(fn, ...)
  assert(not err, err)
  return result
end
local function run()
  local err
  err, backend = call(Adapter.start, { executable = vim.env.BUFF_CHROME, timeout = 10000, headless = true })
  if err then
    if vim.env.BUFF_REQUIRE_CHROME == "1" then error(err) end
    print("SKIP Chromium: " .. err)
    return
  end
  check(type(backend.generation) == "string" and not backend.dead, "generation and live state")
  local initial = must(backend.list_tabs)
  check(#initial >= 1 and type(initial[1].id) == "string", "initial owned tab")
  local attached = must(backend.new_tab, 'about:blank')
  local attach_ready, attach_error, subscription_ready = false, nil, false
  backend.snapshot(attached.id, function(e) attach_error = e; attach_ready = true end)
  backend.subscribe(attached.id, 'console', function() end, function(e, unsubscribe)
    if unsubscribe then unsubscribe() end
    attach_error = attach_error or e
    subscription_ready = true
  end)
  assert(vim.wait(3000, function() return attach_ready and subscription_ready end, 5), 'concurrent attachment deadline')
  check(not attach_error, 'concurrent snapshot and subscription attach')
  local tab = must(backend.new_tab, "about:blank")
  check(type(tab.id) == "string", "new tab identifier")
  must(backend.evaluate, tab.id, [[document.body.innerHTML = '<h1>Fixture</h1><input aria-label="Name" value="old"><input type="checkbox" aria-label="Enabled"><select aria-label="Choice"><option value="a">Alpha</option><option value="b">Beta</option></select><button onclick="window.clicked = true">Save</button><a href="https://example.com/">Example</a>'; true]])
  local snapshot = must(backend.snapshot, tab.id)
  local rows = {}
  for _, row in ipairs(snapshot.rows) do if not rows[row.name] then rows[row.name] = row end end
  check(type(snapshot.document) == "string" and rows.Fixture.role == "heading" and rows.Fixture.level == 1, "semantic heading")
  check(rows.Name.kind == "text" and rows.Name.value == "old" and rows.Name.editable, "text semantics")
  check(rows.Enabled.kind == "checkbox" and rows.Enabled.checked == false, "checkbox semantics")
  check(rows.Choice.kind == "select" and rows.Example.url == "https://example.com/", "select and link semantics")
  local buffer = require('buff.buffers').new(backend)
  local page = buffer:open('browser://' .. tab.id .. '/page')
  assert(vim.wait(3000, function() return #vim.api.nvim_buf_get_lines(page, 0, -1, false) > 1 end, 5), 'page buffer render deadline')
  local state = buffer.buffers[page]
  check(not state.error and #state.records > 0, 'real adapter renders page buffer')
  local rendered = vim.api.nvim_buf_get_lines(page, 0, -1, false)
  local found_checkbox, found_select = false, false
  for index, line in ipairs(rendered) do
    if line:find('Enabled', 1, true) and line:find('false', 1, true) then
      found_checkbox = true
      local start = assert(line:find('\t', 1, true))
      vim.api.nvim_buf_set_text(page, index - 1, start, index - 1, #line, { 'true' })
    end
    if line:find('Choice', 1, true) and line:find('\t', 1, true) then found_select = true end
  end
  check(found_checkbox and found_select, 'editable native controls rendered')
  vim.api.nvim_buf_call(page, function() vim.cmd('write') end)
  assert(vim.wait(3000, function()
    local queue = require('buff.operations').status()
    return not state.busy and queue.active == nil and queue.queued == 0
  end, 5), 'page write deadline')
  check(not state.error and must(backend.evaluate, tab.id, "document.querySelector('[type=checkbox]').checked") == true, 'real page buffer applies checkbox edit')
  local Buff = require('buff')
  local old_controller = Buff.controller
  Buff.controller = function() return buffer end
  buffer.tabs = { [tab.id] = tab }
  local client = require('buff.api').client()
  local target = { browser = client:inspect().browser }
  for _, item in ipairs(client:inspect({ kind = 'tabs' }).tabs) do
    if item.tab then target.tab = item.tab end
  end
  local function submit(request)
    local result
    client:submit(request, function(value) result = value end)
    assert(vim.wait(20000, function() return result ~= nil end, 5), 'API completion deadline')
    return result
  end
  local captured = submit({ action = 'snapshot', target = target }).value
  local failed = submit({ action = 'evaluate', target = target, sequence = 1,
    source = [[document.querySelector('h1').textContent = 'Changed before throw'; throw new Error('after mutation')]] })
  check(failed.outcome == 'failed' and failed.effect == 'dispatched', 'throw after mutation reports dispatched effect')
  local heading
  for _, row in ipairs(client:inspect({ kind = 'snapshot', target = target }).rows) do if row.role == 'heading' then heading = row.name end end
  check(heading == 'Changed before throw', 'failed evaluation reconciles API snapshot')
  check(table.concat(vim.api.nvim_buf_get_lines(page, 0, -1, false), '\n'):find('Changed before throw', 1, true) ~= nil, 'failed evaluation reconciles human page')
  must(backend.evaluate, tab.id, [[document.querySelector('input').onchange = function() { document.querySelector('h1').textContent = 'Changed event'; this.value = 'overridden'; }; true]])
  local input
  for _, row in ipairs(captured.rows) do if row.name == 'Name' then input = row.node end end
  local control = submit({ action = 'set_control', target = { browser = target.browser, tab = target.tab, document = captured.document, node = input }, kind = 'text', value = 'requested' })
  check(control.outcome == 'failed' and control.effect == 'dispatched', 'control postcondition reports dispatched effect')
  local changed_heading, changed_value
  for _, row in ipairs(client:inspect({ kind = 'snapshot', target = target }).rows) do
    if row.role == 'heading' then changed_heading = row.name end
    if row.name == 'Name' then changed_value = row.value end
  end
  check(changed_heading == 'Changed event' and changed_value == 'overridden', 'postcondition failure reconciles changed event state')
  must(backend.evaluate, tab.id, [[document.querySelector('input').onchange = null; true]])
  client:release()
  Buff.controller = old_controller
  buffer:stop()
  vim.api.nvim_buf_delete(page, { force = true })
  must(backend.set_control, tab.id, rows.Name.identity, "text", "new")
  check(must(backend.evaluate, tab.id, "document.querySelector('input').value") == "new", "set text")
  must(backend.set_control, tab.id, rows.Enabled.identity, "checkbox", true)
  check(must(backend.evaluate, tab.id, "document.querySelector('[type=checkbox]').checked") == true, "set checkbox")
  must(backend.set_control, tab.id, rows.Choice.identity, "select", "b")
  check(must(backend.evaluate, tab.id, "document.querySelector('select').value") == "b", "set select")
  local invalid_select = call(backend.set_control, tab.id, rows.Choice.identity, 'select', 'absent')
  check(invalid_select and invalid_select:find('unsupported select value', 1, true), 'invalid native option rejected')
  must(backend.activate, tab.id, rows.Save.identity)
  check(must(backend.evaluate, tab.id, "window.clicked") == true, "activate button")
  local foreign = must(backend.new_tab, "about:blank")
  local foreign_err = call(backend.activate, foreign.id, rows.Save.identity)
  check(foreign_err and foreign_err:find("stale", 1, true), "cross tab identity rejection")
  local console = {}
  local unsubscribe = must(backend.subscribe, tab.id, "console", function(event) console[#console + 1] = event end)
  must(backend.evaluate, tab.id, "console.log('buff-event'); true")
  assert(vim.wait(3000, function() return #console > 0 end, 5), "console event deadline")
  check(console[1].method == "Runtime.consoleAPICalled" and console[1].params.args[1].value == "buff-event", "console event payload")
  unsubscribe()
  local before = #console
  must(backend.evaluate, tab.id, "console.log('ignored'); true")
  vim.wait(50, function() return false end, 5)
  check(#console == before, "console unsubscribe")
  local network = {}
  local off_network = must(backend.subscribe, tab.id, "network", function(event) network[#network + 1] = event end)
  must(backend.navigate, tab.id, "data:text/html,<h1>Replacement</h1>")
  assert(vim.wait(3000, function() return #network > 0 end, 5), "network event deadline")
  check(type(network[1].method) == "string" and network[1].method:match('^Network%.'), "network event payload")
  off_network()
  local stale_err = call(backend.activate, tab.id, rows.Save.identity)
  check(stale_err and stale_err:find("stale", 1, true), "navigation rejects identity")
  local replacement
  assert(vim.wait(3000, function()
    local e, s = call(backend.snapshot, tab.id)
    if e then return false end
    for _, row in ipairs(s.rows) do if row.name == "Replacement" then replacement = s; return true end end
    return false
  end, 25), "replacement document deadline")
  check(replacement.document ~= snapshot.document, "document token changes")
  local eval_err = call(backend.evaluate, tab.id, "throw new Error('fixture-error')")
  check(eval_err and eval_err:find("fixture-error", 1, true), "evaluation errors")
  must(backend.close_tab, foreign.id)
  local found = true
  assert(vim.wait(3000, function()
    found = false
    for _, target in ipairs(must(backend.list_tabs)) do if target.id == foreign.id then found = true end end
    return not found
  end, 10), "target close deadline")
  check(not found, "close tab")
  local fixture = vim.fn.tempname() .. '.html'
  vim.fn.writefile({ '<!doctype html><title>Initial fixture</title><h1>Local file</h1><script>window.addEventListener("load", () => { document.title = "Loaded fixture title" })</script>' }, fixture)
  local local_url = 'file://' .. fixture
  local controller = require('buff.buffers').new(backend)
  local tab_buffer = controller:open('browser://tabs')
  local tab_state = controller.buffers[tab_buffer]
  assert(vim.wait(3000, function() return next(tab_state.records) ~= nil and not tab_state.reading end, 5), 'tab buffer initial render deadline')
  local row
  for _, mark in ipairs(vim.api.nvim_buf_get_extmarks(tab_buffer, tab_state.render_ns_identity, 0, -1, {})) do
    if tab_state.records[mark[1]].identity == tab.id then row = mark[2] end
  end
  assert(row, 'navigation row exists')
  local old = vim.api.nvim_buf_get_lines(tab_buffer, row, row + 1, false)[1]
  vim.api.nvim_buf_set_text(tab_buffer, row, 0, row, #old, { local_url })
  vim.api.nvim_buf_call(tab_buffer, function() vim.cmd('write') end)
  local title_arrived = vim.wait(5000, function()
    for _, record in pairs(tab_state.records) do
      if record.identity == tab.id and record.row.url == local_url and record.row.title == 'Loaded fixture title' then return true end
    end
    return false
  end, 5)
  assert(title_arrived, 'local navigation load title deadline: ' .. vim.inspect({ actual = must(backend.evaluate, tab.id, 'document.title'), tabs = must(backend.list_tabs), error = tab_state.error, busy = tab_state.busy, blocked = tab_state.blocked, records = tab_state.records }))
  check(must(backend.evaluate, tab.id, 'location.href') == local_url, 'tab buffer navigates actual local file')
  local rendered_title
  for _, record in pairs(tab_state.records) do if record.identity == tab.id then rendered_title = record.row.title end end
  check(rendered_title == 'Loaded fixture title' and not tab_state.stale, 'load handler title reaches reconciled tab buffer')
  local same_document = must(backend.navigate, tab.id, local_url .. '#fragment')
  check(same_document.loaderId == nil and must(backend.evaluate, tab.id, 'location.hash') == '#fragment', 'real same document navigation has no loader')
  must(backend.evaluate, tab.id, 'document.title = "Post-load fixture title"; true')
  local refresh
  vim.api.nvim_buf_call(tab_buffer, function() refresh = vim.fn.maparg('gr', 'n', false, true).callback end)
  refresh()
  assert(vim.wait(3000, function()
    local queue = require('buff.operations').status()
    return not tab_state.reading and queue.active == nil and queue.queued == 0
  end, 5), 'manual title refresh deadline')
  local refreshed_title
  for _, record in pairs(tab_state.records) do if record.identity == tab.id then refreshed_title = record.row.title end end
  check(refreshed_title == 'Post-load fixture title', 'manual gr refresh reads post-load JavaScript title')
  controller:stop()
  vim.api.nvim_buf_delete(tab_buffer, { force = true })
  vim.fn.delete(fixture)
  local generation = backend.generation
  must(backend.stop)
  check(backend.dead, "stopped state")
  local closed_err = call(backend.list_tabs)
  check(closed_err == "browser is closed", "stopped backend rejection")
  backend = must(Adapter.start, { executable = vim.env.BUFF_CHROME, timeout = 10000, headless = true })
  check(backend.generation ~= generation, "unique start generation")
  local next_tab = must(backend.new_tab, "about:blank")
  local old_err = call(backend.activate, next_tab.id, rows.Save.identity)
  check(old_err and old_err:find("stale", 1, true), "cross generation identity rejection")
  must(backend.stop)
end
local function cleanup()
  if backend and not backend.dead then backend.stop(function() end) end
end
if type(describe) == "function" then
  describe("Chromium adapter", function()
    after_each(cleanup)
    it("controls an isolated real browser through the debugging pipe", run)
  end)
else
  local ok, err = xpcall(run, debug.traceback)
  cleanup()
  if not ok then io.stderr:write(err .. "\n"); vim.cmd("cquit 1") end
  print("chromium assertions: " .. count)
  vim.cmd("qa!")
end
