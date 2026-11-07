local M = {}
local active, barrier
local queue, records, order = {}, {}, {}
local serial = 0
local limit = 256
local paused = 0
local payload_limit = 1048576
local retained_limit = 8388608

local function size(value, seen)
  local kind = type(value)
  if kind == 'string' then return #value end
  if kind ~= 'table' then return 16 end
  seen = seen or {}
  if seen[value] then return 0 end
  seen[value] = true
  local bytes = 32
  for key, item in pairs(value) do bytes = bytes + size(key, seen) + size(item, seen) end
  return bytes
end

M.size = size

local identities = setmetatable({}, { __mode = 'k' })
function M.identity(value)
  value = value or {}
  if type(value) == 'table' then identities[value] = true end
  return value
end

function M.copy(value, seen)
  if type(value) ~= 'table' or identities[value] then return value end
  seen = seen or {}
  if seen[value] then return seen[value] end
  local copy = {}
  seen[value] = copy
  for key, item in pairs(value) do copy[M.copy(key, seen)] = M.copy(item, seen) end
  return copy
end

local function deliver(callback, record)
  vim.schedule(function() pcall(callback, record) end)
end

local function trim()
  local bytes = 0
  for _, id in ipairs(order) do bytes = bytes + (records[id]._bytes or 0) end
  while #order > limit or bytes > retained_limit do
    local index
    for i, id in ipairs(order) do
      if records[id].state == 'completed' then index = i; break end
    end
    if not index then return end
    local id = table.remove(order, index)
    bytes = bytes - (records[id]._bytes or 0)
    records[id] = nil
  end
end

local pump
local function finish(job, outcome)
  if job.record.state == 'completed' then return end
  outcome = outcome or { outcome = 'succeeded' }
  local bytes = size(outcome)
  if bytes > payload_limit then
    outcome = { outcome = outcome.outcome, effect = outcome.effect, completed_steps = outcome.completed_steps,
      error = outcome.error and { code = tostring(outcome.error.code):sub(1, 128), message = tostring(outcome.error.message):sub(1, 4096) },
      retention = { truncated = true, bytes = bytes, limit = payload_limit } }
  end
  for key, value in pairs(M.copy(outcome)) do job.record[key] = value end
  job.record._bytes = size(outcome)
  job.run = nil
  job.record.state = 'completed'
  if job.record.outcome == 'unknown' then barrier = job.record.error or { code = 'unknown', message = 'execution unresolved' } end
  if active == job then active = nil end
  for _, callback in pairs(job.observers) do deliver(callback, M.operation(job.record.id)) end
  job.observers = {}
  trim()
  vim.schedule(pump)
end

pump = function()
  if active or paused > 0 then return end
  local job = table.remove(queue, 1)
  if not job then return end
  if job.record.state == 'completed' then pump(); return end
  if barrier and not job.recovery then
    finish(job, { outcome = 'rejected', error = { code = 'uncertain_browser', message = 'replace the browser before dispatching further operations' } })
    return
  end
  active = job
  job.record.state = 'running'
  local ok, err = pcall(job.run, function(outcome) finish(job, outcome) end, job.record)
  if not ok then finish(job, { outcome = 'unknown', error = { code = 'operation_exception', message = tostring(err) } }) end
end

function M.submit(options, run, callback)
  serial = serial + 1
  local id = M.identity()
  local record = { id = id, serial = serial, action = options.action, state = 'queued', effect = 'none', completed_steps = 0 }
  local job = { record = record, run = run, recovery = options.recovery, owner = options.owner, observers = {} }
  local observing = true
  if callback then job.observers[callback] = function(value) if observing and not job.released then callback(value) end end end
  records[id] = record
  order[#order + 1] = id
  if #queue >= limit then
    record.state, record.outcome = 'completed', 'rejected'
    job.run = nil
    record.error = { code = 'queue_full', message = 'operation queue is full' }
    if callback then deliver(job.observers[callback], M.operation(id)) end
    job.observers = {}
    trim()
  else
    queue[#queue + 1] = job
  end
  local operation = { id = id }
  function operation.cancel_observation()
    observing = false
    if callback then job.observers[callback] = nil end
    if record.state == 'queued' then
      for i, queued in ipairs(queue) do if queued == job then table.remove(queue, i); break end end
      finish(job, { outcome = 'cancelled' })
    end
  end
  job.operation = operation
  record._job = job
  if options.immediate then pump() else vim.schedule(pump) end
  return operation
end

function M.operation(id)
  local record = records[id]
  if not record then return nil end
  local copy = {}
  for key, value in pairs(record) do if key ~= '_job' and key ~= '_bytes' then copy[key] = M.copy(value) end end
  return copy
end

function M.observe(id, callback)
  local record = records[id]
  if not record then return nil, 'operation expired or unknown' end
  local key, live = {}, true
  local function emit(value) if live and not record._job.released then callback(value) end end
  if record.state == 'completed' then deliver(emit, M.operation(id)) else record._job.observers[key] = emit end
  return function() live = false; record._job.observers[key] = nil end
end

function M.release(owner)
  local jobs = {}
  for _, id in ipairs(order) do
    local job = records[id]._job
    if job.owner == owner then jobs[#jobs + 1] = job end
  end
  for _, job in ipairs(jobs) do
    job.released = true
    job.observers = {}
    job.operation.cancel_observation()
  end
end

function M.pause()
  paused = paused + 1
  local live = true
  return function()
    if not live then return end
    live = false
    paused = paused - 1
    vim.schedule(pump)
  end
end

function M.uncertain(reason)
  barrier = reason or { code = 'unknown', message = 'execution unresolved' }
end

function M.replaced()
  barrier = nil
end

function M.status()
  return { active = active and active.record.id, queued = #queue, barrier = M.copy(barrier) }
end

return M
