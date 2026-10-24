package.path = './lua/?.lua;./lua/?/init.lua;' .. package.path
local buffers = require('buff.buffers')

local function drain()
  vim.wait(30, function() return false end, 1)
end

local function text(buf)
  return vim.api.nvim_buf_get_lines(buf, 0, -1, false)
end

local function edit_value(buf, value)
  local line = text(buf)[1]
  local start = assert(line:find('\t', 1, true))
  vim.api.nvim_buf_set_text(buf, 0, start, 0, #line, { value })
end

describe('human browser buffers', function()
  local backend, controller, calls, original_notify, original_confirm
  local function write(buf)
    vim.api.nvim_buf_call(buf, function() vim.cmd('write') end)
    drain()
  end
  local function open(uri)
    local buf = controller:open(uri)
    vim.api.nvim_set_current_buf(buf)
    drain()
    return buf
  end

  before_each(function()
    calls = {}
    backend = { generation = 1, dead = false }
    backend.tabs = { { id = 'tab', url = 'https://example.test', title = 'Example' } }
    backend.page = { document = 'doc', rows = {
      { identity = 'input', role = 'textbox', name = 'Name', value = 'before', kind = 'text', editable = true },
      { identity = 'link', role = 'link', name = 'Next', url = 'https://next.test' },
    } }
    for _, method in ipairs({ 'navigate', 'close_tab', 'new_tab', 'set_control', 'activate', 'evaluate' }) do
      backend[method] = function(...)
        local args = { ... }
        local cb = table.remove(args)
        calls[#calls + 1] = { method = method, args = args }
        cb(nil, method == 'evaluate' and 'result' or {})
      end
    end
    backend.list_tabs = function(cb) cb(nil, vim.deepcopy(backend.tabs)) end
    backend.snapshot = function(_, cb) cb(nil, vim.deepcopy(backend.page)) end
    backend.subscribe = function(_, _, event, cb)
      backend.event = event
      cb(nil, function() backend.unsubscribed = true end)
    end
    original_notify, original_confirm = vim.notify, vim.fn.confirm
    vim.notify = function() end
    vim.fn.confirm = function() return 1 end
    controller = buffers.new(backend)
  end)

  after_each(function()
    controller:stop()
    for buf in pairs(controller.buffers) do
      if vim.api.nvim_buf_is_valid(buf) then
        vim.api.nvim_buf_delete(buf, { force = true })
      end
    end
    vim.notify, vim.fn.confirm = original_notify, original_confirm
  end)

  it('renders tabs and dispatches a validated URL change', function()
    local buf = open('browser://tabs')
    assert.equals('acwrite', vim.bo[buf].buftype)
    assert.equals('https://example.test', text(buf)[1])
    vim.api.nvim_buf_set_text(buf, 0, 0, 0, #text(buf)[1], { 'https://changed.test' })
    write(buf)
    assert.equals('navigate', calls[1].method)
    assert.same({ 'tab', 'https://changed.test' }, calls[1].args)
  end)

  it('validates all URL rows before dispatch', function()
    local buf = open('browser://tabs')
    vim.api.nvim_buf_set_text(buf, 0, 0, 0, #text(buf)[1], { 'embedded whitespace' })
    vim.api.nvim_buf_set_lines(buf, -1, -1, false, { 'https://new.test' })
    write(buf)
    assert.equals(0, #calls)
    assert.matches('whitespace', controller.buffers[buf].error)
    assert.is_true(vim.bo[buf].modified)
  end)

  local assertion = 0
  local function verify(condition)
    assertion = assertion + 1
    if tonumber(vim.env.BUFF_CONTROLLER_COUNTERFACTUAL) == assertion then condition = not condition end
    assert(condition, 'controller assertion ' .. assertion)
  end

  it('normalizes plain URLs and retains empty row identity', function()
    for _, pair in ipairs({
      { 'example.test/path', 'https://example.test/path' }, { 'localhost:8443/x', 'https://localhost:8443/x' },
      { '127.0.0.1:8080/x', 'https://127.0.0.1:8080/x' }, { 'example.test:443', 'https://example.test:443' },
      { 'http://example.test', 'http://example.test' }, { 'about:blank', 'about:blank' },
    }) do
      local buf = open('browser://tabs')
      vim.api.nvim_buf_set_text(buf, 0, 0, 0, #text(buf)[1], { pair[1] })
      write(buf)
      verify(calls[#calls].args[2] == pair[2])
    end
    local buf = open('browser://tabs')
    local before = #calls
    vim.api.nvim_buf_set_text(buf, 0, 0, 0, #text(buf)[1], { '' })
    write(buf)
    verify(#calls == before)
    verify(next(controller.buffers[buf].records) ~= nil)
  end)

  it('queues tab events until subscription and coalesces reads', function()
    controller:stop()
    local event, ready, requests = nil, nil, {}
    backend.watch_tabs = function(on_event, done) event, ready = on_event, done end
    backend.list_tabs = function(done) requests[#requests + 1] = done end
    controller = buffers.new(backend)
    local buf = controller:open('browser://tabs')
    verify(#requests == 0)
    ready(nil, function() backend.watch_stopped = true end)
    drain()
    verify(#requests == 1)
    event({ kind = 'changed', id = 'tab', tab = { id = 'tab', title = 'Later', url = 'https://later.test' } })
    event({ kind = 'created', id = 'other' })
    drain()
    verify(#requests == 1)
    requests[1](nil, backend.tabs)
    drain()
    verify(#requests == 2)
    backend.tabs[1].url = 'https://later.test'
    backend.tabs[1].title = 'Later'
    requests[2](nil, backend.tabs)
    drain()
    verify(text(buf)[1] == 'https://later.test' and not controller.buffers[buf].stale)
    controller:stop()
    verify(backend.watch_stopped == true)
    event({ kind = 'created', id = 'ignored' })
    drain()
    verify(#requests == 2)
  end)

  it('preserves dirty rows and updates metadata across views', function()
    controller:stop()
    local event
    backend.watch_tabs = function(on_event, done) event = on_event; done(nil, function() end) end
    controller = buffers.new(backend)
    local buf = open('browser://tabs')
    local page = open('browser://tab/page')
    local evaluation = open('browser://tab/eval')
    vim.api.nvim_buf_set_text(buf, 0, 0, 0, #text(buf)[1], { 'https://human.test' })
    event({ kind = 'changed', id = 'tab', tab = { id = 'tab', title = 'Newest', url = 'https://external.test' } })
    drain()
    verify(text(buf)[1] == 'https://human.test' and vim.bo[buf].modified)
    verify(controller.buffers[buf].stale == true)
    verify(controller.buffers[page].title == 'Newest' and controller.buffers[evaluation].title == 'Newest')
    local _, record = next(controller.buffers[buf].records)
    verify(record.row.title == 'Newest')
    controller.buffers[buf].blocked = true
    vim.bo[buf].modified = false
    event({ kind = 'created', id = 'other' })
    drain()
    verify(text(buf)[1] == 'https://human.test' and controller.buffers[buf].blocked)
  end)

  it('queues invalidations during writes and reconciliation without retrying operations', function()
    controller:stop()
    local event, navigation, reconciliation
    backend.watch_tabs = function(on_event, done) event = on_event; done(nil, function() end) end
    controller = buffers.new(backend)
    local buf = open('browser://tabs')
    backend.navigate = function(_, _, done) calls[#calls + 1] = 'navigate'; navigation = done end
    vim.api.nvim_buf_set_text(buf, 0, 0, 0, #text(buf)[1], { 'https://written.test' })
    write(buf)
    event({ kind = 'changed', id = 'tab', tab = { id = 'tab', url = 'https://written.test', title = 'Written' } })
    drain()
    verify(controller.buffers[buf].queued == true and #calls == 1)
    backend.list_tabs = function(done) reconciliation = done end
    navigation(nil)
    drain()
    verify(controller.buffers[buf].reconciling == true)
    event({ kind = 'changed', id = 'tab', tab = { id = 'tab', url = 'https://written.test', title = 'Delayed' } })
    drain()
    backend.tabs[1] = { id = 'tab', url = 'https://written.test', title = 'Delayed' }
    reconciliation(nil, backend.tabs)
    drain()
    verify(controller.buffers[buf].reading == true)
    reconciliation(nil, backend.tabs)
    drain()
    verify(not controller.buffers[buf].reading and not controller.buffers[buf].queued and #calls == 1)
  end)

  it('falls back to manual refresh after discovery failure and bounds failed reads', function()
    controller:stop()
    local event, reads = nil, 0
    backend.watch_tabs = function(on_event, done) event = on_event; done('discovery failed') end
    backend.list_tabs = function(done) reads = reads + 1; done('list failed') end
    controller = buffers.new(backend)
    local buf = open('browser://tabs')
    verify(reads == 1 and controller.buffers[buf].stale)
    drain()
    verify(reads == 1)
    backend.list_tabs = function(done) reads = reads + 1; done(nil, backend.tabs) end
    controller:action('refresh', buf)
    drain()
    verify(reads == 2 and text(buf)[1] == 'https://example.test')
    vim.api.nvim_buf_delete(buf, { force = true })
    event({ kind = 'created', id = 'late' })
    drain()
    verify(controller.buffers[buf] == nil and reads == 2)
  end)

  it('installs view maps and removes them on stop', function()
    local buf = open('browser://tabs')
    local maps = {}
    for _, map in ipairs(vim.api.nvim_buf_get_keymap(buf, 'n')) do maps[map.lhs] = map.callback end
    verify(type(maps.ge) == 'function' and type(maps.gp) == 'function' and type(maps.gc) == 'function' and type(maps.gn) == 'function')
    maps.ge()
    verify(vim.api.nvim_buf_get_name(0) == 'browser://tab/eval')
    controller:action('page')
    drain()
    local page = vim.api.nvim_get_current_buf()
    local page_maps = {}
    for _, map in ipairs(vim.api.nvim_buf_get_keymap(page, 'n')) do page_maps[map.lhs] = map.callback end
    verify(type(page_maps[']]']) == 'function' and type(page_maps['[[']) == 'function')
    page_maps[']]']()
    verify(vim.api.nvim_win_get_cursor(0)[1] == 2)
    controller:stop()
    verify(#vim.api.nvim_buf_get_keymap(buf, 'n') == 0 and #vim.api.nvim_buf_get_keymap(page, 'n') == 0)
  end)

  it('traverses tab identities and skips nonactionable page rows in both directions', function()
    backend.tabs[2] = { id = 'other', url = 'about:blank', title = 'Other' }
    local buf = open('browser://tabs')
    local maps = {}
    for _, map in ipairs(vim.api.nvim_buf_get_keymap(buf, 'n')) do maps[map.lhs] = map.callback end
    verify(type(maps[']]']) == 'function' and type(maps['[[']) == 'function')
    maps[']]']()
    verify(vim.api.nvim_win_get_cursor(0)[1] == 2)
    maps[']]']()
    verify(vim.api.nvim_win_get_cursor(0)[1] == 1)
    maps['[[']()
    verify(vim.api.nvim_win_get_cursor(0)[1] == 2)
    backend.page.rows = {
      { identity = 'heading', role = 'heading', name = 'Heading' },
      { identity = 'button', role = 'button', name = 'Go' },
      { identity = 'text', role = 'paragraph', name = 'Text' },
      { identity = 'link', role = 'link', name = 'Next', url = 'https://next.test' },
    }
    open('browser://tab/page')
    controller:action('next')
    verify(vim.api.nvim_win_get_cursor(0)[1] == 2)
    controller:action('next')
    verify(vim.api.nvim_win_get_cursor(0)[1] == 4)
    controller:action('next')
    verify(vim.api.nvim_win_get_cursor(0)[1] == 2)
    controller:action('previous')
    verify(vim.api.nvim_win_get_cursor(0)[1] == 4)
  end)

  it('attaches result presentation and detaches it on wipe and stop without changing source', function()
    local buf = open('browser://tab/eval')
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, { 'window.answer = 42' })
    write(buf)
    local result = controller.buffers[buf].result_buffer
    local state = controller.buffers[result]
    verify(state ~= nil and state.view == 'result' and state.ui ~= nil)
    verify(text(buf)[1] == 'window.answer = 42' and text(result)[1] == 'result')
    verify(not vim.bo[result].modifiable and vim.bo[result].buftype == 'nofile')
    verify(vim.wo.foldmethod == 'expr' and vim.wo.winbar:find('[result]', 1, true) ~= nil)
    local maps = vim.api.nvim_buf_get_keymap(result, 'n')
    verify(#maps == 1 and maps[1].lhs == 'g?')
    vim.api.nvim_buf_delete(result, { force = true })
    verify(state.ui == nil and controller.buffers[result] == nil and controller.buffers[buf].result_buffer == nil)
    vim.api.nvim_set_current_buf(buf)
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, { 'window.answer = 43' })
    write(buf)
    result = controller.buffers[buf].result_buffer
    state = controller.buffers[result]
    controller:stop()
    verify(state.ui == nil and #vim.api.nvim_buf_get_keymap(result, 'n') == 0)
    verify(vim.wo.foldmethod ~= 'expr' and vim.wo.winbar:find('[result]', 1, true) == nil)
  end)

  it('unsubscribes logs that become ready after stop or wipe', function()
    for _, ending in ipairs({ 'stop', 'wipe' }) do
      local ready, unsubscribed
      backend.subscribe = function(_, _, _, done) ready = done end
      local buf = open('browser://late-' .. ending .. '/console')
      if ending == 'stop' then controller:stop() else vim.api.nvim_buf_delete(buf, { force = true }) end
      ready(nil, function() unsubscribed = true end)
      drain()
      verify(unsubscribed == true)
      if ending == 'stop' then controller = buffers.new(backend) end
    end
  end)

  it('creates URL-only rows and confirms tab deletion', function()
    local buf = open('browser://tabs')
    vim.api.nvim_buf_set_lines(buf, 0, 1, false, {})
    write(buf)
    assert.equals('close_tab', calls[1].method)
    assert.same({ 'tab' }, calls[1].args)
    vim.api.nvim_buf_set_lines(buf, -1, -1, false, { 'https://new.test' })
    write(buf)
    assert.equals('new_tab', calls[2].method)
    assert.same({ 'https://new.test' }, calls[2].args)
  end)

  it('does not close tabs after cancellation', function()
    local buf = open('browser://tabs')
    vim.fn.confirm = function() return 2 end
    vim.api.nvim_buf_set_lines(buf, 0, 1, false, {})
    write(buf)
    assert.equals(0, #calls)
    assert.matches('cancelled', controller.buffers[buf].error)
  end)

  it('preserves edits when an initial snapshot arrives late', function()
    local callback
    backend.snapshot = function(_, cb) callback = cb end
    local buf = controller:open('browser://tab/page')
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, { 'human text' })
    callback(nil, backend.page)
    drain()
    assert.equals('human text', text(buf)[1])
    assert.same(backend.page, controller.buffers[buf].pending)
  end)

  it('writes text, checkbox and select values with retained identities', function()
    for _, variant in ipairs({
      { kind = 'text', value = 'before', replacement = '"after"', expected = 'after' },
      { kind = 'checkbox', checked = false, replacement = 'true', expected = true },
      { kind = 'select', value = 'one', replacement = '"two"', expected = 'two' },
    }) do
      backend.page.rows = { vim.tbl_extend('force', { identity = 'control', role = 'input', name = 'Value', editable = true }, variant) }
      local uri = 'browser://' .. variant.kind .. '/page'
      local buf = open(uri)
      edit_value(buf, variant.replacement)
      write(buf)
      assert.equals('set_control', calls[#calls].method)
      assert.same({ variant.kind, 'control', variant.kind, variant.expected }, calls[#calls].args)
    end
  end)

  it('rejects read-only row changes and invalid control values', function()
    local buf = open('browser://tab/page')
    vim.api.nvim_buf_set_text(buf, 1, 0, 1, 4, { 'changed' })
    write(buf)
    assert.equals(0, #calls)
    assert.matches('only text', controller.buffers[buf].error)
    controller:action('refresh', buf)
    drain()
    edit_value(buf, 'unquoted')
    write(buf)
    assert.equals(0, #calls)
    assert.matches('JSON', controller.buffers[buf].error)
  end)

  it('rejects stale documents before sending controls', function()
    local buf = open('browser://tab/page')
    edit_value(buf, '"after"')
    backend.page.document = 'new-document'
    write(buf)
    assert.equals(0, #calls)
    assert.matches('document changed', controller.buffers[buf].error)
    assert.is_true(controller.buffers[buf].blocked)
  end)

  it('rejects lost extmarks and duplicate backend identities', function()
    local buf = open('browser://tab/page')
    vim.api.nvim_buf_clear_namespace(buf, vim.api.nvim_create_namespace('buff.identities'), 0, -1)
    edit_value(buf, '"after"')
    write(buf)
    assert.equals(0, #calls)
    assert.matches('lost row identity', controller.buffers[buf].error)
    backend.page.rows[2].identity = 'input'
    controller:action('refresh', buf)
    drain()
    assert.matches('duplicate identity', controller.buffers[buf].error)
  end)

  it('serializes writes and preserves concurrent human edits', function()
    local pending
    backend.set_control = function(...)
      local args = { ... }
      pending = table.remove(args)
      calls[#calls + 1] = { method = 'set_control', args = args }
    end
    local buf = open('browser://tab/page')
    edit_value(buf, '"after"')
    write(buf)
    write(buf)
    assert.equals(1, #calls)
    assert.matches('in progress', controller.buffers[buf].error)
    edit_value(buf, '"newer"')
    pending(nil, {})
    drain()
    assert.matches('"newer"$', text(buf)[1])
    assert.is_true(vim.bo[buf].modified)
    assert.is_true(controller.buffers[buf].blocked)
  end)

  it('reconciles partial failure without retrying dispatched operations', function()
    backend.page.rows[2] = { identity = 'second', role = 'textbox', name = 'Second', value = 'old', kind = 'text', editable = true }
    backend.set_control = function(...)
      local args = { ... }
      local cb = table.remove(args)
      calls[#calls + 1] = args
      cb(#calls == 2 and 'unknown outcome' or nil, {})
    end
    local buf = open('browser://tab/page')
    edit_value(buf, '"first"')
    local line = text(buf)[2]
    local start = assert(line:find('\t', 1, true))
    vim.api.nvim_buf_set_text(buf, 1, start, 1, #line, { '"second"' })
    write(buf)
    assert.equals(2, #calls)
    assert.is_true(controller.buffers[buf].blocked)
    assert.same(backend.page, controller.buffers[buf].pending)
    write(buf)
    assert.equals(2, #calls)
  end)

  it('dispatches evaluation source once and keeps results separate', function()
    local buf = open('browser://tab/eval')
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, { 'window.answer = 42' })
    write(buf)
    assert.equals('evaluate', calls[1].method)
    assert.same({ 'tab', 'window.answer = 42' }, calls[1].args)
    assert.equals('window.answer = 42', text(buf)[1])
    local result = controller.buffers[buf].result_buffer
    assert.equals('result', text(result)[1])
    assert.is_false(vim.bo[result].modifiable)
    write(buf)
    assert.equals(1, #calls)
    vim.api.nvim_buf_delete(result, { force = true })
  end)

  it('never retries evaluation after an unknown outcome', function()
    backend.evaluate = function(_, _, cb)
      calls[#calls + 1] = 'evaluation'
      cb('connection lost')
    end
    local buf = open('browser://tab/eval')
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, { 'sideEffect()' })
    write(buf)
    write(buf)
    assert.equals(1, #calls)
    assert.matches('already dispatched', controller.buffers[buf].error)
  end)

  it('rejects a tab write after Chrome changes the observed tab list', function()
    local buf = open('browser://tabs')
    backend.tabs[1].url = 'https://external.test'
    vim.api.nvim_buf_set_lines(buf, -1, -1, false, { 'https://new.test' })
    write(buf)
    assert.equals(0, #calls)
    assert.is_true(controller.buffers[buf].blocked)
    assert.matches('tab list changed', controller.buffers[buf].error)
  end)

  it('does not replay acknowledged tab creation while awaiting refresh', function()
    local delayed
    local buf = open('browser://tabs')
    backend.new_tab = function(_, cb)
      calls[#calls + 1] = { method = 'new_tab' }
      backend.list_tabs = function(done) delayed = done end
      cb(nil, { id = 'created' })
    end
    vim.api.nvim_buf_set_lines(buf, -1, -1, false, { 'https://created.test' })
    write(buf)
    assert.is_true(controller.buffers[buf].reconciling)
    write(buf)
    assert.equals(1, #calls)
    delayed(nil, backend.tabs)
    drain()
    assert.is_false(controller.buffers[buf].reconciling)
  end)

  it('keeps edits when a confirmed refresh fails', function()
    local buf = open('browser://tab/page')
    edit_value(buf, '"pending"')
    backend.snapshot = function(_, cb) cb('snapshot failed') end
    controller:action('refresh', buf)
    drain()
    assert.is_true(vim.bo[buf].modified)
    assert.matches('snapshot failed', controller.buffers[buf].error)
  end)

  it('refuses to overwrite existing log export destinations', function()
    local buf = open('browser://tab/console')
    local path = vim.fn.tempname()
    vim.fn.writefile({ 'keep' }, path)
    vim.fn.setfperm(path, '-w-------')
    local ok = pcall(function()
      vim.api.nvim_buf_call(buf, function() vim.cmd('write! ' .. vim.fn.fnameescape(path)) end)
    end)
    assert.is_true(ok)
    vim.fn.setfperm(path, 'rw-------')
    assert.same({ 'keep' }, vim.fn.readfile(path))
    assert.is_not_nil(controller.buffers[buf].error)
    vim.fn.delete(path)
  end)

  it('appends read-only logs, exports and unsubscribes', function()
    local buf = open('browser://tab/console')
    backend.event({ text = 'hello' })
    drain()
    assert.equals('{"text":"hello"}', text(buf)[1])
    assert.is_false(vim.bo[buf].modifiable)
    local path = vim.fn.tempname()
    vim.api.nvim_buf_call(buf, function() vim.cmd('write ' .. vim.fn.fnameescape(path)) end)
    assert.same(text(buf), vim.fn.readfile(path))
    vim.fn.delete(path)
    controller:stop()
    assert.is_true(backend.unsubscribed)
  end)

  it('bounds event buffers and reports dropped records in controller state', function()
    local buf = open('browser://tab/network')
    for index = 1, 2002 do backend.event('event-' .. index) end
    drain()
    assert.equals(2000, #text(buf))
    assert.equals(2, controller.buffers[buf].dropped)
    assert.equals('event-2002', text(buf)[2000])
  end)

  it('opens through BufReadCmd and activates or follows current page identities', function()
    vim.cmd('edit browser://action/page')
    drain()
    local buf = vim.api.nvim_get_current_buf()
    assert.equals(buf, controller:open('browser://action/page'))
    vim.api.nvim_win_set_cursor(0, { 2, 0 })
    controller:action('activate')
    drain()
    assert.equals('activate', calls[1].method)
    assert.same({ 'action', 'link' }, calls[1].args)
    controller:action('follow')
    drain()
    assert.equals('navigate', calls[2].method)
    assert.same({ 'action', 'https://next.test' }, calls[2].args)
    backend.page.document = 'different'
    controller:action('activate')
    drain()
    assert.equals(2, #calls)
    assert.matches('document changed', controller.buffers[buf].error)
  end)

  it('detects duplicate opaque node identities and preserves their backend representation', function()
    local identity = { generation = 1, tab = 'tab', document = 'doc', backendNodeId = 7 }
    backend.page.rows[1].identity = identity
    local buf = open('browser://tab/page')
    edit_value(buf, '"after"')
    write(buf)
    assert.same(identity, calls[1].args[2])
    backend.page.rows[2].identity = identity
    controller:action('refresh', buf)
    drain()
    assert.matches('duplicate identity', controller.buffers[buf].error)
  end)

  it('stops the old controller before a disconnected browser is replaced', function()
    local plugin = require('buff')
    local adapter = require('buff.backends.cdp')
    local original_start = adapter.start
    local first, second
    adapter.start = function(_, cb)
      local next_backend = { generation = tostring(vim.uv.hrtime()), dead = false, stop = function(done) if done then done() end end }
      next_backend.list_tabs = backend.list_tabs
      next_backend.snapshot = backend.snapshot
      cb(nil, next_backend)
    end
    local ok, failure = pcall(function()
      plugin.start({}, function(err, value) assert(not err, tostring(err)); first = value end)
      assert.is_not_nil(first)
      first.backend.dead = true
      plugin.start({}, function(err, value) assert(not err, tostring(err)); second = value end)
      assert.is_not_nil(second)
      assert.is_true(first.stopped)
    end)
    plugin.stop()
    adapter.start = original_start
    assert.is_true(ok, tostring(failure))
  end)

  it('refuses stale backend generations', function()
    local buf = open('browser://tabs')
    backend.generation = 2
    vim.api.nvim_buf_set_text(buf, 0, 0, 0, #text(buf)[1], { 'https://changed.test' })
    write(buf)
    assert.equals(0, #calls)
    assert.matches('replaced', controller.buffers[buf].error)
  end)
end)
