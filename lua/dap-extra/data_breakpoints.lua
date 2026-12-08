--- Data breakpoints (watchpoints): stop when an address, variable or
--- expression is read or written, through DAP's `dataBreakpointInfo` and
--- `setDataBreakpoints`.
---
--- nvim-dap has no API for data breakpoints, so this module keeps them: an
--- ordered list of specs (what the user asked to watch), armed in every
--- session. A spec's `dataId` is resolved again in each new session, and an
--- expression that cannot be resolved yet (a local out of scope) is retried on
--- every stop. `setDataBreakpoints` replaces the adapter's whole set, so every
--- change sends all enabled, resolved specs of that session.
---
--- With the Foxinio/nvim-dap-ui fork (`dapui.breakpoints.add_section`), the
--- specs are shown in the Breakpoints pane; without it, `:DapWatchList`.
---
--- Needs only nvim-dap.
local M = {}

---@alias dap_extra.DataAccess 'read'|'write'|'readWrite'

---@class dap_extra.DataBreakpoint
---@field id integer Local, stable
---@field target string What the user typed: '0x7ffe1234', '&x', 'obj.field', 'counter'
---@field access dap_extra.DataAccess
---@field address string? Set when `target` is an address
---@field bytes integer? Size watched at `address`
---@field condition string?
---@field enabled boolean

---@class dap_extra.DataBreakpointState Per session
---@field dataId string? Nil while unresolved
---@field description string? The adapter's description of the data
---@field verified boolean? Set by the adapter's setDataBreakpoints response
---@field message string? Why it is unresolved, rejected or unverified
---@field adapter_id integer? The adapter's breakpoint id
---@field final boolean? Won't resolve in this session (no adapter support, access type refused)
---@field hit boolean? Caused the session's last stop

local ACCESS = { read = true, write = true, readWrite = true }
local LABEL = { read = 'read', write = 'write', readWrite = 'access' }
local KEY = 'dap-extra.data_breakpoints'
local SECTION = 'dap-extra.data_breakpoints'

