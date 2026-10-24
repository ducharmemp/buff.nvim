local M = {}
local ns = vim.api.nvim_create_namespace('buff.presentation')
local serial = 0
local legends = {
  tabs = '<CR> page  ge eval  gc console  gn network  gr refresh  g? help',
  page = '<CR> activate  gf follow  ge eval  gc console  gn network  gr refresh  g? help',
  eval = ':write evaluate  gp page  gc console  gn network  g? help',
  console = 'gp page  ge eval  gn network  g? help',
  network = 'gp page  ge eval  gc console  g? help',
  result = 'yy yank line  za fold multiline text  g? help',
}

local function clean(value)
  return tostring(value or ''):gsub('[\r\n\t]', ' ')
end

local function escape(value)
  return clean(value):gsub('%%', '%%%%')
end

local function highlights()
  for name, link in pairs({ BuffTitle = 'Title', BuffRule = 'Comment', BuffStatus = 'StatusLine', BuffWarning = 'WarningMsg' }) do
    vim.api.nvim_set_hl(0, name, { default = true, link = link })
  end
end

local function restore(state, win)
  local saved = state.ui.windows[win]
  if not saved then return end
  if vim.api.nvim_win_is_valid(win) then
    for option, entry in pairs(saved) do
      if vim.wo[win][option] == entry.applied then vim.wo[win][option] = entry.original end
    end
  end
  state.ui.windows[win] = nil
end

local function apply(state, win, option, value)
  local saved = state.ui.windows[win]
  if not saved[option] then
    saved[option] = { original = vim.wo[win][option], applied = value }
    vim.wo[win][option] = value
  elseif not saved[option].custom and vim.wo[win][option] == saved[option].applied then
    saved[option].applied = value
    vim.wo[win][option] = value
  end
end

function M.fold(line)
  local text = vim.fn.getline(line)
  if text:match('^%s') or text:match('^[}%]]') or text == '' then return '=' end
  return '>1'
end

