dofile(vim.fs.dirname(debug.getinfo(1, 'S').source:sub(2)) .. '/bootstrap.lua')
local dap = require('dap')
require('dap-extra').setup()
local watch = require('dap-extra').data_breakpoints
local store = require('dapui.breakpoints')

local function listener_count()
	local count = 0
	for _, when in ipairs({ dap.listeners.before, dap.listeners.after }) do
		for _, event in pairs(when) do
			for _ in pairs(event) do count = count + 1 end
		end
	end
	return count
end
local listeners = listener_count()
watch.setup()
watch.setup({})
assert(listener_count() == listeners, 'Repeated setup added listeners')
for _, command in ipairs({ 'DapWatchWrite', 'DapWatchRead', 'DapWatchAccess', 'DapWatchClear', 'DapWatchList' }) do
	assert(vim.fn.exists(':' .. command) == 2, command .. ' is missing')
end
local sections = vim.tbl_filter(function(section) return section.name == 'dap-extra.data_breakpoints' end,
	store.sections())
assert(#sections == 1, 'The Breakpoints pane section must be registered once')
local section = sections[1]

-- Address parsing.
assert(watch.parse_address('0x7ffe1234') == '0x7ffe1234')
local addr, bytes = watch.parse_address(' 0X10:8 ')
assert(addr == '0X10' and bytes == 8)
addr, bytes = watch.parse_address('0x10/2')
assert(addr == '0x10' and bytes == 2)
assert(watch.parse_address('counter') == nil and watch.parse_address('0x10:0') == nil
	and watch.parse_address('0xzz') == nil)

-- A fake session that records requests and answers like an adapter would.
local function new_session(capabilities, info)
	local session = { id = math.random(1e6), capabilities = capabilities, children = {}, requests = {} }
	session.next_bp = 100
	function session:request(command, args, callback)
		self.requests[#self.requests + 1] = { command = command, args = vim.deepcopy(args) }
		if command == 'dataBreakpointInfo' then
			callback(nil, info(args))
		elseif command == 'setDataBreakpoints' then
			callback(nil, {
				breakpoints = vim.tbl_map(function()
					self.next_bp = self.next_bp + 1
					return { id = self.next_bp, verified = true }
				end, args.breakpoints),
			})
		elseif command == 'stackTrace' then
			callback(nil, { stackFrames = { { id = 77 } } })
		end
	end
	function session:last(command)
		for i = #self.requests, 1, -1 do
			if self.requests[i].command == command then return self.requests[i].args end
		end
	end
	function session:count(command)
		return #vim.tbl_filter(function(r) return r.command == command end, self.requests)
	end
	return session
end

-- Locals resolve only in their scope (frame 77, the stopped thread's top frame).
local in_scope = { g_counter = true }
local function gdb_like(args)
	if args.asAddress then
		return { dataId = 'addr:' .. args.name .. ':' .. args.bytes, description = args.name, accessTypes = { 'write', 'read', 'readWrite' } }
	end
	if in_scope[args.name] or args.frameId == 77 then
		return { dataId = 'expr:' .. args.name, description = args.name, accessTypes = { 'write', 'readWrite' } }
	end
	return { dataId = vim.NIL, description = 'No symbol "' .. args.name .. '" in current context.' }
end
local caps = { supportsDataBreakpoints = true, supportsDataBreakpointBytes = true }
local session = new_session(caps, gdb_like)
session.current_frame = { id = 5 }
local real_sessions, real_session = dap.sessions, dap.session
local active = {}
dap.sessions = function() return active end
dap.session = function() return next(active) and select(2, next(active)) or nil end

local events = 0
vim.api.nvim_create_autocmd('User', {
	pattern = 'DapExtraDataBreakpointsChanged',
	callback = function() events = events + 1 end,
})

-- Without a session, a watchpoint is pending.
local pending_id = watch.set('g_counter', 'write')
assert(pending_id and #watch.list() == 1 and watch.list()[1].state == nil)
assert(section.list()[1].detail:find('pending', 1, true), vim.inspect(section.list()))
assert(events > 0, 'Changes must fire DapExtraDataBreakpointsChanged')

-- A new session arms it.
active = { [session.id] = session }
dap.listeners.after.event_initialized['dap-extra.data_breakpoints'](session, {})
local info = session:last('dataBreakpointInfo')
assert(info.name == 'g_counter' and info.frameId == 5 and not info.asAddress, vim.inspect(info))
local sent = session:last('setDataBreakpoints')
assert(#sent.breakpoints == 1 and sent.breakpoints[1].dataId == 'expr:g_counter'
	and sent.breakpoints[1].accessType == 'write', vim.inspect(sent))
local item = watch.get(pending_id)
assert(item.state.verified == true and item.state.adapter_id == 101, vim.inspect(item))

-- The address path sends asAddress and bytes; both end up in one request.
local addr_id = watch.set('0x7ffe1234:8', 'read')
info = session:last('dataBreakpointInfo')
assert(info.asAddress == true and info.bytes == 8 and info.name == '0x7ffe1234', vim.inspect(info))
sent = session:last('setDataBreakpoints')
assert(#sent.breakpoints == 2 and sent.breakpoints[2].dataId == 'addr:0x7ffe1234:8'
	and sent.breakpoints[2].accessType == 'read', vim.inspect(sent))
assert(watch.get(addr_id).bytes == 8)
local sized = watch.set('0x10:8', 'write', { bytes = 2 })
assert(watch.get(sized).bytes == 2, 'opts.bytes wins')
assert(#session:last('setDataBreakpoints').breakpoints == 3)
assert(watch.remove(sized) and not watch.remove(sized))
sent = session:last('setDataBreakpoints')
assert(#sent.breakpoints == 2, 'remove must re-send without it: ' .. vim.inspect(sent))

-- An access type the adapter does not list is rejected.
local read_local = watch.set('g_counter', 'read')
item = watch.get(read_local)
assert(item.state.verified == false and item.state.message == "adapter can't watch read", vim.inspect(item))
assert(#session:last('setDataBreakpoints').breakpoints == 2)
local entries = section.list()
assert(entries[3].verified == false and entries[3].message == "adapter can't watch read", vim.inspect(entries))
watch.remove(read_local)

-- A local out of scope is unresolved, then resolved on a stop in its scope.
local local_id = watch.set('total', 'write')
item = watch.get(local_id)
assert(item.state.dataId == nil and item.state.verified == false
	and item.state.message:find('No symbol', 1, true), vim.inspect(item))
assert(#session:last('setDataBreakpoints').breakpoints == 2)
local infos = session:count('dataBreakpointInfo')
dap.listeners.after.event_stopped['dap-extra.data_breakpoints'](session, { reason = 'step', threadId = 1 })
assert(session:count('dataBreakpointInfo') == infos + 1, 'Only the unresolved spec is retried')
assert(session:last('dataBreakpointInfo').frameId == 77, 'Retried in the stopped top frame')
assert(watch.get(local_id).state.dataId == 'expr:total')
sent = session:last('setDataBreakpoints')
assert(#sent.breakpoints == 3, vim.inspect(sent))

-- Hits are reported by adapter id and marked current.
local notify, messages = vim.notify, {}
vim.notify = function(message) messages[#messages + 1] = message end
local adapter_id = watch.get(local_id).state.adapter_id
dap.listeners.after.event_stopped['dap-extra.data_breakpoints'](session,
	{ reason = 'data breakpoint', threadId = 1, hitBreakpointIds = { adapter_id } })
vim.notify = notify
assert(messages[1] == 'Watchpoint hit: total (write)', vim.inspect(messages))
assert(section.list()[3].current == true and not section.list()[1].current, vim.inspect(section.list()))

-- Toggling through the pane section sends the set without it, and back.
section.toggle(local_id)
assert(#session:last('setDataBreakpoints').breakpoints == 2)
assert(section.list()[3].active == false)
section.toggle(local_id)
assert(#session:last('setDataBreakpoints').breakpoints == 3)
watch.set_condition(local_id, 'total > 3')
assert(session:last('setDataBreakpoints').breakpoints[3].condition == 'total > 3')

-- The session ends: state is dropped, specs are kept.
dap.listeners.after.event_terminated['dap-extra.data_breakpoints'](session, {})
active = {}
assert(#watch.list() == 3 and watch.list()[1].state == nil)

-- A restart re-arms every spec; the local waits for a stop in scope again.
local restarted = new_session(caps, gdb_like)
active = { [restarted.id] = restarted }
dap.listeners.after.event_initialized['dap-extra.data_breakpoints'](restarted, {})
assert(restarted:count('dataBreakpointInfo') == 3)
assert(#restarted:last('setDataBreakpoints').breakpoints == 2)
dap.listeners.after.event_stopped['dap-extra.data_breakpoints'](restarted, { reason = 'breakpoint', threadId = 1 })
assert(#restarted:last('setDataBreakpoints').breakpoints == 3)

-- An address without byte support falls back to a gdb expression.
local no_bytes = new_session({ supportsDataBreakpoints = true }, gdb_like)
active = { [no_bytes.id] = no_bytes }
watch.set('0x20', 'write', { session = no_bytes })
info = no_bytes:last('dataBreakpointInfo')
assert(info.name == '*(char(*)[4])0x20' and not info.asAddress, vim.inspect(info))

-- An adapter without data breakpoints marks specs unverified and gets no request.
local plain = new_session({}, gdb_like)
active = { [plain.id] = plain }
dap.listeners.after.event_initialized['dap-extra.data_breakpoints'](plain, {})
assert(#plain.requests == 0, vim.inspect(plain.requests))
item = watch.list()[1]
assert(item.state.verified == false and item.state.message == 'adapter has no data breakpoints', vim.inspect(item))

-- Clearing sends an empty set to a session that had some.
active = { [restarted.id] = restarted }
watch.clear()
assert(#watch.list() == 0 and #restarted:last('setDataBreakpoints').breakpoints == 0)

-- Commands: with an argument, without one (prompt), and ! asks for the size.
local input = vim.ui.input
local answers = {}
vim.ui.input = function(opts, cb)
	local answer = table.remove(answers, 1)
	if type(answer) == 'function' then answer = answer(opts) end
	cb(answer)
end
vim.cmd('DapWatchWrite g_counter')
assert(watch.list()[1].target == 'g_counter' and watch.list()[1].access == 'write')
answers = { function(opts)
	assert(opts.default == 'abc', 'Prompt defaults to the expression under the cursor: ' .. opts.default)
	return '0x30'
end }
local buf = vim.api.nvim_create_buf(false, true)
vim.api.nvim_set_current_buf(buf)
vim.api.nvim_buf_set_lines(buf, 0, -1, false, { 'abc + arr[i]' })
vim.cmd('DapWatchRead')
assert(watch.list()[2].target == '0x30' and watch.list()[2].access == 'read')
answers = { '16' }
vim.cmd('DapWatchAccess! 0x40')
assert(watch.list()[3].bytes == 16 and watch.list()[3].access == 'readWrite', vim.inspect(watch.list()[3]))
answers = { '' }
vim.cmd('DapWatchWrite')
assert(#watch.list() == 3, 'An empty answer cancels')
vim.ui.input = input

-- Keymap functions: normal mode takes <cexpr>, visual mode the selection.
vim.api.nvim_win_set_cursor(0, { 1, 0 })
watch.watch_write()
assert(watch.list()[4].target == 'abc', vim.inspect(watch.list()[4]))
vim.keymap.set('x', '<F14>', watch.watch_read)
vim.api.nvim_win_set_cursor(0, { 1, 6 })
vim.api.nvim_feedkeys('v5l' .. vim.keycode('<F14>'), 'xt', false)
assert(watch.list()[5].target == 'arr[i]' and watch.list()[5].access == 'read', vim.inspect(watch.list()[5]))
assert(vim.fn.mode() == 'n', 'Visual mode must be left')

-- Invalid arguments are refused.
vim.notify = function(message) messages[#messages + 1] = message end
assert(watch.set('x', 'execute') == nil and watch.set('  ', 'write') == nil)
vim.notify = notify

-- :DapWatchList picks a watchpoint, then an action.
local select = vim.ui.select
local picks = { 1, 'Disable' }
vim.ui.select = function(items, _, choice)
	local pick = table.remove(picks, 1)
	choice(type(pick) == 'number' and items[pick] or pick)
end
vim.cmd('DapWatchList')
vim.ui.select = select
assert(watch.list()[1].enabled == false)
vim.cmd('DapWatchClear')
assert(#watch.list() == 0)

-- Turning the feature off removes listeners, commands and the section.
watch.setup(false)
assert(dap.listeners.after.event_initialized['dap-extra.data_breakpoints'] == nil)
assert(vim.fn.exists(':DapWatchWrite') == 0)
assert(#vim.tbl_filter(function(s) return s.name == 'dap-extra.data_breakpoints' end, store.sections()) == 0)

dap.sessions, dap.session = real_sessions, real_session
print('Data breakpoint checks passed')
