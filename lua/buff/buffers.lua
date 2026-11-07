local M = {}
local ns = vim.api.nvim_create_namespace('buff.identities')
local serial = 0

local function encode(value)
  return vim.json.encode(value)
end

local function decode_string(text)
  local ok, value = pcall(vim.json.decode, text)
  if not ok or type(value) ~= 'string' then
    error('expected a JSON quoted string')
  end
  return value
end

local function normalize_url(line)
  local url = vim.trim(line)
  if url == '' then return nil end
  if url:find('%s') then error('URL must not contain whitespace') end
  local authority = url:match('^([^/%?#]+)') or ''
  local host = authority:gsub(':%d+$', '')
  if host == 'localhost' or host:match('^%d+%.%d+%.%d+%.%d+$') or host:match('^[%w%-%.]+%.[%a][%w%-%.]*$') then
    return 'https://' .. url
  end
  if url:match('^[%a][%w+%.%-]*:') then return url end
  error('URL must use an explicit scheme or be a bare domain, IP, or localhost')
end

local function parse_tab(line)
  return normalize_url(line)
end

local function control(row)
  return row.editable and (row.kind == 'text' or row.kind == 'checkbox' or row.kind == 'select')
end

local function page_line(row)
  local prefix = (row.role or 'node') .. ' ' .. (row.name or '')
  prefix = prefix:gsub('[\r\n\t]', ' ')
  if control(row) then
    local value = row.value
    if row.kind == 'checkbox' then value = row.checked == true end
    if value == nil then value = '' end
    return prefix .. '\t' .. encode(value), prefix .. '\t'
  end
  local suffix = row.value ~= nil and (' ' .. tostring(row.value)) or ''
  return (prefix .. suffix):gsub('[\r\n\t]', ' ')
end