function M.update(state)
  if not state.ui or not vim.api.nvim_buf_is_valid(state.buf) then return end
  vim.api.nvim_buf_clear_namespace(state.buf, ns, 0, -1)
  if state.view == 'tabs' and state.render_ns_identity then
    local count = vim.api.nvim_buf_line_count(state.buf)
    for id, record in pairs(state.records or {}) do
      local mark = vim.api.nvim_buf_get_extmark_by_id(state.buf, state.render_ns_identity, id, { details = true })
      if #mark > 0 and not mark[3].invalid and mark[1] < count then
        local title = clean(record.row.title)
        if title == '' then title = clean(record.row.url) end
        local options = { virt_lines = { { { '  ' .. title, 'BuffTitle' } }, { { '  ────────────────────────', 'BuffRule' } } }, virt_lines_above = true }
        if mark[1] == 0 then
          options.virt_text = { { '  ' .. title, 'BuffTitle' } }
          options.virt_text_pos = 'eol'
        end
        vim.api.nvim_buf_set_extmark(state.buf, ns, mark[1], 0, options)
      end
    end
  end
  local status = {}
  for _, flag in ipairs({ 'busy', 'blocked', 'reconciling', 'stale' }) do
    if state[flag] then status[#status + 1] = flag end
  end
  if vim.bo[state.buf].modified then status[#status + 1] = 'modified' end
  if state.error then status[#status + 1] = 'error: ' .. clean(state.error) end
  local heading = state.title or state.uri or state.view
  local bar = '%#BuffTitle# ' .. escape(heading) .. ' [' .. escape(state.view) .. ']'
  if #status > 0 then bar = bar .. ' %#BuffWarning#' .. escape(table.concat(status, ' · ')) end
  bar = bar .. '%#BuffStatus#%=' .. escape(legends[state.view] or '') .. ' '
  for win in pairs(state.ui.windows) do
    if not vim.api.nvim_win_is_valid(win) or vim.api.nvim_win_get_buf(win) ~= state.buf then restore(state, win) end
  end
  for _, win in ipairs(vim.fn.win_findbuf(state.buf)) do
    state.ui.windows[win] = state.ui.windows[win] or {}
    apply(state, win, 'winbar', bar)
    if state.view == 'console' or state.view == 'network' or state.view == 'result' then
      apply(state, win, 'foldmethod', 'expr')
      apply(state, win, 'foldexpr', "v:lua.require'buff.ui'.fold(v:lnum)")
      apply(state, win, 'foldtext', "getline(v:foldstart)")
      apply(state, win, 'foldlevel', 99)
      apply(state, win, 'foldenable', true)
    end
  end
end

function M.help(state)
  if not state.ui then return end
  if state.ui.help and vim.api.nvim_win_is_valid(state.ui.help) then
    vim.api.nvim_set_current_win(state.ui.help)
    return
  end
  local text = { 'buff · ' .. clean(state.view), '', legends[state.view] or '', '' }
  if state.view == 'result' then
    text[#text + 1] = 'yy yanks a line; y{motion} yanks text; visual y yanks a selection.'
    text[#text + 1] = 'za toggles folds in multiline result text.'
  else
    text[#text + 1] = 'gp page   ge eval   gc console   gn network'
    if state.view == 'tabs' then
      text[#text + 1] = '[[ previous tab record   ]] next tab record   <CR> page'
      text[#text + 1] = ':write applies URL edits, additions and removals.'
    elseif state.view == 'page' then
      text[#text + 1] = '[[ previous actionable row   ]] next actionable row'
      text[#text + 1] = '<CR> activate   gf follow   :write applies JSON control values.'
    elseif state.view == 'eval' then
      text[#text + 1] = ':write evaluates each distinct source once per buffer.'
    else
      text[#text + 1] = ':write {path} exports logs to a new file.'
      text[#text + 1] = 'Each raw event occupies one JSON line; events have no multiline folds.'
    end
    if state.view == 'tabs' or state.view == 'page' then
      text[#text + 1] = 'gr refresh asks before discarding edits. Stale data needs refresh.'
    end
  end
  text[#text + 1] = ''
  text[#text + 1] = 'q / <Esc> close help'
  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden = 'wipe'
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, text)
  vim.bo[buf].modifiable = false
  local width = math.max(1, math.min(76, vim.o.columns - 4))
  local height = math.max(1, math.min(#text, vim.o.lines - 4))
  local win = vim.api.nvim_open_win(buf, true, {
    relative = 'editor', style = 'minimal', border = 'rounded', width = width, height = height,
    row = math.max(0, math.floor((vim.o.lines - height) / 2) - 1), col = math.max(0, math.floor((vim.o.columns - width) / 2)),
  })
  state.ui.help = win
  for _, key in ipairs({ 'q', '<Esc>' }) do
    vim.keymap.set('n', key, function() if vim.api.nvim_win_is_valid(win) then vim.api.nvim_win_close(win, true) end end, { buffer = buf, silent = true })
  end
end

function M.attach(state, actions)
  if state.ui then M.detach(state) end
  highlights()
  serial = serial + 1
  state.ui = { windows = {}, actions = actions }
  state.ui.group = vim.api.nvim_create_augroup('BuffPresentation' .. serial, { clear = true })
  vim.api.nvim_create_autocmd('WinLeave', {
    group = state.ui.group, callback = function()
      local win = vim.api.nvim_get_current_win()
      local saved = state.ui.windows[win]
      state.ui.inherited = saved and vim.deepcopy(saved) or nil
      for option, entry in pairs(state.ui.inherited or {}) do
        local value = vim.wo[win][option]
        if value ~= entry.applied then entry.original, entry.applied, entry.custom = value, value, true end
      end
    end,
  })
  vim.api.nvim_create_autocmd('WinNew', {
    group = state.ui.group, callback = function()
      local win = vim.api.nvim_get_current_win()
      if state.ui.inherited then
        state.ui.windows[win] = state.ui.inherited
        state.ui.inherited = nil
        M.update(state)
      end
    end,
  })
  vim.api.nvim_create_autocmd('WinEnter', {
    group = state.ui.group, callback = function() state.ui.inherited = nil end,
  })
  vim.api.nvim_create_autocmd({ 'BufEnter', 'BufWinEnter', 'TextChanged', 'TextChangedI', 'BufModifiedSet' }, {
    group = state.ui.group, buffer = state.buf, callback = function() M.update(state) end,
  })
  vim.api.nvim_create_autocmd({ 'BufLeave', 'BufWinLeave' }, {
    group = state.ui.group, buffer = state.buf, callback = function() if state.ui then restore(state, vim.api.nvim_get_current_win()) end end,
  })
  vim.api.nvim_create_autocmd('BufWipeout', {
    group = state.ui.group, buffer = state.buf, callback = function() M.detach(state) end,
  })
  local attached = state.ui
  vim.api.nvim_buf_attach(state.buf, false, { on_lines = function()
    if state.ui ~= attached then return true end
    vim.schedule(function() if state.ui == attached then M.update(state) end end)
  end })
  M.update(state)
end

function M.detach(state)
  if not state.ui then return end
  for win in pairs(state.ui.windows) do restore(state, win) end
  if state.ui.help and vim.api.nvim_win_is_valid(state.ui.help) then vim.api.nvim_win_close(state.ui.help, true) end
  vim.api.nvim_del_augroup_by_id(state.ui.group)
  if vim.api.nvim_buf_is_valid(state.buf) then vim.api.nvim_buf_clear_namespace(state.buf, ns, 0, -1) end
  state.ui = nil
end

return M
