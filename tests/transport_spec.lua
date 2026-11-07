vim.opt.runtimepath:append(vim.fn.getcwd())
local Transport = require("buff.transport")
local count = 0
local function check(condition, message)
  count = count + 1
  if tonumber(vim.env.BUFF_COUNTERFACTUAL) == count then condition = not condition end
  assert(condition, message)
end
local function wait(predicate)
  assert(vim.wait(2000, predicate, 5), "callback deadline")
end
local function run()
  local writes, closed = {}, 0
  local transport = Transport.connect(function(data, cb) writes[#writes + 1] = data; cb() end, function() closed = closed + 1 end, { timeout = 20 })
  local result, err
  transport:request("Example.method", { value = 3 }, "session", function(e, r) err, result = e, r end)
  local sent = vim.json.decode(writes[1]:sub(1, -2))
  check(sent.method == "Example.method" and sent.sessionId == "session" and sent.params.value == 3, "request envelope")
  check(writes[1]:sub(-1) == "\0", "NUL framing")
  transport:feed('{"id":1,"result":{"value":')
  check(result == nil, "partial frame waits")
  transport:feed('4}}\0')
  wait(function() return result ~= nil end)
  check(err == nil and result.value == 4, "response callback")
  local events = {}
  local off = transport:on(function(method, params, session) events[#events + 1] = { method, params, session } end)
  transport:feed('{"method":"Page.event","params":{"value":7},"sessionId":"s"}\0{"id":999,"result":{}}\0')
  wait(function() return #events == 1 end)
  check(events[1][1] == "Page.event" and events[1][2].value == 7 and events[1][3] == "s", "event routing")
  off()
  transport:feed('{"method":"Page.event"}\0')
  vim.wait(25, function() return false end, 5)
  check(#events == 1, "unsubscribe")
  local protocol_err
  transport:request("Bad", {}, nil, function(e) protocol_err = e end)
  transport:feed('{"id":2,"error":{"message":"bad method"}}\0')
  wait(function() return protocol_err ~= nil end)
  check(protocol_err:find("bad method", 1, true) ~= nil, "protocol error")
  local deadline
  transport:request("SideEffect", {}, nil, function(e) deadline = e end, true)
  wait(function() return deadline ~= nil end)
  check(deadline:find("unknown outcome", 1, true) ~= nil, "side effect deadline uncertainty")
  local pending_err
  transport:request("Pending", {}, nil, function(e) pending_err = e end, true)
  transport:feed("invalid\0")
  wait(function() return pending_err ~= nil end)
  check(transport.dead and closed == 1, "malformed JSON closes transport")
  check(pending_err:find("unknown outcome", 1, true) ~= nil, "disconnect uncertainty")
  transport:stop()
  check(closed == 1, "idempotent close")
  local dead_err
  transport:request("AfterClose", {}, nil, function(e) dead_err = e end)
  wait(function() return dead_err ~= nil end)
  check(dead_err == "browser is closed", "dead request rejection")
  local frames, done = 0, false
  local bounded = Transport.connect(function(_, cb) cb() end, function() done = true end, { max_message = 40 })
  bounded:on(function() frames = frames + 1 end)
  bounded:feed('{"method":"A"}\0{"method":"B"}\0')
  wait(function() return frames == 2 end)
  check(not bounded.dead and frames == 2, "coalesced frames are bounded individually")
  bounded:feed(string.rep('x', 41))
  check(bounded.dead and done, "incomplete oversized frame closes transport")
  local spawn, delete = vim.uv.spawn, vim.fn.delete
  local exited, signals, remove = nil, 0, false
  local process = { is_closing = function() return false end, close = function() end,
    kill = function() signals = signals + 1 end }
  vim.uv.spawn = function(_, _, callback) exited = callback; return process, 123 end
  vim.fn.delete = function(path, flags) if remove then return delete(path, flags) end; return -1 end
  local physical = assert(Transport.start({ executable = vim.v.progpath }))
  local failure
  physical:stop(function(err) failure = err end)
  exited(0, 0)
  wait(function() return failure ~= nil end)
  check(failure:find('browser profile could not be removed:', 1, true) ~= nil and vim.fn.isdirectory(physical.profile) == 1,
    'profile removal failure reports retained profile')
  local initial_signals, retry_error = signals, nil
  physical:stop(function(err) retry_error = err end)
  wait(function() return retry_error ~= nil end)
  check(retry_error:find('browser profile could not be removed:', 1, true) ~= nil, 'profile retry reports persistent failure')
  remove = true
  local retried, retry_success
  physical:stop(function(err, success) retried, retry_success, retry_error = true, success, err end)
  wait(function() return retried end)
  check(retry_error == nil and retry_success and vim.fn.isdirectory(physical.profile) == 0, 'profile cleanup retries removal after failure')
  check(signals == initial_signals, 'profile cleanup retry does not signal exited process')
  local repeated
  physical:stop(function(err, success) repeated = not err and success end)
  wait(function() return repeated end)
  check(repeated and signals == initial_signals, 'successful profile cleanup remains idempotent')
  vim.uv.spawn, vim.fn.delete = spawn, delete
end
if type(describe) == "function" then
  describe("CDP transport", function() it("frames messages and handles lifecycle failures", run) end)
else
  local ok, err = xpcall(run, debug.traceback)
  if not ok then io.stderr:write(err .. "\n"); vim.cmd("cquit 1") end
  print("transport assertions: " .. count)
  vim.cmd("qa!")
end