function M.new(backend)
  serial = serial + 1
  local self = { backend = backend, buffers = {}, stopped = false, tabs = {} }
  local ui = require('buff.ui')
  local group = vim.api.nvim_create_augroup('BuffBuffers' .. serial, { clear = true })
  local refresh, invalidate
  local scheduler = require('buff.operations')
  local pending = 0
  local function settled(callback)
    local function check()
      if pending == 0 then callback() else vim.defer_fn(check, 5) end
    end
    vim.schedule(check)
  end
  local function scheduled(action, run)
    return scheduler.submit({ action = action, owner = self, immediate = true }, function(done)
      self.cache_revision = (self.cache_revision or 0) + 1
      self.executing = true
      self.operation_error, self.completed_steps = nil, 0
      run()
      settled(function()
        self.executing = false
        local uncertainty = scheduler.status().barrier
        done({ outcome = self.operation_error and (uncertainty and 'unknown' or 'failed') or 'succeeded',
          error = uncertainty or self.operation_error, completed_steps = self.completed_steps,
          effect = uncertainty and 'unknown' or self.completed_steps > 0 and (self.operation_error and 'partial' or 'completed') or 'none',
          reconciliation = { state = 'completed' } })
      end)
    end)
  end
  local watching = type(backend.watch_tabs) == 'function'
  local watch_ready = not watching
  local metadata_revision = 0

  local function update(state)
    if vim.api.nvim_buf_is_valid(state.buf) then ui.update(state) end
  end

  local function metadata(tabs)
    for _, tab in ipairs(tabs) do self.tabs[tab.id] = vim.deepcopy(tab) end
    for _, state in pairs(self.buffers) do
      if state.id and self.tabs[state.id] then state.title = self.tabs[state.id].title end
      if state.view == 'tabs' then
        for _, record in pairs(state.records) do
          local tab = self.tabs[record.identity]
          if tab then record.row.title = tab.title end
        end
      end
      update(state)
    end
  end

  local function alive(state)
    return not self.stopped and not backend.dead and vim.api.nvim_buf_is_valid(state.buf)
      and self.buffers[state.buf] == state and state.generation == backend.generation
  end

  local function report(state, err)
    if self.executing then self.operation_error = { code = 'controller_error', message = tostring(err) } end
    state.error = tostring(err)
    state.stale = true
    update(state)
    vim.notify('buff: ' .. state.error, vim.log.levels.ERROR)
  end

  local function call(state, method, args, cb)
    if not alive(state) then
      cb('backend disconnected or replaced')
      return
    end
    pending = pending + 1
    local complete = false
    local function done(err, value, detail)
      if complete then
        return
      end
      complete = true
      vim.schedule(function()
        pending = pending - 1
        if self.executing and not err and (method == 'evaluate' or method == 'set_control' or method == 'activate'
          or method == 'navigate' or method == 'new_tab' or method == 'close_tab') then
          self.completed_steps = self.completed_steps + 1
        end
        if not alive(state) then
          cb('backend disconnected or replaced', value, detail)
        else
          cb(err, value, detail)
        end
      end)
    end
    args[#args + 1] = done
    local ok, err = pcall(function()
      backend[method](unpack(args))
    end)
    if not ok then
      done(err)
    end
  end

  local function lines(state)
    return vim.api.nvim_buf_get_lines(state.buf, 0, -1, false)
  end

  local function replace(state, text, records)
    vim.bo[state.buf].modifiable = true
    vim.api.nvim_buf_set_lines(state.buf, 0, -1, false, #text > 0 and text or { '' })
    vim.api.nvim_buf_clear_namespace(state.buf, ns, 0, -1)
    state.records = {}
    for i, record in ipairs(records or {}) do
      local mark = vim.api.nvim_buf_set_extmark(state.buf, ns, i - 1, 0, {
        right_gravity = true, end_row = i, end_col = 0, end_right_gravity = false, invalidate = true,
      })
      record.line = text[i]
      state.records[mark] = record
    end
    vim.bo[state.buf].modified = false
    vim.bo[state.buf].modifiable = state.view ~= 'console' and state.view ~= 'network' and state.view ~= 'result'
    update(state)
  end

  local function identities(state)
    local mapped, seen = {}, {}
    for _, mark in ipairs(vim.api.nvim_buf_get_extmarks(state.buf, ns, 0, -1, { details = true })) do
      local record = state.records[mark[1]]
      local line = mark[2] + 1
      if not record then
        error('duplicate or lost row identity; refresh before writing')
      end
      if not mark[4].invalid then
        if mapped[line] or seen[record.identity] then
          error('duplicate or lost row identity; refresh before writing')
        end
        mapped[line], seen[record.identity] = record, true
      end
    end
    for mark in pairs(state.records) do
      if #vim.api.nvim_buf_get_extmark_by_id(state.buf, ns, mark, {}) == 0 then
        error('lost row identity; refresh before writing')
      end
    end
    return mapped, seen
  end

  local function drain(state)
    if state.queued and not state.reading and not state.busy and not state.reconciling then
      state.queued = false
      if not state.blocked and not vim.bo[state.buf].modified then refresh(state) else update(state) end
    end
  end

  refresh = function(state, internal, background)
    if state.closed then
      state.stale, state.blocked, state.error = true, true, 'tab closed'
      state.queued = false
      update(state)
      return
    end
    if not internal and (background or not self.executing) then
      if state.refresh_operation then return end
      state.refresh_operation = true
      scheduled('refresh_view', function()
        state.refresh_operation = nil
        if alive(state) then refresh(state, true) end
      end)
      return
    end
    if state.busy or state.reading then
      state.queued = true
      state.stale = true
      update(state)
      return
    end
    if state.view == 'tabs' and not watch_ready then state.queued = true; return end
    state.reading = true
    local revision = metadata_revision
    state.request = (state.request or 0) + 1
    local request = state.request
    local tick = vim.api.nvim_buf_get_changedtick(state.buf)
    local method = state.view == 'tabs' and 'list_tabs' or 'snapshot'
    local args = state.view == 'tabs' and {} or { state.id }
    call(state, method, args, function(err, result)
      if not alive(state) or request ~= state.request then
        return
      end
      state.reading = false
      if state.view == 'tabs' and not err and revision == metadata_revision then metadata(result) end
      if err then
        state.allow_discard = false
        if state.reconciling then state.blocked = true; state.reconciling = false end
        report(state, err)
        state.queued = false
        return
      end
      local content = lines(state)
      local has_content = #content > 1 or content[1] ~= ''
      local has_user_edits = next(state.records) ~= nil or has_content
      if (vim.bo[state.buf].modified and not state.allow_discard and has_user_edits) or (tick ~= vim.api.nvim_buf_get_changedtick(state.buf) and has_user_edits) then
        state.pending = result
        state.allow_discard = false
        if state.reconciling then state.blocked = true; state.reconciling = false end
        state.stale = true
        state.queued = false
        update(state)
        return
      end
      local text, records, ids = {}, {}, {}
      local ok, failure = pcall(function()
        local rows = state.view == 'tabs' and result or result.rows
        for _, row in ipairs(rows) do
          local identity = state.view == 'tabs' and row.id or row.identity
          if identity == nil or ids[identity] then
            error('backend returned missing or duplicate identity')
          end
          ids[identity] = true
          local line, prefix
          if state.view == 'tabs' then
            local cached = self.tabs[row.id]
            if cached then row.title = cached.title end
            line = row.url or ''
          else
            line, prefix = page_line(row)
          end
          text[#text + 1] = line
          records[#records + 1] = { identity = identity, row = row, prefix = prefix }
        end
      end)
      if not ok then
        state.allow_discard = false
        if state.reconciling then state.blocked = true; state.reconciling = false end
        report(state, failure)
        state.queued = false
        return
      end
      state.document = state.view == 'page' and result.document or nil
      state.blocked, state.pending, state.error, state.allow_discard, state.reconciling = false, nil, nil, false, false
      state.stale = false
      replace(state, text, records)
      drain(state)
    end)
  end

  invalidate = function(state)
    state.stale = true
    update(state)
    if state.view ~= 'tabs' and state.view ~= 'page' then return end
    if state.busy or state.reading or state.reconciling then
      state.queued = true
    elseif not state.blocked and not vim.bo[state.buf].modified then
      refresh(state, false, true)
    end
  end
  local function validate(state)
    local text, mapped = lines(state), identities(state)
    local operations, retained = {}, {}
    for i, line in ipairs(text) do
      local record = mapped[i]
      if state.view == 'tabs' then
        if line ~= '' or record then
          local url = parse_tab(line)
          if record then
            retained[record.identity] = true
            if url and url ~= record.row.url then
              operations[#operations + 1] = { method = 'navigate', args = { record.identity, url } }
            end
          elseif url then
            operations[#operations + 1] = { method = 'new_tab', args = { url } }
          end
        end
      else
        if not record then
          error('page rows cannot be added or removed')
        end
        retained[record.identity] = true
        if line ~= record.line then
          if not control(record.row) or line:sub(1, #record.prefix) ~= record.prefix then
            error('only text, checkbox and select values are editable')
          end
          local value_text = line:sub(#record.prefix + 1)
          local value
          if record.row.kind == 'checkbox' then
            if value_text ~= 'true' and value_text ~= 'false' then
              error('checkbox value must be true or false')
            end
            value = value_text == 'true'
          else
            value = decode_string(value_text)
          end
          operations[#operations + 1] = { method = 'set_control', args = { state.id, record.identity, record.row.kind, value } }
        end
      end
    end
    for _, record in pairs(state.records) do
      if not retained[record.identity] then
        if state.view ~= 'tabs' then
          error('page rows cannot be removed')
        end
        operations[#operations + 1] = { method = 'close_tab', args = { record.identity }, closing = true }
      end
    end
    return operations
  end

  local function result_buffer(state, value)
    local buf = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_buf_set_name(buf, state.uri .. '/result/' .. tostring(vim.uv.hrtime()))
    vim.bo[buf].buftype = 'nofile'
    local text = type(value) == 'string' and value or encode(value)
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, vim.split(text, '\n', { plain = true }))
    vim.bo[buf].modifiable = false
    local result = { buf = buf, uri = vim.api.nvim_buf_get_name(buf), id = state.id, view = 'result',
      generation = state.generation, title = state.title, records = {}, maps = { ['g?'] = 'help' } }
    self.buffers[buf] = result
    vim.bo[buf].filetype = 'buff'
    vim.keymap.set('n', 'g?', function() ui.help(result) end, { buffer = buf, silent = true, desc = 'Buff help' })
    ui.attach(result, { help = function() ui.help(result) end })
    vim.api.nvim_create_autocmd('BufWipeout', { group = group, buffer = buf, callback = function()
      ui.detach(result)
      self.buffers[buf] = nil
      if state.result_buffer == buf then state.result_buffer = nil end
    end })
    state.result_buffer = buf
    if vim.api.nvim_get_current_buf() == state.buf then
      vim.cmd('botright split')
      vim.api.nvim_win_set_buf(0, buf)
    end
  end

  local function write(state, target)
    if state.view == 'console' or state.view == 'network' then
      if target == '' or target == state.uri then
        report(state, 'use :write {path} to export logs')
      else
        local fd, open_err = vim.uv.fs_open(target, 'wx', 384)
        if not fd then report(state, open_err or 'log export failed'); return end
        local data = table.concat(lines(state), '\n') .. '\n'
        local written, write_err = vim.uv.fs_write(fd, data, 0)
        vim.uv.fs_close(fd)
        if not written or written ~= #data then report(state, write_err or 'log export failed') end
      end
      return
    end
    if target ~= '' and target ~= state.uri then
      report(state, 'alternate write paths are supported only for logs')
      return
    end
    if state.busy or state.blocked or state.reconciling then
      report(state, (state.busy or state.reconciling) and 'write in progress' or 'refresh required after an incomplete write')
      return
    end
    if not alive(state) then
      report(state, 'backend disconnected or replaced')
      return
    end
    local tick = vim.api.nvim_buf_get_changedtick(state.buf)
    if state.view == 'eval' then
      local source = table.concat(lines(state), '\n')
      if state.dispatched[source] then
        report(state, 'this evaluation was already dispatched in this buffer; use a new browser session to evaluate again')
        return
      end
      state.dispatched[source], state.busy = true, true
      update(state)
      call(state, 'evaluate', { state.id, source }, function(err, value)
        state.busy = false
        if not alive(state) then
          return
        end
        if err then
          report(state, err)
          return
        end
        result_buffer(state, value)
        if tick == vim.api.nvim_buf_get_changedtick(state.buf) then
          vim.bo[state.buf].modified = false
        end
      end)
      return
    end
    local ok, operations = pcall(validate, state)
    if not ok then
      report(state, operations)
      return
    end
    local closing = 0
    for _, operation in ipairs(operations) do if operation.closing then closing = closing + 1 end end
    if closing > 0 and vim.fn.confirm('Close ' .. closing .. ' browser tab(s)?', '&Close\n&Cancel', 2) ~= 1 then
      report(state, 'tab close cancelled')
      return
    end
    state.busy = true
    update(state)
    local function finish(err)
      state.busy = false
      if not alive(state) then
        return
      end
      if err then
        state.blocked = true
        report(state, err)
        local method = state.view == 'tabs' and 'list_tabs' or 'snapshot'
        call(state, method, state.view == 'tabs' and {} or { state.id }, function(reconcile_err, value)
          state.pending = value
          if reconcile_err then
            report(state, tostring(err) .. '; reconciliation failed: ' .. tostring(reconcile_err))
          end
        end)
      elseif tick == vim.api.nvim_buf_get_changedtick(state.buf) then
        state.reconciling = true
        vim.bo[state.buf].modified = false
        refresh(state)
      else
        state.blocked = true
        report(state, 'buffer changed during write; refresh before writing again')
      end
    end
    local index = 0
    local function next_operation(err)
      if err then
        finish(err)
        return
      end
      index = index + 1
      local operation = operations[index]
      if not operation then
        finish()
        return
      end
      call(state, operation.method, operation.args, next_operation)
    end
    if state.view == 'page' then
      call(state, 'snapshot', { state.id }, function(err, value)
        if err then
          finish(err)
        elseif value.document ~= state.document then
          finish('document changed; refresh before writing')
        else
          next_operation()
        end
      end)
    elseif state.view == 'tabs' then
      call(state, 'list_tabs', {}, function(err, current)
        if err then finish(err); return end
        local baseline = {}
        for _, record in pairs(state.records) do baseline[record.identity] = record.row end
        local found = {}
        for _, tab in ipairs(current) do
          local previous = baseline[tab.id]
          if not previous or previous.url ~= tab.url then
            finish('tab list changed in Chrome; refresh before writing')
            return
          end
          found[tab.id] = true
        end
        for id in pairs(baseline) do
          if not found[id] then finish('tab list changed in Chrome; refresh before writing'); return end
        end
        next_operation()
      end)
    else
      next_operation()
    end
  end

  function self:open(uri, from_read, internal)
    assert(not self.stopped, 'controller stopped')
    local id, view = uri:match('^browser://([^/]+)/([^/]+)$')
    if uri == 'browser://tabs' then
      view = 'tabs'
    end
    assert((uri == 'browser://tabs' and view == 'tabs') or (id and (view == 'page' or view == 'eval' or view == 'console' or view == 'network')), 'invalid browser URI')
    for buf, state in pairs(self.buffers) do
      if state.uri == uri and vim.api.nvim_buf_is_valid(buf) then
        return buf
      end
    end
    local buf = vim.fn.bufadd(uri)
    if vim.bo[buf].modified then error('browser buffer has unsaved edits; write or discard them before reopening') end
    local state = { buf = buf, uri = uri, id = id, view = view, generation = backend.generation, records = {}, dispatched = {},
      render_ns_identity = ns, stale = false, title = id and self.tabs[id] and self.tabs[id].title or nil }
    self.buffers[buf] = state
    if not from_read then vim.fn.bufload(buf) end
    vim.bo[buf].buftype = 'acwrite'
    vim.bo[buf].swapfile = false
    vim.bo[buf].bufhidden = 'hide'
    vim.bo[buf].filetype = 'buff'
    vim.api.nvim_create_autocmd('BufWriteCmd', { group = group, buffer = buf, callback = function(event)
      if state.busy or state.reconciling then report(state, 'write in progress'); return end
      scheduled('write', function() write(state, event.match) end)
    end })
    vim.api.nvim_create_autocmd('BufWipeout', { group = group, buffer = buf, callback = function()
      if state.unsubscribe then
        pcall(state.unsubscribe)
      end
      ui.detach(state)
      self.buffers[buf] = nil
    end })
    local actions = {}
    for _, name in ipairs({ 'page', 'eval', 'console', 'network', 'refresh', 'help', 'activate', 'follow', 'next', 'previous' }) do
      actions[name] = function() self:action(name, buf) end
    end
    state.maps = { ['<CR>'] = 'activate', gf = 'follow', gr = 'refresh', ['g?'] = 'help', gp = 'page', ge = 'eval', gc = 'console', gn = 'network' }
    if view == 'tabs' or view == 'page' then state.maps['[['], state.maps[']]'] = 'previous', 'next' end
    for key, action in pairs(state.maps) do
      vim.keymap.set('n', key, actions[action], { buffer = buf, silent = true, desc = 'Buff ' .. action })
    end
    ui.attach(state, actions)
    vim.api.nvim_create_autocmd({ 'TextChanged', 'TextChangedI', 'BufEnter' }, { group = group, buffer = buf, callback = function()
      update(state)
    end })
    if view == 'tabs' or view == 'page' then
      refresh(state, internal)
    elseif view == 'console' or view == 'network' then
      replace(state, {})
      call(state, 'subscribe', { id, view, function(event)
        vim.schedule(function()
          if alive(state) then
            local text = lines(state)
            if #text == 1 and text[1] == '' then
              text = {}
            end
            text[#text + 1] = type(event) == 'string' and event:gsub('\n', '\\n') or encode(event)
            if #text > 2000 then
              state.dropped = (state.dropped or 0) + #text - 2000
              for _ = 2001, #text do table.remove(text, 1) end
            end
            replace(state, text)
          end
        end)
      end }, function(err, unsubscribe)
        if not alive(state) then
          if unsubscribe then pcall(unsubscribe) end
        elseif err then
          report(state, err)
        else
          state.unsubscribe = unsubscribe
        end
      end)
    end
    return buf
  end

  function self:refresh_view(state, discard, callback)
    if state.view ~= 'page' and state.view ~= 'tabs' then callback('unsupported refresh view kind'); return end
    state.allow_discard = discard == true
    refresh(state, true)
    settled(function() callback(state.error) end)
  end

  function self:reconcile(callback)
    for _, state in pairs(self.buffers) do
      if state.view == 'page' or state.view == 'tabs' then
        if vim.bo[state.buf].modified then state.stale = true; update(state)
        else refresh(state, true) end
      end
    end
    settled(callback)
  end

  function self:action(name, buf, internal, selected)
    if not internal and (name == 'activate' or name == 'follow' or name == 'refresh') then
      local target = buf or vim.api.nvim_get_current_buf()
      local captured
      if name ~= 'refresh' and self.buffers[target] then
        local ok, mapped = pcall(identities, self.buffers[target])
        captured = ok and mapped[vim.api.nvim_win_get_cursor(0)[1]] or nil
      end
      return scheduled(name, function() self:action(name, target, true, captured) end)
    end
    local state = self.buffers[buf or vim.api.nvim_get_current_buf()]
    if not state then
      return
    end
    if name == 'page' or name == 'eval' or name == 'console' or name == 'network' then
      local id = state.id
      if state.view == 'tabs' then
        local ok, mapped = pcall(identities, state)
        if not ok then report(state, mapped); return end
        local record = mapped[vim.api.nvim_win_get_cursor(0)[1]]
        id = record and record.identity
      end
      if id then vim.api.nvim_win_set_buf(0, self:open('browser://' .. tostring(id) .. '/' .. name)) end
    elseif name == 'next' or name == 'previous' then
      if state.view ~= 'tabs' and state.view ~= 'page' then return end
      local ok, mapped = pcall(identities, state)
      if not ok then report(state, mapped); return end
      local current = vim.api.nvim_win_get_cursor(0)[1]
      local direction = name == 'next' and 1 or -1
      local count = vim.api.nvim_buf_line_count(state.buf)
      for offset = 1, count do
        local line = (current - 1 + offset * direction) % count + 1
        local row = mapped[line] and mapped[line].row
        if row and (state.view == 'tabs' or control(row) or row.url or row.role == 'button' or row.role == 'link') then
          vim.api.nvim_win_set_cursor(0, { line, 0 })
          break
        end
      end
    elseif name == 'refresh' then
      if state.view ~= 'tabs' and state.view ~= 'page' then return end
      if vim.bo[state.buf].modified and vim.fn.confirm('Discard buffer edits and refresh?', '&Discard\n&Cancel', 2) ~= 1 then return end
      if state.busy or state.reconciling then
        report(state, 'write in progress')
        return
      end
      state.allow_discard = true
      refresh(state)
    elseif name == 'help' then
      ui.help(state)
    elseif name == 'activate' or name == 'follow' then
      if state.busy or state.blocked or state.reconciling or vim.bo[state.buf].modified then
        report(state, 'write or refresh edits before using page actions')
        return
      end
      local ok, mapped = pcall(identities, state)
      if not ok then
        report(state, mapped)
        return
      end
      local record = selected
      if not record then
        return
      end
      if state.view == 'tabs' then
        vim.api.nvim_win_set_buf(0, self:open('browser://' .. tostring(record.identity) .. '/page'))
      elseif state.view == 'page' and (name == 'activate' or record.row.url) then
        state.busy = true
        call(state, 'snapshot', { state.id }, function(err, snapshot)
          if err or snapshot.document ~= state.document then
            state.busy = false
            report(state, err or 'document changed; refresh before using page actions')
            return
          end
          local fresh
          for _, row in ipairs(snapshot.rows) do if row.identity == record.identity then fresh = row; break end end
          if not fresh or (name == 'follow' and not fresh.url) then
            state.busy = false
            report(state, 'node changed; refresh before using page actions')
            return
          end
          local method = name == 'follow' and 'navigate' or 'activate'
          local value = name == 'follow' and fresh.url or record.identity
          call(state, method, { state.id, value }, function(action_err)
            state.busy = false
            if action_err then report(state, action_err) else refresh(state) end
          end)
        end)
      end
    else
      error('unknown buff action: ' .. tostring(name))
    end
  end

  vim.api.nvim_create_autocmd('BufReadCmd', { group = group, pattern = 'browser://*', callback = function(event)
    local ok, err = pcall(function() self:open(event.match, true) end)
    if not ok then vim.notify('buff: ' .. tostring(err), vim.log.levels.ERROR) end
  end })
  function self:stop()
    if self.stopped then return end
    self.stopped = true
    if self.unsubscribe_tabs then pcall(self.unsubscribe_tabs); self.unsubscribe_tabs = nil end
    vim.api.nvim_del_augroup_by_id(group)
    for _, state in pairs(self.buffers) do
      if state.unsubscribe then pcall(state.unsubscribe) end
      ui.detach(state)
      for key in pairs(state.maps or {}) do pcall(vim.keymap.del, 'n', key, { buffer = state.buf }) end
    end
  end

  if watching then
    local ok, failure = pcall(backend.watch_tabs, function(event)
      self.cache_revision = (self.cache_revision or 0) + 1
      vim.schedule(function()
        if self.stopped then return end
        metadata_revision = metadata_revision + 1
        if event.kind == 'destroyed' then
          self.tabs[event.id] = nil
          vim.api.nvim_exec_autocmds('User', { pattern = 'BuffTabDestroyed', data = { controller = tostring(self), id = event.id } })
        end
        if event.tab and event.kind ~= 'destroyed' then metadata({ event.tab }) end
        for _, state in pairs(self.buffers) do
          if event.kind == 'disconnected' then
            state.stale = true
            state.error = 'tab watching disconnected; use gr to refresh'
            update(state)
          elseif event.kind == 'destroyed' and state.id == event.id then
            state.closed, state.stale, state.blocked, state.error = true, true, true, 'tab closed'
            if state.unsubscribe then state.unsubscribe(); state.unsubscribe = nil end
            update(state)
          elseif state.view == 'tabs' or state.id == event.id then
            invalidate(state)
          end
        end
      end)
    end, function(err, unsubscribe)
      vim.schedule(function()
        if self.stopped then if unsubscribe then pcall(unsubscribe) end; return end
        watch_ready = true
        self.unsubscribe_tabs = unsubscribe
        for _, state in pairs(self.buffers) do
          if err then report(state, tostring(err) .. '; use gr to refresh') end
          if state.view == 'tabs' then state.queued = false; refresh(state) end
        end
      end)
    end)
    if not ok then watch_ready = true; self.watch_error = tostring(failure) end
  end

  return self
end

return M
