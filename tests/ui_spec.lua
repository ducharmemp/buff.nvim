package.path = './lua/?.lua;./lua/?/init.lua;' .. package.path
local ui = require('buff.ui')
local ns = vim.api.nvim_create_namespace('buff.presentation')
local identity = vim.api.nvim_create_namespace('buff.ui.test.identities')
local assertion = 0

local function check(expected, actual)
  assertion = assertion + 1
  if tonumber(vim.env.BUFF_UI_COUNTERFACTUAL) == assertion then expected = { counterfactual = assertion } end
  assert.same(expected, actual, 'assertion ' .. assertion)
end

local function decorations(buf)
  return vim.api.nvim_buf_get_extmarks(buf, ns, 0, -1, { details = true })
end

describe('browser presentation', function()
  local state, original, other, win
  before_each(function()
    win = vim.api.nvim_get_current_win()
    original = vim.api.nvim_get_current_buf()
    local buf = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_win_set_buf(win, buf)
    vim.bo[buf].buftype = 'acwrite'
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, { 'https://first.test', 'https://second.test' })
    state = { buf = buf, uri = 'browser://tabs', view = 'tabs', render_ns_identity = identity, records = {} }
    for i, title in ipairs({ 'First', 'Second' }) do
      local id = vim.api.nvim_buf_set_extmark(buf, identity, i - 1, 0, {
        end_row = i, end_col = 0, right_gravity = true, end_right_gravity = false, invalidate = true,
      })
      state.records[id] = { row = { title = title, url = 'https://test' } }
    end
  end)

  after_each(function()
    ui.detach(state)
    vim.api.nvim_win_set_buf(win, original)
    if other and vim.api.nvim_buf_is_valid(other) then vim.api.nvim_buf_delete(other, { force = true }) end
    other = nil
    vim.api.nvim_buf_delete(state.buf, { force = true })
  end)

  it('decorates identities without adding text and redraws deleted rows', function()
    ui.attach(state, {})
    check({ 'https://first.test', 'https://second.test' }, vim.api.nvim_buf_get_lines(state.buf, 0, -1, false))
    check(2, #decorations(state.buf))
    check('  First', decorations(state.buf)[1][4].virt_text[1][1])
    check('  Second', decorations(state.buf)[2][4].virt_lines[1][1][1])
    vim.api.nvim_buf_set_lines(state.buf, 0, 1, false, {})
    vim.wait(50, function() return #decorations(state.buf) == 1 end)
    check(1, #decorations(state.buf))
    check('  Second', decorations(state.buf)[1][4].virt_text[1][1])
    check(2, #vim.api.nvim_buf_get_extmarks(state.buf, identity, 0, -1, {}))
    vim.api.nvim_buf_set_lines(state.buf, 0, 0, false, { 'https://new.test' })
    ui.update(state)
    check(1, decorations(state.buf)[1][2])
  end)

  it('escapes winbar metadata and updates status', function()
    state.title = '100% title'
    vim.bo[state.buf].modified = true
    state.error, state.busy, state.blocked, state.reconciling, state.stale = 'bad%error', true, true, true, true
    ui.attach(state, {})
    local bar = vim.wo[win].winbar
    check(true, bar:find('100%% title', 1, true) ~= nil)
    check(true, bar:find('bad%%error', 1, true) ~= nil)
    check('busy · blocked · reconciling · stale · modified', bar:match('busy.-modified'))
    check(true, bar:find('<CR> page', 1, true) ~= nil)
    state.busy, state.error = false, nil
    ui.update(state)
    check(false, vim.wo[win].winbar:find('busy', 1, true) ~= nil)
    check(' 100% title [tabs]', vim.api.nvim_eval_statusline(vim.wo[win].winbar, { winid = win, use_winbar = true, maxwidth = 1000 }).str:sub(1, 18))
  end)

  it('restores window options on leave and detach while preserving user changes', function()
    state.view = 'console'
    local before = { vim.wo[win].winbar, vim.wo[win].foldmethod, vim.wo[win].foldlevel }
    ui.attach(state, {})
    check('expr', vim.wo[win].foldmethod)
    check(99, vim.wo[win].foldlevel)
    other = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_win_set_buf(win, other)
    check(before, { vim.wo[win].winbar, vim.wo[win].foldmethod, vim.wo[win].foldlevel })
    vim.api.nvim_win_set_buf(win, state.buf)
    check('expr', vim.wo[win].foldmethod)
    vim.wo[win].winbar = 'user winbar'
    vim.wo[win].foldlevel = 7
    ui.update(state)
    check('user winbar', vim.wo[win].winbar)
    ui.detach(state)
    check({ 'user winbar', before[2], 7 }, { vim.wo[win].winbar, vim.wo[win].foldmethod, vim.wo[win].foldlevel })
    vim.wo[win].winbar, vim.wo[win].foldlevel = before[1], before[3]
  end)

  it('restores inherited presentation options in splits on leave and detach', function()
    state.view = 'console'
    local options = { 'winbar', 'foldmethod', 'foldexpr', 'foldtext', 'foldlevel', 'foldenable' }
    local before = {}
    for _, option in ipairs(options) do before[option] = vim.wo[win][option] end
    ui.attach(state, {})
    vim.cmd('split')
    local split = vim.api.nvim_get_current_win()
    other = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_win_set_buf(split, other)
    local restored = {}
    for _, option in ipairs(options) do restored[option] = vim.wo[split][option] end
    check(before, restored)
    vim.api.nvim_win_set_buf(split, state.buf)
    ui.detach(state)
    for _, option in ipairs(options) do restored[option] = vim.wo[split][option] end
    check(before, restored)
    vim.api.nvim_win_close(split, true)
  end)

  it('preserves inherited user overrides and new split overrides', function()
    state.view = 'console'
    local before = { vim.wo[win].winbar, vim.wo[win].foldlevel }
    ui.attach(state, {})
    vim.wo[win].winbar, vim.wo[win].foldlevel = 'custom source', 7
    vim.cmd('vsplit')
    local split = vim.api.nvim_get_current_win()
    ui.update(state)
    check({ 'custom source', 7 }, { vim.wo[split].winbar, vim.wo[split].foldlevel })
    vim.wo[split].winbar, vim.wo[split].foldlevel = 'custom split', 8
    ui.detach(state)
    check({ 'custom split', 8 }, { vim.wo[split].winbar, vim.wo[split].foldlevel })
    vim.api.nvim_win_close(split, true)
    vim.wo[win].winbar, vim.wo[win].foldlevel = before[1], before[2]
  end)

  it('keeps page rows flat and multiline result folds open', function()
    state.view = 'page'
    local method = vim.wo[win].foldmethod
    ui.attach(state, {})
    check(method, vim.wo[win].foldmethod)
    check(0, #decorations(state.buf))
    ui.detach(state)
    state.view = 'result'
    vim.api.nvim_buf_set_lines(state.buf, 0, -1, false, { '{', '  "method": "Network.requestWillBeSent"', '}', '{', '  "raw": true', '}' })
    ui.attach(state, {})
    vim.cmd('normal! zx')
    check(-1, vim.fn.foldclosed(1))
    check('getline(v:foldstart)', vim.wo[win].foldtext)
    check('>1', ui.fold(1))
    check('=', ui.fold(2))
  end)

  it('describes only result mappings and normal yank commands in result help', function()
    state.view = 'result'
    ui.attach(state, {})
    ui.help(state)
    local text = table.concat(vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(state.ui.help), 0, -1, false), '\n')
    check(false, text:find('gp page', 1, true) ~= nil)
    check(false, text:find('gr refresh', 1, true) ~= nil)
    check(false, text:find('y copy', 1, true) ~= nil)
    check(true, text:find('y{motion}', 1, true) ~= nil)
    check(true, text:find('visual y', 1, true) ~= nil)
    check(true, vim.wo[win].winbar:find('yy yank line', 1, true) ~= nil)
  end)

  it('describes tab records and actionable page rows in their own help', function()
    for _, pair in ipairs({ { 'tabs', 'tab record' }, { 'page', 'actionable row' } }) do
      state.view = pair[1]
      ui.attach(state, {})
      ui.help(state)
      local text = table.concat(vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(state.ui.help), 0, -1, false), '\n')
      check(true, text:find('[[ previous ' .. pair[2], 1, true) ~= nil)
      check(true, text:find(']] next ' .. pair[2], 1, true) ~= nil)
      ui.detach(state)
    end
  end)

  it('advertises refresh only in tabs and page help and winbars', function()
    for _, view in ipairs({ 'tabs', 'page', 'eval', 'console', 'network', 'result' }) do
      state.view = view
      ui.attach(state, {})
      ui.help(state)
      local text = table.concat(vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(state.ui.help), 0, -1, false), '\n')
      local refresh = view == 'tabs' or view == 'page'
      check(refresh, text:find('gr refresh', 1, true) ~= nil)
      check(refresh, text:find('Stale data needs refresh.', 1, true) ~= nil)
      check(refresh, vim.wo[win].winbar:find('gr refresh', 1, true) ~= nil)
      ui.detach(state)
    end
  end)

  it('documents folding limitations against real controller log output', function()
    local backend = { generation = 1 }
    local events = {}
    backend.subscribe = function(_, view, event, cb)
      events[view] = event
      cb(nil, function() end)
    end
    local controller = require('buff.buffers').new(backend)
    for _, view in ipairs({ 'console', 'network' }) do
      local buf = controller:open('browser://ui-log-test/' .. view)
      vim.api.nvim_set_current_buf(buf)
      local event = { method = view .. '.event', params = { message = 'first\nsecond', nested = { value = 1 } } }
      events[view](event)
      vim.wait(100, function() return vim.api.nvim_buf_get_lines(buf, 0, 1, false)[1] ~= '' end)
      local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
      check(1, #lines)
      check(event, vim.json.decode(lines[1]))
      vim.cmd('normal! zx')
      check(-1, vim.fn.foldclosed(1))
      vim.cmd('silent! normal! zc')
      check(1, vim.fn.foldclosed(1))
      check(1, vim.fn.foldclosedend(1))
      local log = controller.buffers[buf]
      ui.help(log)
      local text = table.concat(vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(log.ui.help), 0, -1, false), '\n')
      check(true, text:find('events have no multiline folds', 1, true) ~= nil)
      ui.detach(log)
      vim.api.nvim_win_set_buf(win, state.buf)
      vim.api.nvim_buf_delete(buf, { force = true })
    end
    controller:stop()
  end)

  it('opens one floating help window and closes it on detach', function()
    ui.attach(state, {})
    ui.help(state)
    local help = state.ui.help
    check('editor', vim.api.nvim_win_get_config(help).relative)
    check(false, vim.bo[vim.api.nvim_win_get_buf(help)].modifiable)
    check(true, table.concat(vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(help), 0, -1, false), '\n'):find('ge eval', 1, true) ~= nil)
    ui.help(state)
    check(help, state.ui.help)
    check(2, #vim.api.nvim_buf_get_keymap(vim.api.nvim_win_get_buf(help), 'n'))
    ui.detach(state)
    check(false, vim.api.nvim_win_is_valid(help))
  end)
end)