local config = {
	default_bytes = 4,
	--- Expression for an address when the adapter cannot watch addresses
	--- directly. The default is gdb syntax (cppdbg, gdb's own DAP).
	expr_for_address = function(addr, bytes)
		return string.format('*(char(*)[%d])%s', bytes, addr)
	end,
	notify_hits = true,
}

---@type dap_extra.DataBreakpoint[]
local specs = {}
local next_id = 1
--- session → { states = spec id → state, generation = integer, sent = boolean }
local sessions = setmetatable({}, { __mode = 'k' })
local section_store

local function session_data(session)
	local data = sessions[session]
	if not data then
		data = { states = {}, generation = 0, sent = false }
		sessions[session] = data
	end
	return data
end

local function find(id)
	for i, spec in ipairs(specs) do
		if spec.id == id then return spec, i end
	end
end

local function all_sessions()
	local result = {}
	local function walk(list)
		for _, session in pairs(list or {}) do
			if not session.closed then result[#result + 1] = session end
			walk(session.children)
		end
	end
	local ok, dap = pcall(require, 'dap')
	if ok then walk(dap.sessions()) end
	return result
end

local function changed()
	vim.api.nvim_exec_autocmds('User', { pattern = 'DapExtraDataBreakpointsChanged', modeline = false })
	if section_store and type(section_store.changed) == 'function' then pcall(section_store.changed) end
end

local function supports(session, capability)
	return session.capabilities and session.capabilities[capability] == true
end

--- Address and size in `text`: '0x1234', '0x1234:8' or '0x1234/8'.
---@param text string
---@return string? addr, integer? bytes
function M.parse_address(text)
	if type(text) ~= 'string' then return nil end
	text = vim.trim(text)
	if text:match('^0[xX]%x+$') then return text, nil end
	local addr, size = text:match('^(0[xX]%x+)%s*[:/]%s*(%d+)$')
	if addr then
		local bytes = tonumber(size)
		if bytes and bytes > 0 then return addr, bytes end
	end
	return nil
end

--- Send every enabled, resolved spec of a session in one setDataBreakpoints.
local function sync(session)
	if session.closed or not supports(session, 'supportsDataBreakpoints') then
		return changed()
	end
	local data = session_data(session)
	local sent, breakpoints = {}, {}
	for _, spec in ipairs(specs) do
		local state = data.states[spec.id]
		if spec.enabled and state and state.dataId and not state.final then
			sent[#sent + 1] = spec.id
			breakpoints[#breakpoints + 1] = {
				dataId = state.dataId,
				accessType = spec.access,
				condition = spec.condition,
			}
		elseif state and state.dataId and not state.final then
			-- Disabled: not on the adapter any more.
			state.verified, state.adapter_id, state.hit = nil, nil, nil
		end
	end
	-- Nothing to set and nothing set before: don't bother the adapter.
	if #breakpoints == 0 and not data.sent then return changed() end
	data.sent = #breakpoints > 0
	data.generation = data.generation + 1
	local generation = data.generation
	session:request('setDataBreakpoints', { breakpoints = breakpoints }, function(err, response)
		-- A later request replaced this one.
		if sessions[session] ~= data or data.generation ~= generation then return end
		local results = (not err and response and response.breakpoints) or {}
		for i, id in ipairs(sent) do
			local state = data.states[id]
			if state then
				local result = results[i]
				if err then
					state.verified, state.message = false, tostring(err.message or err)
				elseif result then
					state.verified = result.verified ~= false
					state.message = result.message
					state.adapter_id = result.id
				else
					state.verified, state.message = false, 'not acknowledged by the adapter'
				end
			end
		end
		changed()
	end)
	changed()
end

--- Resolve a spec's dataId in a session, then send the session's set.
---@param frame_id integer? Frame to evaluate an expression in (default: the selected frame)
local function arm(session, spec, frame_id)
	local data = session_data(session)
	if not supports(session, 'supportsDataBreakpoints') then
		data.states[spec.id] = { verified = false, final = true, message = 'adapter has no data breakpoints' }
		return changed()
	end
	local args
	if spec.address and supports(session, 'supportsDataBreakpointBytes') then
		args = { name = spec.address, asAddress = true, bytes = spec.bytes }
	else
		local name = spec.target
		if spec.address then
			name = (spec.expr_for_address or config.expr_for_address)(spec.address, spec.bytes)
		end
		local frame = frame_id or (session.current_frame and session.current_frame.id)
		args = { name = name, frameId = frame }
	end
	session:request('dataBreakpointInfo', args, function(err, response)
		if sessions[session] ~= data or session.closed or find(spec.id) ~= spec then return end
		local state = { description = response and response.description }
		data.states[spec.id] = state
		if err or not response then
			state.message = err and tostring(err.message or err) or 'no response'
		elseif response.dataId == nil or response.dataId == vim.NIL then
			state.message = response.description or 'cannot watch this here'
		else
			local types = response.accessTypes
			if type(types) == 'table' and #types > 0 and not vim.tbl_contains(types, spec.access) then
				state.final = true
				state.verified = false
				state.message = "adapter can't watch " .. spec.access
			else
				state.dataId = response.dataId
			end
		end
		if not state.dataId then state.verified = false end
		sync(session)
	end)
end

local function resolved(state)
	return state and (state.dataId or state.final)
end

--- Watch `target` for `access`. Armed at once in every session, and in every
--- new one; with no session it is pending until one starts.
---@param target string An address ('0x1234', '0x1234:8', '0x1234/8') or an expression
---@param access dap_extra.DataAccess
---@param opts? { bytes?: integer, condition?: string, session?: table, expr_for_address?: fun(addr: string, bytes: integer): string }
---@return integer? id Nil when the arguments are invalid
function M.set(target, access, opts)
	opts = opts or {}
	if not ACCESS[access] then
		vim.notify('dap-extra: watch access must be read, write or readWrite, not ' .. tostring(access),
			vim.log.levels.WARN)
		return nil
	end
	target = type(target) == 'string' and vim.trim(target) or ''
	if target == '' then
		vim.notify('dap-extra: nothing to watch', vim.log.levels.WARN)
		return nil
	end
	local addr, bytes = M.parse_address(target)
	local spec = {
		id = next_id,
		target = target,
		access = access,
		address = addr,
		bytes = addr and (opts.bytes or bytes or config.default_bytes) or nil,
		condition = opts.condition ~= '' and opts.condition or nil,
		expr_for_address = opts.expr_for_address,
		enabled = true,
	}
	next_id = next_id + 1
	specs[#specs + 1] = spec
	for _, session in ipairs(opts.session and { opts.session } or all_sessions()) do
		arm(session, spec)
	end
	changed()
	return spec.id
end

--- Stop watching. Returns false if there is no such watchpoint.
function M.remove(id)
	local _, index = find(id)
	if not index then return false end
	table.remove(specs, index)
	for _, session in ipairs(all_sessions()) do
		local data = sessions[session]
		if data then
			data.states[id] = nil
			sync(session)
		end
	end
	changed()
	return true
end

--- Enable or disable (default: flip) a watchpoint. A disabled one is kept but
--- not sent to the adapter.
function M.toggle(id, enabled)
	local spec = find(id)
	if not spec then return false end
	if enabled == nil then enabled = not spec.enabled end
	spec.enabled = enabled == true
	for _, session in ipairs(all_sessions()) do
		if spec.enabled and not resolved(session_data(session).states[id]) then
			arm(session, spec)
		else
			sync(session)
		end
	end
	changed()
	return true
end

--- Change a watchpoint's condition (nil or '' removes it).
function M.set_condition(id, condition)
	local spec = find(id)
	if not spec then return false end
	spec.condition = condition ~= '' and condition or nil
	for _, session in ipairs(all_sessions()) do sync(session) end
	changed()
	return true
end

--- Remove every watchpoint.
function M.clear()
	specs = {}
	for _, session in ipairs(all_sessions()) do
		local data = sessions[session]
		if data then
			data.states = {}
			sync(session)
		end
	end
	changed()
end

local function copy(spec, session)
	local item = {
		id = spec.id,
		target = spec.target,
		access = spec.access,
		address = spec.address,
		bytes = spec.bytes,
		condition = spec.condition,
		enabled = spec.enabled,
	}
	local data = session and sessions[session]
	local state = data and data.states[spec.id]
	item.state = state and vim.deepcopy(state) or nil
	return item
end

--- One watchpoint, with its state in `session` (default: the current one).
---@return (dap_extra.DataBreakpoint|{ state: dap_extra.DataBreakpointState? })?
function M.get(id, session)
	local spec = find(id)
	if not spec then return nil end
	return copy(spec, session or require('dap').session())
end

--- Every watchpoint in order, with its state in `session` (default: the
--- current one; nil state when it has none there).
---@return (dap_extra.DataBreakpoint|{ state: dap_extra.DataBreakpointState? })[]
function M.list(session)
	session = session or require('dap').session()
	return vim.tbl_map(function(spec) return copy(spec, session) end, specs)
end

--- Short text for a watchpoint: 'write  0x7ffe1234 (4 bytes)'.
function M.format(item)
	local text = LABEL[item.access] .. '  ' .. item.target
	if item.address then text = text .. string.format(' (%d bytes)', item.bytes) end
	if item.condition then text = text .. '  if ' .. item.condition end
	return text
end

--- Text to watch at the cursor: the visual selection (leaving visual mode),
--- else the C expression under the cursor. Nil when empty.
---@return string?
function M.target_at_cursor()
	local mode = vim.fn.mode()
	local text
	if mode == 'v' or mode == 'V' or mode == '\22' then
		local lines = vim.fn.getregion(vim.fn.getpos('v'), vim.fn.getpos('.'), { type = mode })
		text = table.concat(vim.tbl_map(vim.trim, lines), ' ')
		vim.api.nvim_feedkeys(vim.keycode('<Esc>'), 'nx', false)
	else
		text = vim.fn.expand('<cexpr>')
	end
	text = vim.trim(text or '')
	return text ~= '' and text or nil
end

--- A function for a keymap (normal and visual mode): watches
--- `target_at_cursor()` for `access`.
---@param access dap_extra.DataAccess
---@param opts? table Passed to `set`
---@return fun(): integer?
function M.watch(access, opts)
	return function()
		local target = M.target_at_cursor()
		if not target then
			vim.notify('dap-extra: nothing to watch under the cursor', vim.log.levels.INFO)
			return nil
		end
		return M.set(target, access, opts)
	end
end

M.watch_write = M.watch('write')
M.watch_read = M.watch('read')
M.watch_access = M.watch('readWrite')

local function ask_bytes(target, access, opts, done)
	local _, parsed = M.parse_address(target)
	vim.ui.input({ prompt = 'Bytes to watch: ', default = tostring(parsed or config.default_bytes) }, function(input)
		if input == nil or input == '' then return end
		local bytes = tonumber(input)
		if not bytes or bytes < 1 or bytes % 1 ~= 0 then
			vim.notify('dap-extra: expected a positive whole number of bytes', vim.log.levels.WARN)
			return
		end
		done(M.set(target, access, vim.tbl_extend('force', opts, { bytes = bytes })))
	end)
end

--- Set a watchpoint, asking for the size first when `opts.ask_bytes` is set
--- and `target` is an address.
local function set_with(target, access, opts, done)
	done = done or function() end
	if opts.ask_bytes and M.parse_address(target) then
		local set_opts = vim.tbl_extend('force', opts, { ask_bytes = nil })
		return ask_bytes(target, access, set_opts, done)
	end
	done(M.set(target, access, vim.tbl_extend('force', opts, { ask_bytes = nil })))
end

--- Ask what to watch (default: `target_at_cursor()`), then `set` it.
--- `opts.ask_bytes` also asks for the size of an address.
---@param access dap_extra.DataAccess
---@param opts? table Passed to `set`, plus `ask_bytes`
---@param done? fun(id: integer?)
function M.prompt(access, opts, done)
	opts = opts or {}
	if not ACCESS[access] then return M.set(nil, access) end
	vim.ui.input({ prompt = 'Watch ' .. LABEL[access] .. ': ', default = M.target_at_cursor() or '' }, function(input)
		if input == nil or vim.trim(input) == '' then return end
		set_with(input, access, opts, done)
	end)
end

local function entry_message(item)
	local state = item.state
	if not state then return nil end
	if state.message then return state.message end
	if state.verified == false then return 'not verified by the adapter' end
end

--- Pick a watchpoint with vim.ui.select, then toggle, remove or edit it.
function M.pick()
	local items = M.list()
	if #items == 0 then
		vim.notify('No watchpoints', vim.log.levels.INFO)
		return
	end
	vim.ui.select(items, {
		prompt = 'Watchpoints',
		format_item = function(item)
			local flag = item.enabled and '[x]' or '[ ]'
			local message = entry_message(item)
			return flag .. ' ' .. M.format(item) .. (message and ('  (' .. message .. ')') or '')
		end,
	}, function(item)
		if not item then return end
		local actions = { item.enabled and 'Disable' or 'Enable', 'Remove', 'Edit condition' }
		vim.ui.select(actions, { prompt = M.format(item) }, function(action)
			if action == 'Remove' then
				M.remove(item.id)
			elseif action == 'Edit condition' then
				M.edit_condition(item.id)
			elseif action then
				M.toggle(item.id)
			end
		end)
	end)
end

--- Ask for a watchpoint's condition.
function M.edit_condition(id)
	local spec = find(id)
	if not spec then return end
	vim.ui.input({ prompt = 'Watchpoint condition: ', default = spec.condition or '' }, function(input)
		if input ~= nil then M.set_condition(id, input) end
	end)
end

--- Entries for the dap-ui fork's Breakpoints pane.
local function section_entries()
	return vim.tbl_map(function(item)
		local state = item.state
		local detail = state and state.description
		if not state then
			detail = require('dap').session() and 'resolving...' or 'pending: armed when a session starts'
		elseif detail == item.target then
			detail = nil
		end
		return {
			id = item.id,
			text = M.format(item),
			detail = detail,
			active = item.enabled,
			verified = state and state.verified,
			message = entry_message(item),
			current = state and state.hit or nil,
		}
	end, M.list())
end

--- Arm every spec in a new session.
function M.on_initialized(session)
	sessions[session] = nil
	for _, spec in ipairs(specs) do
		if spec.enabled then arm(session, spec) end
	end
	changed()
end

local function report_hits(session, body)
	local data = sessions[session]
	if not data then return end
	local wanted = {}
	for _, id in ipairs(body.hitBreakpointIds or {}) do wanted[id] = true end
	local hits = {}
	for _, spec in ipairs(specs) do
		local state = data.states[spec.id]
		if state then
			state.hit = (state.adapter_id ~= nil and wanted[state.adapter_id]) or nil
			if state.hit then hits[#hits + 1] = spec end
		end
	end
	if not config.notify_hits or body.reason ~= 'data breakpoint' then return end
	if #hits == 0 then
		vim.notify('Watchpoint hit' .. (body.description and (': ' .. body.description) or ''), vim.log.levels.INFO)
	end
	for _, spec in ipairs(hits) do
		vim.notify(string.format('Watchpoint hit: %s (%s)', spec.target, spec.access), vim.log.levels.INFO)
	end
end

--- Report hits, and retry specs that are unresolved in this session (a local
--- resolves once the program stops in its scope).
function M.on_stopped(session, body)
	body = body or {}
	report_hits(session, body)
	local data = sessions[session]
	local retry = {}
	for _, spec in ipairs(specs) do
		if spec.enabled and not resolved(data and data.states[spec.id]) then retry[#retry + 1] = spec end
	end
	if #retry > 0 and supports(session, 'supportsDataBreakpoints') then
		local function arm_all(frame_id)
			for _, spec in ipairs(retry) do arm(session, spec, frame_id) end
		end
		-- nvim-dap selects the new frame later; evaluate in the stopped thread's top frame.
		if body.threadId then
			session:request('stackTrace', { threadId = body.threadId, startFrame = 0, levels = 1 }, function(err, response)
				local frame = not err and response and (response.stackFrames or {})[1]
				arm_all(frame and frame.id)
			end)
		else
			arm_all()
		end
	end
	changed()
end

--- Forget a finished session's state; the specs are kept.
function M.on_ended(session)
	if sessions[session] then
		sessions[session] = nil
		changed()
	end
end

local function on_continued(session)
	local data = sessions[session]
	if not data then return end
	local any = false
	for _, state in pairs(data.states) do
		if state.hit then state.hit, any = nil, true end
	end
	if any then changed() end
end

local function define_commands()
	local function command(name, access, desc)
		vim.api.nvim_create_user_command(name, function(args)
			local target = vim.trim(args.args)
			local opts = { ask_bytes = args.bang }
			if target == '' then return M.prompt(access, opts) end
			set_with(target, access, opts)
		end, { nargs = '*', bang = true, complete = 'expression', desc = desc })
	end
	command('DapWatchWrite', 'write', 'Stop when an address or expression is written (! asks for the size)')
	command('DapWatchRead', 'read', 'Stop when an address or expression is read (! asks for the size)')
	command('DapWatchAccess', 'readWrite', 'Stop when an address or expression is read or written (! asks for the size)')
	vim.api.nvim_create_user_command('DapWatchClear', function() M.clear() end, { desc = 'Remove every watchpoint' })
	vim.api.nvim_create_user_command('DapWatchList', function() M.pick() end,
		{ desc = 'List watchpoints: toggle, remove or edit one' })
end

local function remove_listeners(dap)
	for _, when in ipairs({ 'before', 'after' }) do
		for _, event in pairs(dap.listeners[when]) do event[KEY] = nil end
	end
end

--- Install the listeners and commands, and register the Breakpoints pane
--- section when the dap-ui fork provides one. Repeated calls replace the
--- earlier setup. `opts = false` turns the feature off (watchpoints already
--- set are kept but no longer re-armed).
---@param opts? false|{ default_bytes?: integer, expr_for_address?: fun(addr: string, bytes: integer): string, notify_hits?: boolean }
function M.setup(opts)
	local dap = require('dap')
	remove_listeners(dap)
	if opts == false then
		if section_store then pcall(section_store.remove_section, SECTION) end
		section_store = nil
		for _, name in ipairs({ 'DapWatchWrite', 'DapWatchRead', 'DapWatchAccess', 'DapWatchClear', 'DapWatchList' }) do
			pcall(vim.api.nvim_del_user_command, name)
		end
		return
	end
	config = vim.tbl_extend('force', config, opts or {})
	dap.listeners.after.event_initialized[KEY] = M.on_initialized
	dap.listeners.after.event_stopped[KEY] = M.on_stopped
	dap.listeners.after.event_continued[KEY] = on_continued
	dap.listeners.after.continue[KEY] = on_continued
	dap.listeners.after.event_terminated[KEY] = M.on_ended
	dap.listeners.after.event_exited[KEY] = M.on_ended
	dap.listeners.after.disconnect[KEY] = M.on_ended
	define_commands()
	local ok, store = pcall(require, 'dapui.breakpoints')
	if ok and type(store) == 'table' and type(store.add_section) == 'function' then
		section_store = store
		store.add_section(SECTION, {
			title = 'Data breakpoints',
			list = section_entries,
			remove = M.remove,
			toggle = M.toggle,
			edit = M.edit_condition,
		})
	end
end

return M
