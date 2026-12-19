--!strict
-- Host half for tern-colab: defines the `tern-colab.sessions` block for
-- inspecting Google Colab sessions, compute units, and launching SSH panes.
--
-- Keys:
--   ↑/↓ or j/k : move selection
--   Home/End   : jump to first/last
--   Enter / o  : open SSH pane for selected session (Enter confirms active prompt)
--   n          : provision a new Colab runtime & open SSH
--   e          : provision an ephemeral runtime & open SSH; stops when its pane closes
--   x / Backspace : confirm stop/unassign selected session
--   X          : confirm stop all active sessions
--   b          : open selected session in Colab browser
--   K          : confirm restart kernel for selected named session
--   i          : toggle selected-session inspector
--   1 / 2 / 3  : filter All / Named / Untracked
--   r          : refresh sessions & compute units
--   c          : copy ~/.ssh/config ProxyCommand snippet

local colab = require("./lib/colab")
local ui = tern.ui

local POLL_MS = 60 * 1000
local SYNC_MS = 2500
local CMD_TIMEOUT_MS = 25 * 1000
local BATCH_CONCURRENCY = 2
local DOCS_URL = "https://github.com/googlecolab/google-colab-cli"

type Problem = {
	kind: string,
	title: string,
	detail: string,
}

type LeakedItem = {
	pane_key: string,
	entry: colab.EphemeralEntry,
}

type State = {
	cx: BlockCx,
	bin: string?,
	py_bin: string?,
	sessions: { colab.SessionInfo }?,
	usage: colab.UsageInfo?,
	cursor: string?,
	filter: colab.FilterTab,
	show_inspector: boolean,
	confirm: colab.ConfirmAction?,
	leaked: { LeakedItem },
	ephemeral_names: { [string]: boolean },
	last_mutation_key: string,
	loading: boolean,
	pending_refresh: boolean,
	action_msg: string?,
	fetched: number?,
	problem: Problem?,
	timer: TimerHandle?,
	sync_timer: TimerHandle?,
	retry_timers: { TimerHandle },
	stopped: boolean,
}

local running: { [number]: State } = {}

local latest_usage: colab.UsageInfo? = nil
local latest_sessions: { colab.SessionInfo }? = nil
local latest_problem_kind: string? = nil

local function save_snapshot(state: State)
	local payload: colab.WidgetSnapshot = {
		bin = state.bin,
		usage = state.usage,
		sessions = state.sessions,
		fetched = state.fetched,
		problem_kind = if state.problem then state.problem.kind else nil,
	}
	pcall(tern.kv.set, colab.KV.snapshot, payload)
end

local function load_snapshot(): (string?, { colab.SessionInfo }?, colab.UsageInfo?, number?, string?)
	local ok, snap = pcall(tern.kv.get, colab.KV.snapshot)
	if not ok or type(snap) ~= "table" then
		return nil, nil, nil, nil, nil
	end

	local bin: string? = if type(snap.bin) == "string" and snap.bin ~= "" then snap.bin else nil
	local fetched: number? = if type(snap.fetched) == "number" then snap.fetched else nil
	local problem_kind: string? = if type(snap.problem_kind) == "string" and snap.problem_kind ~= "" then snap.problem_kind else nil

	local usage: colab.UsageInfo? = nil
	if type(snap.usage) == "table"
		and type(snap.usage.balance) == "string"
		and type(snap.usage.rate) == "string"
		and type(snap.usage.assignments) == "string"
	then
		usage = {
			balance = snap.usage.balance,
			rate = snap.usage.rate,
			assignments = snap.usage.assignments,
		}
	end

	local sessions: { colab.SessionInfo }? = nil
	if type(snap.sessions) == "table" then
		local list: { colab.SessionInfo } = {}
		for _, item in snap.sessions :: { any } do
			if type(item) == "table" and type(item.key) == "string" and type(item.name) == "string" then
				local orphaned = item.orphaned == true
				local kind: colab.SessionKind = if orphaned
					then "orphaned"
					elseif item.kind == "ephemeral" then "ephemeral"
					else "named"
				local status: colab.RuntimeStatus = if item.status == "IDLE"
					then "IDLE"
					elseif item.status == "BUSY" then "BUSY"
					else "UNKNOWN"
				table.insert(list, {
					key = item.key,
					name = item.name,
					endpoint = if type(item.endpoint) == "string" then item.endpoint else "",
					hardware = if type(item.hardware) == "string" then item.hardware else "",
					shape = if type(item.shape) == "string" then item.shape else "",
					variant = if type(item.variant) == "string" then item.variant else "",
					orphaned = orphaned,
					kind = kind,
					status = status,
					running = if type(item.running) == "string" then item.running else nil,
					last_exec = if type(item.last_exec) == "string" then item.last_exec else nil,
				})
			end
		end
		sessions = list
	end

	return bin, sessions, usage, fetched, problem_kind
end

local function load_ephemeral_state(): ({ [string]: boolean }, { LeakedItem })
	local names: { [string]: boolean } = {}
	local leaked: { LeakedItem } = {}
	local ok, raw = pcall(tern.kv.get, colab.KV.ephemeral_panes)
	if not ok or type(raw) ~= "table" then
		return names, leaked
	end
	for pane_key, val in pairs(raw :: { [any]: any }) do
		if type(pane_key) == "string" and type(val) == "table" and type(val.session) == "string" and val.session ~= "" then
			local status = val.status
			local entry: colab.EphemeralEntry = {
				session = val.session,
				window_key = if type(val.window_key) == "string" then val.window_key else "",
				created_at = if type(val.created_at) == "number" then val.created_at else 0,
				status = if status == "stopping"
					then "stopping"
					elseif status == "leaked" then "leaked"
					else "active",
			}
			if entry.status == "leaked" then
				table.insert(leaked, { pane_key = pane_key, entry = entry })
			else
				names[entry.session] = true
			end
		end
	end
	table.sort(leaked, function(a: LeakedItem, b: LeakedItem): boolean
		if a.entry.created_at ~= b.entry.created_at then
			return a.entry.created_at < b.entry.created_at
		end
		return a.pane_key < b.pane_key
	end)
	return names, leaked
end

local function remove_ephemeral_entry(pane_key: string)
	local ok, raw = pcall(tern.kv.get, colab.KV.ephemeral_panes)
	if not ok or type(raw) ~= "table" then
		return
	end
	local copy: { [string]: any } = {}
	for k, v in pairs(raw :: { [any]: any }) do
		if tostring(k) ~= pane_key then
			copy[tostring(k)] = v
		end
	end
	pcall(tern.kv.set, colab.KV.ephemeral_panes, if next(copy) ~= nil then copy else nil)
end

local function remove_ephemeral_by_session(session_name: string)
	local ok, raw = pcall(tern.kv.get, colab.KV.ephemeral_panes)
	if not ok or type(raw) ~= "table" then
		return
	end
	local copy: { [string]: any } = {}
	local changed = false
	for k, v in pairs(raw :: { [any]: any }) do
		if type(v) == "table" and v.session == session_name then
			changed = true
		else
			copy[tostring(k)] = v
		end
	end
	if changed then
		pcall(tern.kv.set, colab.KV.ephemeral_panes, if next(copy) ~= nil then copy else nil)
	end
end

local function read_mutation_key(): string
	local ok, mut = pcall(tern.kv.get, colab.KV.mutation)
	if ok then
		return colab.mutation_key(mut)
	end
	return ""
end

local function bump_mutation(state: State?, op: string, target: string?)
	local ok, prev = pcall(tern.kv.get, colab.KV.mutation)
	local next_mut = colab.next_mutation(if ok then prev else nil, op, target, os.time())
	pcall(tern.kv.set, colab.KV.mutation, next_mut)
	if state then
		state.last_mutation_key = colab.mutation_key(next_mut)
	end
end

local function update_widget_state(state: State)
	latest_usage = state.usage
	latest_sessions = state.sessions
	latest_problem_kind = if state.problem then state.problem.kind else nil
	pcall(tern.chrome.refresh)
end

local function is_alive(state: State): boolean
	if state.stopped or running[state.cx.pane] ~= state then
		return false
	end
	for _, pane in tern.pane.list() do
		if pane.pane == state.cx.pane then
			return true
		end
	end
	return false
end

local function retire(state: State)
	state.stopped = true
	if state.timer then
		state.timer:cancel()
		state.timer = nil
	end
	if state.sync_timer then
		state.sync_timer:cancel()
		state.sync_timer = nil
	end
	for _, t in state.retry_timers do
		t:cancel()
	end
	table.clear(state.retry_timers)
	if running[state.cx.pane] == state then
		running[state.cx.pane] = nil
	end
end

local function visible_sessions(state: State): { colab.SessionInfo }
	if not state.sessions then
		return {}
	end
	return colab.filter_sessions(state.sessions, state.filter)
end

local function find_session_by_key(state: State, key: string?): colab.SessionInfo?
	if not key or not state.sessions then
		return nil
	end
	for _, s in state.sessions do
		if s.key == key then
			return s
		end
	end
	return nil
end

local function selected_session(state: State): colab.SessionInfo?
	local list = visible_sessions(state)
	if #list == 0 then
		return nil
	end
	if state.cursor then
		for _, s in list do
			if s.key == state.cursor then
				return s
			end
		end
	end
	return list[1]
end

local function index_of(state: State): number
	local list = visible_sessions(state)
	if #list == 0 then
		return 1
	end
	if state.cursor then
		for i, s in list do
			if s.key == state.cursor then
				return i
			end
		end
	end
	return 1
end

local function move_cursor(state: State, to: number)
	local list = visible_sessions(state)
	if #list == 0 then
		state.cursor = nil
		return
	end
	local idx = math.clamp(to, 1, #list)
	local next_key = list[idx].key
	if next_key ~= state.cursor then
		state.confirm = nil
	end
	state.cursor = next_key
end

local function session_matches_target(live: colab.SessionInfo, target: colab.SessionInfo): boolean
	if live.key ~= target.key then
		return false
	end
	if target.endpoint ~= "" and live.endpoint ~= target.endpoint then
		return false
	end
	return true
end

local function reconcile_confirm(state: State)
	local c = state.confirm
	if not c then
		return
	end
	local sessions = state.sessions or {}
	if c.kind == "stop_one" then
		local found = find_session_by_key(state, c.session.key)
		if not found or not session_matches_target(found, c.session) then
			state.confirm = nil
		end
	elseif c.kind == "restart_kernel" then
		local found = find_session_by_key(state, c.session.key)
		if not found or found.orphaned or not session_matches_target(found, c.session) then
			state.confirm = nil
		end
	elseif c.kind == "stop_orphans" then
		local live_by_key: { [string]: colab.SessionInfo } = {}
		for _, s in sessions do
			if s.orphaned then
				live_by_key[s.key] = s
			end
		end
		local remaining: { colab.SessionInfo } = {}
		for _, t in c.targets do
			local live = live_by_key[t.key]
			if live and session_matches_target(live, t) then
				table.insert(remaining, live)
			end
		end
		if #remaining == 0 then
			state.confirm = nil
		else
			state.confirm = { kind = "stop_orphans", targets = remaining }
		end
	elseif c.kind == "stop_all" then
		local live_by_key: { [string]: colab.SessionInfo } = {}
		for _, s in sessions do
			live_by_key[s.key] = s
		end
		local remaining: { colab.SessionInfo } = {}
		for _, t in c.targets do
			local live = live_by_key[t.key]
			if live and session_matches_target(live, t) then
				table.insert(remaining, live)
			end
		end
		if #remaining == 0 then
			state.confirm = nil
		else
			state.confirm = { kind = "stop_all", targets = remaining }
		end
	end
end

local function run_colab(bin: string, args: { string }, timeout_ms: number?, cb: (ProcessResult) -> ())
	local argv = { bin }
	for _, a in args do
		table.insert(argv, a)
	end
	local ok = pcall(function()
		tern.process.run(argv, {
			stdin = "",
			timeout_ms = timeout_ms or CMD_TIMEOUT_MS,
			env = {
				NO_COLOR = "1",
				CLICOLOR = "0",
			},
		}, function(result: ProcessResult)
			cb(result)
		end)
	end)
	if not ok then
		cb({
			status = -1,
			stdout = "",
			stderr = "Failed to spawn " .. bin,
			timed_out = false,
		})
	end
end

local function run_spec(bin: string, spec: colab.CommandSpec, cb: (ProcessResult) -> ())
	if spec.kind == "cli" then
		run_colab(bin, spec.args, spec.timeout_ms, cb)
		return
	end
	local ok = pcall(function()
		tern.process.run(spec.args, {
			stdin = "",
			timeout_ms = spec.timeout_ms,
			env = {
				NO_COLOR = "1",
				CLICOLOR = "0",
			},
		}, function(result: ProcessResult)
			cb(result)
		end)
	end)
	if not ok then
		cb({
			status = -1,
			stdout = "",
			stderr = "Failed to spawn " .. (spec.args[1] or "python"),
			timed_out = false,
		})
	end
end

local function is_import_error(res: ProcessResult): boolean
	local lower = string.lower(res.stderr .. "\n" .. res.stdout)
	return string.find(lower, "modulenotfounderror", 1, true) ~= nil
		or string.find(lower, "importerror", 1, true) ~= nil
end

local function safe_exists(path: string): boolean
	local ok, exists = pcall(tern.fs.exists, path)
	return ok and exists == true
end

local function verify_help(cand: string, cb: (boolean) -> ())
	local spawned = pcall(function()
		tern.process.run({ cand, "--help" }, {
			stdin = "",
			timeout_ms = 5000,
			env = {
				NO_COLOR = "1",
				CLICOLOR = "0",
				TERM = "dumb",
			},
		}, function(res: ProcessResult)
			cb(res.status == 0)
		end)
	end)
	if not spawned then
		cb(false)
	end
end

local function verify_python(cand: string, cb: (boolean) -> ())
	local spawned = pcall(function()
		tern.process.run({ cand, "-c", "import colab_cli.client" }, {
			stdin = "",
			timeout_ms = 5000,
			env = {
				NO_COLOR = "1",
				CLICOLOR = "0",
			},
		}, function(res: ProcessResult)
			cb(res.status == 0)
		end)
	end)
	if not spawned then
		cb(false)
	end
end

local function probe_shell_fallback(cb: (string?) -> ())
	local cmd: { string }
	if tern.runtime.os == "windows" then
		cmd = { "where.exe", "colab" }
	else
		local env_shell = tern.getenv("SHELL")
		local shell: string = if env_shell and env_shell ~= "" then env_shell else "/bin/zsh"
		cmd = { shell, "-lc", "command -v colab" }
	end
	local spawned = pcall(function()
		tern.process.run(cmd, {
			stdin = "",
			timeout_ms = 5000,
			env = { NO_COLOR = "1" },
		}, function(res: ProcessResult)
			if res.status ~= 0 then
				cb(nil)
				return
			end
			local resolved = colab.first_line(res.stdout)
			if resolved == "" or (colab.is_absolute_path(resolved) and not safe_exists(resolved)) then
				cb(nil)
				return
			end
			verify_help(resolved, function(ok: boolean)
				cb(if ok then resolved else nil)
			end)
		end)
	end)
	if not spawned then
		cb(nil)
	end
end

local function probe_bin(cb: (string?) -> ())
	local candidates = colab.candidate_bins(tern.getenv, tern.plugin.dir)
	local ok_kv, cached = pcall(tern.kv.get, colab.KV.resolved_bin)
	if ok_kv and type(cached) == "string" and cached ~= "" then
		local override = tern.getenv("TERN_COLAB_BIN")
		local insert_at = if override and override ~= "" then 2 else 1
		if not table.find(candidates, cached) then
			table.insert(candidates, insert_at, cached)
		end
	end

	local function finish(found: string?)
		if found then
			pcall(tern.kv.set, colab.KV.resolved_bin, found)
		end
		cb(found)
	end

	local function try_next(i: number)
		if i > #candidates then
			probe_shell_fallback(finish)
			return
		end
		local cand = candidates[i]
		if colab.is_absolute_path(cand) and not safe_exists(cand) then
			try_next(i + 1)
			return
		end
		verify_help(cand, function(ok: boolean)
			if ok then
				finish(cand)
			else
				try_next(i + 1)
			end
		end)
	end
	try_next(1)
end

local function probe_python(colab_bin: string?, cb: (string?) -> ())
	local shebang: string? = nil
	if tern.runtime.os ~= "windows" and colab_bin and colab.is_absolute_path(colab_bin) then
		local ok_read, bytes = pcall(tern.fs.read, colab_bin, 512)
		if ok_read and type(bytes) == "string" then
			shebang = bytes
		end
	end

	local candidates = colab.candidate_pythons(colab_bin, tern.getenv, tern.runtime.os, shebang)
	local ok_kv, cached = pcall(tern.kv.get, colab.KV.resolved_python)
	if ok_kv and type(cached) == "string" and cached ~= "" then
		local override = tern.getenv("TERN_COLAB_PYTHON")
		local insert_at = if override and override ~= "" then 2 else 1
		if not table.find(candidates, cached) then
			table.insert(candidates, insert_at, cached)
		end
	end

	local function finish(found: string?)
		if found then
			pcall(tern.kv.set, colab.KV.resolved_python, found)
		end
		cb(found)
	end

	local function try_next(i: number)
		if i > #candidates then
			finish(nil)
			return
		end
		local cand = candidates[i]
		if colab.is_absolute_path(cand) and not safe_exists(cand) then
			try_next(i + 1)
			return
		end
		verify_python(cand, function(ok: boolean)
			if ok then
				finish(cand)
			else
				try_next(i + 1)
			end
		end)
	end
	try_next(1)
end

local function ensure_python(state: State, cb: (string?) -> ())
	if state.py_bin and state.py_bin ~= "" then
		cb(state.py_bin)
		return
	end
	probe_python(state.bin, function(found: string?)
		if found then
			state.py_bin = found
		end
		cb(found)
	end)
end

local function make_problem(kind: string, detail: string): Problem
	if kind == "missing" then
		return {
			kind = "missing",
			title = "google-colab-cli (`colab`) not found",
			detail = "Install with: uv tool install google-colab-cli (or set TERN_COLAB_BIN)",
		}
	elseif kind == "auth" then
		local hint = "Run `colab usage` or `colab new` in a terminal once to finish OAuth sign-in."
		return {
			kind = "auth",
			title = "Google Colab authentication required",
			detail = if detail ~= "" then detail .. " — " .. hint else hint,
		}
	elseif kind == "key" then
		local hint = "Run `ssh-keygen -t ed25519` (Colab rejects id_rsa)."
		return {
			kind = "key",
			title = "Ed25519/ECDSA SSH key missing",
			detail = if detail ~= "" then detail .. " — " .. hint else hint,
		}
	elseif kind == "network" then
		local hint = "Check your proxy/VPN connection and retry."
		return {
			kind = "network",
			title = "Network / TLS error querying Google Colab",
			detail = if detail ~= "" then detail .. " — " .. hint else hint,
		}
	end
	return {
		kind = kind,
		title = "Could not query Google Colab",
		detail = detail,
	}
end

local function refresh(state: State)
	if not is_alive(state) then
		return
	end
	if state.loading then
		state.pending_refresh = true
		return
	end
	state.loading = true
	state.pending_refresh = false
	state.cx:render()

	local function fetch_with_bin(bin: string)
		local sess_res: ProcessResult? = nil
		local usage_res: ProcessResult? = nil
		local status_res: ProcessResult? = nil
		local status_requested = false
		local base_pending = 2

		local function finalize()
			if not is_alive(state) then
				return
			end
			state.loading = false

			local eph_names, leaked = load_ephemeral_state()
			state.ephemeral_names = eph_names
			state.leaked = leaked

			local sr = sess_res
			local ur = usage_res
			local outcome = colab.reconcile_refresh({
				sess_ok = sr ~= nil and sr.status == 0,
				sess_stdout = if sr then sr.stdout else "",
				sess_stderr = if sr then sr.stderr else "",
				sess_status = if sr then sr.status else -1,
				sess_timed_out = sr ~= nil and sr.timed_out,
				usage_ok = ur ~= nil and ur.status == 0,
				usage_stdout = if ur then ur.stdout else "",
				usage_stderr = if ur then ur.stderr else nil,
				usage_err_status = if ur and ur.status ~= 0 then ur.status else nil,
				usage_timed_out = ur ~= nil and ur.timed_out,
				status_ok = status_res ~= nil and status_res.status == 0,
				status_stdout = if status_res then status_res.stdout else nil,
				prev_sessions = state.sessions,
				prev_usage = state.usage,
				ephemeral_names = eph_names,
			})

			state.sessions = outcome.sessions
			state.usage = outcome.usage
			if outcome.updated_sessions then
				state.fetched = os.time()
				if outcome.sessions ~= nil and outcome.problem_kind == nil and #leaked > 0 then
					local active_names: { [string]: boolean } = {}
					for _, s in outcome.sessions do
						if not s.orphaned then
							active_names[s.name] = true
						end
					end
					local pruned = false
					for _, item in leaked do
						if not active_names[item.entry.session] then
							remove_ephemeral_entry(item.pane_key)
							pruned = true
						end
					end
					if pruned then
						state.ephemeral_names, state.leaked = load_ephemeral_state()
					end
				end
				local sel = selected_session(state)
				state.cursor = if sel then sel.key else nil
			end
			if outcome.problem_kind then
				state.problem = make_problem(outcome.problem_kind, outcome.problem_detail or "")
			else
				state.problem = nil
			end
			reconcile_confirm(state)
			update_widget_state(state)

			if state.sessions or state.usage or state.problem then
				save_snapshot(state)
			end
			state.cx:render()
			if state.pending_refresh and is_alive(state) then
				state.pending_refresh = false
				refresh(state)
			end
		end

		local function maybe_finish()
			if base_pending > 0 then
				return
			end
			if status_requested and status_res == nil then
				return
			end
			finalize()
		end

		local function run_readonly(args: { string }, cb: (ProcessResult) -> ())
			run_colab(bin, args, CMD_TIMEOUT_MS, function(res: ProcessResult)
				if not is_alive(state) then
					return
				end
				if res.status ~= 0 then
					local kind = colab.classify_error(res.status, res.stderr, res.stdout, res.timed_out)
					if kind == "network" then
						local t: TimerHandle? = nil
						t = tern.timer(800, function()
							if t then
								local idx = table.find(state.retry_timers, t)
								if idx then
									table.remove(state.retry_timers, idx)
								end
							end
							if not is_alive(state) then
								return
							end
							run_colab(bin, args, CMD_TIMEOUT_MS, cb)
						end)
						if t then
							table.insert(state.retry_timers, t)
						end
						return
					end
				end
				cb(res)
			end)
		end

		run_readonly({ "sessions" }, function(res: ProcessResult)
			sess_res = res
			base_pending -= 1
			if res.status == 0 and is_alive(state) then
				local parsed = colab.parse_sessions(res.stdout)
				local has_named = false
				for _, s in parsed do
					if not s.orphaned then
						has_named = true
						break
					end
				end
				if has_named then
					status_requested = true
					run_colab(bin, { "status" }, CMD_TIMEOUT_MS, function(st_res: ProcessResult)
						status_res = st_res
						maybe_finish()
					end)
					return
				end
			end
			maybe_finish()
		end)

		run_readonly({ "usage" }, function(res: ProcessResult)
			usage_res = res
			base_pending -= 1
			maybe_finish()
		end)
	end

	if state.bin then
		fetch_with_bin(state.bin)
	else
		probe_bin(function(found: string?)
			if not is_alive(state) then
				return
			end
			if not found then
				state.loading = false
				state.problem = make_problem("missing", "colab not on PATH or ~/.local/bin")
				update_widget_state(state)
				save_snapshot(state)
				state.cx:render()
				return
			end
			state.bin = found
			fetch_with_bin(found)
		end)
	end
end

local function schedule_poll(state: State)
	if state.timer then
		state.timer:cancel()
		state.timer = nil
	end
	state.timer = tern.timer(POLL_MS, function()
		state.timer = nil
		if not is_alive(state) then
			retire(state)
			return
		end
		refresh(state)
		schedule_poll(state)
	end)
end

local function maps_equal(a: { [string]: boolean }, b: { [string]: boolean }): boolean
	for k in pairs(a) do
		if not b[k] then
			return false
		end
	end
	for k in pairs(b) do
		if not a[k] then
			return false
		end
	end
	return true
end

local function leaked_equal(a: { LeakedItem }, b: { LeakedItem }): boolean
	if #a ~= #b then
		return false
	end
	for i = 1, #a do
		if a[i].pane_key ~= b[i].pane_key or a[i].entry.session ~= b[i].entry.session then
			return false
		end
	end
	return true
end

local function schedule_sync(state: State)
	if state.sync_timer then
		state.sync_timer:cancel()
		state.sync_timer = nil
	end
	state.sync_timer = tern.timer(SYNC_MS, function()
		state.sync_timer = nil
		if not is_alive(state) then
			retire(state)
			return
		end
		local key = read_mutation_key()
		if key ~= state.last_mutation_key then
			state.last_mutation_key = key
			refresh(state)
		else
			local eph_names, leaked = load_ephemeral_state()
			local changed = not leaked_equal(state.leaked, leaked)
			if not maps_equal(state.ephemeral_names, eph_names) then
				state.ephemeral_names = eph_names
				if state.sessions then
					state.sessions = colab.merge_sessions(state.sessions, nil, eph_names)
				end
				changed = true
			end
			if changed then
				state.leaked = leaked
				state.cx:render()
			end
		end
		schedule_sync(state)
	end)
end

local function open_browser(state: State, s: colab.SessionInfo?, cx: BlockCx)
	if not s then
		cx:toast("info", "No session selected", nil)
		return
	end
	local url = colab.build_colab_url(s.endpoint)
	if not url then
		cx:toast("error", "No valid endpoint for Colab browser URL", s.name)
		return
	end
	cx:open(url)
end

local function connect_session(s: colab.SessionInfo?, cx: BlockCx)
	if not s then
		cx:open("colab-ssh://new")
		return
	end
	if s.orphaned then
		cx:toast(
			"error",
			"Session has no local name (`?`)",
			"Provision a named session with `n` to manage & SSH directly."
		)
		return
	end
	cx:open("colab-ssh://connect?session=" .. colab.url_encode(s.name))
end

local function stop_one_session(
	state: State,
	bin: string,
	s: colab.SessionInfo,
	py_bin: string?,
	cb: (ok: boolean, detail: string?, missing_py: boolean) -> (),
	allow_retry: boolean?
)
	local can_retry = allow_retry ~= false
	local spec, spec_err = colab.build_stop_spec(s, py_bin)
	if not spec then
		cb(false, spec_err or "cannot stop session", s.orphaned and (not py_bin or py_bin == ""))
		return
	end
	run_spec(bin, spec, function(res: ProcessResult)
		if res.status == 0 then
			if not s.orphaned then
				remove_ephemeral_by_session(s.name)
			end
			cb(true, nil, false)
			return
		end
		if spec.kind == "python" and is_import_error(res) then
			pcall(tern.kv.set, colab.KV.resolved_python, nil)
			state.py_bin = nil
			if can_retry then
				probe_python(state.bin, function(next_py: string?)
					if next_py then
						state.py_bin = next_py
						stop_one_session(state, bin, s, next_py, cb, false)
						return
					end
					cb(false, "no compatible Python interpreter found for unassign", s.orphaned)
				end)
				return
			end
		end
		local _, detail = colab.classify_error(res.status, res.stderr, res.stdout, res.timed_out)
		cb(false, detail, false)
	end)
end

local function stop_batch(state: State, cx: BlockCx, targets: { colab.SessionInfo }, op: string)
	local bin = state.bin
	if not bin then
		cx:toast("error", "colab CLI not found", nil)
		return
	end
	if #targets == 0 then
		return
	end
	local needs_py = false
	for _, t in targets do
		if t.orphaned then
			needs_py = true
			break
		end
	end
	state.action_msg = "Stopping " .. tostring(#targets) .. " runtimes…"
	cx:render()

	local function run_all(py_bin: string?)
		local total = #targets
		local next_idx = 1
		local in_flight = 0
		local ok_count = 0
		local fail_count = 0
		local first_err: string? = nil

		local function launch_more()
			while in_flight < BATCH_CONCURRENCY and next_idx <= total do
				local target = targets[next_idx]
				next_idx += 1
				in_flight += 1
				stop_one_session(state, bin, target, py_bin, function(ok: boolean, detail: string?, missing_py: boolean)
					in_flight -= 1
					if ok then
						ok_count += 1
					else
						fail_count += 1
						if missing_py then
							first_err = "No Python with colab_cli found. Set TERN_COLAB_PYTHON or open the runtime in Browser to stop it."
						elseif not first_err then
							first_err = detail or target.name
						end
					end
					if next_idx <= total then
						launch_more()
					elseif in_flight == 0 then
						if ok_count > 0 then
							bump_mutation(if is_alive(state) then state else nil, op, nil)
						end
						if not is_alive(state) then
							return
						end
						state.action_msg = nil
						local summary = "Stopped " .. tostring(ok_count) .. "/" .. tostring(total) .. " runtimes"
						if fail_count == 0 then
							cx:toast("success", summary, nil)
						else
							cx:toast("error", summary, first_err)
						end
						refresh(state)
					end
				end)
			end
		end

		launch_more()
	end

	if needs_py then
		ensure_python(state, run_all)
	else
		run_all(state.py_bin)
	end
end

local function execute_confirm(state: State, cx: BlockCx)
	local action = state.confirm
	if not action then
		return
	end
	state.confirm = nil
	if state.action_msg then
		cx:render()
		return
	end
	local bin = state.bin
	if not bin then
		cx:toast("error", "colab CLI not found", nil)
		cx:render()
		return
	end

	if action.kind == "stop_one" then
		local s = action.session
		state.action_msg = (if s.orphaned then "Unassigning " .. s.endpoint else "Stopping " .. s.name) .. "…"
		cx:render()
		local function do_stop(py_bin: string?)
			stop_one_session(state, bin, s, py_bin, function(ok: boolean, detail: string?, missing_py: boolean)
				if not is_alive(state) then
					return
				end
				state.action_msg = nil
				if ok then
					cx:toast("success", if s.orphaned then "Unassigned runtime" else "Stopped Colab session", if s.orphaned then s.endpoint else s.name)
					bump_mutation(state, "stop", if s.orphaned then s.endpoint else s.name)
					refresh(state)
				elseif missing_py then
					local url = colab.build_colab_url(s.endpoint)
					cx:toast("error", "No Python with colab_cli found", if url then "Opening Colab web UI to stop " .. s.endpoint else (detail or ""))
					if url then
						cx:open(url)
					end
					cx:render()
				else
					cx:toast("error", "Failed to stop " .. (if s.orphaned then s.endpoint else s.name), detail)
					cx:render()
				end
			end)
		end
		if s.orphaned then
			ensure_python(state, do_stop)
		else
			do_stop(state.py_bin)
		end
	elseif action.kind == "stop_orphans" then
		stop_batch(state, cx, action.targets, "stop-orphans")
	elseif action.kind == "stop_all" then
		stop_batch(state, cx, action.targets, "stop-all")
	elseif action.kind == "restart_kernel" then
		local s = action.session
		local spec = colab.build_restart_kernel_spec(s.name)
		if not spec then
			cx:toast("error", "Invalid session name", s.name)
			cx:render()
			return
		end
		state.action_msg = "Restarting kernel for " .. s.name .. "…"
		cx:render()
		run_spec(bin, spec, function(res: ProcessResult)
			if not is_alive(state) then
				return
			end
			state.action_msg = nil
			if res.status == 0 then
				cx:toast("success", "Restarted kernel", s.name)
				bump_mutation(state, "restart-kernel", s.name)
				refresh(state)
			else
				local _, detail = colab.classify_error(res.status, res.stderr, res.stdout, res.timed_out)
				cx:toast("error", "Failed to restart kernel for " .. s.name, detail)
				cx:render()
			end
		end)
	end
end

local function stop_leaked(state: State, pane_key: string, cx: BlockCx)
	if state.action_msg then
		return
	end
	local target: LeakedItem? = nil
	for _, item in state.leaked do
		if item.pane_key == pane_key then
			target = item
			break
		end
	end
	if not target then
		return
	end
	local bin = state.bin
	if not bin then
		cx:toast("error", "colab CLI not found", nil)
		return
	end
	local safe = colab.sanitize_name(target.entry.session)
	if not safe then
		remove_ephemeral_entry(pane_key)
		state.ephemeral_names, state.leaked = load_ephemeral_state()
		cx:render()
		return
	end
	state.action_msg = "Stopping leaked " .. safe .. "…"
	cx:render()
	run_colab(bin, { "stop", "-s", safe }, 20000, function(res: ProcessResult)
		if not is_alive(state) then
			return
		end
		state.action_msg = nil
		if res.status == 0 then
			remove_ephemeral_entry(pane_key)
			cx:toast("success", "Stopped leaked runtime", safe)
			bump_mutation(state, "stop", safe)
			refresh(state)
		else
			local _, detail = colab.classify_error(res.status, res.stderr, res.stdout, res.timed_out)
			cx:toast("error", "Failed to stop leaked " .. safe, detail)
			cx:render()
		end
	end)
end

local function request_stop_one(state: State, s: colab.SessionInfo?, cx: BlockCx)
	if state.action_msg then
		cx:toast("info", "Action in progress", state.action_msg)
		return
	end
	if not s then
		cx:toast("info", "No session selected", nil)
		return
	end
	state.confirm = { kind = "stop_one", session = s }
	cx:render()
end

local function request_stop_orphans(state: State, cx: BlockCx)
	if state.action_msg then
		cx:toast("info", "Action in progress", state.action_msg)
		return
	end
	local orphans: { colab.SessionInfo } = {}
	for _, s in state.sessions or {} do
		if s.orphaned then
			table.insert(orphans, s)
		end
	end
	if #orphans == 0 then
		cx:toast("info", "No untracked runtimes", nil)
		return
	end
	state.confirm = { kind = "stop_orphans", targets = orphans }
	cx:render()
end

local function request_stop_all(state: State, cx: BlockCx)
	if state.action_msg then
		cx:toast("info", "Action in progress", state.action_msg)
		return
	end
	local all = state.sessions or {}
	if #all == 0 then
		cx:toast("info", "No active runtimes", nil)
		return
	end
	state.confirm = { kind = "stop_all", targets = all }
	cx:render()
end

local function request_restart_kernel(state: State, s: colab.SessionInfo?, cx: BlockCx)
	if state.action_msg then
		cx:toast("info", "Action in progress", state.action_msg)
		return
	end
	if not s then
		cx:toast("info", "No session selected", nil)
		return
	end
	if s.orphaned then
		cx:toast("error", "Cannot restart kernel on untracked session", s.endpoint)
		return
	end
	state.confirm = { kind = "restart_kernel", session = s }
	cx:render()
end

local function set_filter(state: State, tab: colab.FilterTab)
	state.filter = tab
	state.confirm = nil
	local sel = selected_session(state)
	state.cursor = if sel then sel.key else nil
end

local function stats_view(usage: colab.UsageInfo, orphan_count: number): Node
	local bal_num = tonumber(usage.balance)
	local bal_tone = if bal_num ~= nil and bal_num < 10 then "warning" else "accent"
	local rate_value = tonumber(string.match(usage.rate, "^[%d%.]+")) or 0
	local burn_tone = if rate_value > 0 then "info" else "muted"
	local active_tone = if usage.assignments == "0" or usage.assignments == "?" then "muted" else "info"
	local items: { StatItem } = {
		{ label = "Compute Units", value = usage.balance, tone = bal_tone, title = "Available compute units" },
		{ label = "Burn Rate", value = usage.rate, tone = burn_tone, title = "Compute units per hour" },
		{ label = "Active VMs", value = usage.assignments, tone = active_tone, title = "Running Colab sessions" },
	}
	if orphan_count > 0 then
		table.insert(items, {
			label = "Untracked",
			value = tostring(orphan_count),
			tone = "warning",
			title = "Orphaned [?] runtimes not in local CLI store",
		})
	end
	return ui.stats(items)
end

local function toolbar_view(state: State, counts: { total: number, named: number, ephemeral: number, orphaned: number }): Node
	local sel = selected_session(state)
	local can_ssh: boolean | string = if sel and not sel.orphaned then false else "Select a named session"

	local children: { Node } = {
		ui.button("Provision", {
			key = "btn_new",
			icon = "plus",
			variant = "primary",
			keys = { "n" },
			title = "Provision or attach a Colab runtime",
			actions = { click = "new" },
		}),
		ui.button("Attach", {
			key = "btn_ssh",
			icon = "terminal",
			keys = { "enter" },
			title = "Attach to the selected runtime",
			disabled = can_ssh,
			actions = { click = "connect" },
		}),
		ui.button("Ephemeral", {
			key = "btn_new_rm",
			icon = "bolt",
			variant = "quiet",
			keys = { "e" },
			title = "Provision a runtime that stops when its pane closes",
			actions = { click = "new_rm" },
		}),
	}
	if counts.orphaned > 0 then
		table.insert(children, ui.button("Clean Orphans (" .. tostring(counts.orphaned) .. ")", {
			key = "btn_clean_orphans",
			icon = "stop",
			variant = "danger",
			title = "Unassign all untracked [?] runtimes",
			disabled = if state.action_msg then "Action in progress" else false,
			actions = { click = "stop_orphans" },
		}))
	end
	table.insert(children, ui.button("Refresh", {
		key = "btn_refresh",
		icon = "repeat",
		variant = "quiet",
		keys = { "r" },
		title = "Refresh sessions and compute units",
		busy = state.loading,
		actions = { click = "refresh" },
	}))
	table.insert(children, ui.button("Config", {
		key = "btn_cfg",
		icon = "copy",
		variant = "quiet",
		keys = { "c" },
		title = "Copy a ~/.ssh/config ProxyCommand entry",
		actions = { click = "ssh_config" },
	}))

	return ui.node("row", { gap = "sm", wrap = true }, children)
end

local function filter_pills_view(state: State, counts: { total: number, named: number, ephemeral: number, orphaned: number }): Node
	return ui.node("row", { gap = "sm", wrap = true }, {
		ui.button("All (" .. tostring(counts.total) .. ")", {
			key = "filter_all",
			size = "sm",
			variant = "quiet",
			on = state.filter == "all",
			keys = { "1" },
			actions = { click = "filter_all" },
		}),
		ui.button("Named (" .. tostring(counts.named) .. ")", {
			key = "filter_named",
			size = "sm",
			variant = "quiet",
			on = state.filter == "named",
			keys = { "2" },
			actions = { click = "filter_named" },
		}),
		ui.button("Untracked (" .. tostring(counts.orphaned) .. ")", {
			key = "filter_orphaned",
			size = "sm",
			variant = "quiet",
			on = state.filter == "orphaned",
			keys = { "3" },
			actions = { click = "filter_orphaned" },
		}),
	})
end

local function problem_view(problem: Problem): Node
	local actions = {
		ui.button("Retry", {
			key = "retry",
			icon = "repeat",
			variant = "primary",
			actions = { click = "retry" },
		}),
	}
	if problem.kind == "missing" then
		table.insert(actions, ui.button("CLI Docs", {
			key = "docs",
			icon = "open",
			actions = { click = "docs" },
		}))
	end
	return ui.card({ ui.span(problem.title, "strong") }, {
		ui.text(problem.detail),
		ui.row(actions),
	}, {
		key = "problem",
		icon = "warn",
		tone = "warning",
	})
end

local function leaked_view(state: State): Node
	local rows: { Node } = {}
	for _, item in state.leaked do
		table.insert(rows, ui.node("row", { gap = "sm", wrap = true }, {
			ui.text({ ui.span(item.entry.session, "strong"), ui.span(" (ephemeral pane exited)", "muted") }),
			ui.button("Stop", {
				key = "leak_stop_" .. item.pane_key,
				size = "sm",
				variant = "danger",
				disabled = if state.action_msg then "Action in progress" else false,
				actions = { click = "leak_stop=" .. item.pane_key },
			}),
			ui.button("Dismiss", {
				key = "leak_dismiss_" .. item.pane_key,
				size = "sm",
				variant = "quiet",
				actions = { click = "leak_dismiss=" .. item.pane_key },
			}),
		}))
	end
	return ui.card({ ui.span("Leaked ephemeral runtime", "strong") }, rows, {
		key = "leaked",
		icon = "warn",
		tone = "warning",
	})
end

local function confirm_view(action: colab.ConfirmAction): Node
	local prompt = colab.confirm_prompt(action)
	return ui.card({ ui.span(prompt.title, "strong") }, {
		ui.text(prompt.detail),
		ui.row({
			ui.button(prompt.confirm_label, {
				key = "confirm_yes",
				variant = if prompt.tone == "error" then "danger" else "primary",
				keys = { "enter" },
				actions = { click = "confirm_yes" },
			}),
			ui.button("Cancel", {
				key = "confirm_no",
				variant = "quiet",
				keys = { "escape" },
				actions = { click = "confirm_no" },
			}),
		}),
	}, {
		key = "confirm",
		icon = "warn",
		tone = prompt.tone,
	})
end

local TABLE_COLS: { Col } = {
	{ id = "session", head = "Session", priority = 10, grow = 2 },
	{ id = "hw", head = "HW", priority = 9, align = "start" },
	{ id = "status", head = "State", priority = 8 },
	{ id = "shape", head = "Shape", priority = 2 },
	{ id = "endpoint", head = "Endpoint", priority = 1, mono = true, truncate = "middle" },
	{ id = "attach", head = "", priority = 6 },
	{ id = "web", head = "", priority = 4 },
	{ id = "stop", head = "", priority = 7 },
}

local function status_badge_cell(s: colab.SessionInfo): BadgeCell
	if s.orphaned then
		return { badge = { text = "UNTRACKED", tone = "warning", title = "Not in local CLI store" } }
	elseif s.status == "BUSY" then
		return { badge = { text = "BUSY", tone = "warning", title = s.running or "Executing" } }
	elseif s.status == "IDLE" then
		return { badge = { text = "IDLE", tone = "success", title = "Idle" } }
	elseif s.kind == "ephemeral" then
		return { badge = { text = "EPHEMERAL", tone = "info", title = "Stops when its SSH pane closes" } }
	end
	return { badge = { text = "UNKNOWN", tone = "muted" } }
end

local function sessions_table_view(state: State): Node
	local shown = visible_sessions(state)
	local rows: { TableRow } = {}
	for _, s in shown do
		local name_spans: { Span | string } = { ui.span(s.name, "strong") }
		if s.orphaned then
			table.insert(name_spans, ui.span(" untracked", "warning"))
		elseif s.kind == "ephemeral" then
			table.insert(name_spans, ui.span(" temp", "info"))
		end
		local session_cell: TextCell = {
			text = name_spans,
			icon = colab.hardware_icon(s.hardware, s.variant),
			tone = if s.orphaned
				then "warning"
				elseif s.kind == "ephemeral" then "info"
				elseif s.hardware ~= "CPU" then "accent"
				else "muted",
			title = if s.endpoint ~= "" then s.endpoint else s.name,
		}
		local attach_btn: ButtonCell = {
			button = {
				text = "",
				act = "row_attach",
				icon = "terminal",
				disabled = if s.orphaned then "Untracked session" else false,
			},
		}
		local web_url = colab.build_colab_url(s.endpoint)
		local web_btn: ButtonCell = {
			button = {
				text = "",
				act = "row_web",
				icon = "open",
				disabled = if web_url == nil then "No valid endpoint" else false,
			},
		}
		local stop_btn: ButtonCell = {
			button = {
				text = "",
				act = "row_stop",
				icon = "stop",
				variant = "danger",
				disabled = if state.action_msg then "Action in progress" else false,
			},
		}
		local menu = if s.orphaned
			then { "Open in Browser", "Stop" }
			else { "Attach SSH", "Open in Browser", "Copy SSH Config", "Restart Kernel", "Stop" }
		table.insert(rows, {
			id = s.key,
			cells = {
				session_cell,
				ui.span(s.hardware, if s.hardware == "CPU" then "muted" else "strong"),
				status_badge_cell(s),
				ui.span(s.shape, "muted"),
				ui.span(s.endpoint, "mono muted"),
				attach_btn,
				web_btn,
				stop_btn,
			},
			menu = menu,
		})
	end

	local sel = selected_session(state)
	local empty_msg: Spans = if state.filter == "orphaned"
		then { ui.span("No untracked runtimes.", "muted") }
		elseif state.filter == "named" then { ui.span("No named runtimes. ", "muted"), ui.span("n", "key"), ui.span(" to provision.", "muted") }
		else {
			ui.span("No active runtimes. ", "muted"),
			ui.span("n", "key"),
			ui.span(" to provision, or ", "muted"),
			ui.span("e", "key"),
			ui.span(" for an ephemeral one.", "muted"),
		}

	local tbl = ui.table(TABLE_COLS, rows, {
		selectable = true,
		selected = if sel then sel.key else nil,
		empty = empty_msg,
	})
	local tp: { [string]: any } = tbl.p or {}
	tp.key = "sessions"
	tbl.p = tp

	local header: { Node } = { ui.text({ ui.span("Sessions", "strong") }) }
	if state.fetched then
		table.insert(header, ui.text({ ui.span("· updated " .. tostring(os.date("%H:%M:%S", state.fetched)), "dim") }))
	end
	return ui.col({ ui.row(header), tbl })
end

local function inspector_view(state: State, s: colab.SessionInfo): Node
	local hw_detail = s.hardware
	if s.shape ~= "" then
		hw_detail ..= " · " .. s.shape
	end
	if s.variant ~= "" and s.variant ~= "DEFAULT" then
		hw_detail ..= " · " .. s.variant
	end
	local status_text: string = s.status
	if s.running and s.running ~= "" then
		status_text ..= " (" .. s.running .. ")"
	end
	local pairs_list: { { Spans } } = {
		{ ui.span("Endpoint", "muted"), ui.span(if s.endpoint ~= "" then s.endpoint else "—", "mono") },
		{ ui.span("Hardware", "muted"), hw_detail },
		{ ui.span("Kind", "muted"), s.kind },
		{ ui.span("Status", "muted"), status_text },
	}
	if s.last_exec and s.last_exec ~= "" then
		table.insert(pairs_list, { ui.span("Last Exec", "muted"), s.last_exec })
	end

	local actions: { Node } = {
		ui.button("Attach", {
			key = "insp_attach",
			size = "sm",
			icon = "terminal",
			disabled = if s.orphaned then "Untracked session" else false,
			actions = { click = "connect" },
		}),
		ui.button("Open in Browser", {
			key = "insp_web",
			size = "sm",
			icon = "open",
			disabled = if colab.build_colab_url(s.endpoint) == nil then "No valid endpoint" else false,
			actions = { click = "open_web" },
		}),
	}
	if not s.orphaned then
		table.insert(actions, ui.button("Restart Kernel", {
			key = "insp_restart",
			size = "sm",
			icon = "repeat",
			variant = "quiet",
			keys = { "K" },
			disabled = if state.action_msg then "Action in progress" else false,
			actions = { click = "restart_kernel" },
		}))
	end
	table.insert(actions, ui.button(if s.orphaned then "Unassign" else "Stop", {
		key = "insp_stop",
		size = "sm",
		icon = "stop",
		variant = "danger",
		keys = { "x" },
		disabled = if state.action_msg then "Action in progress" else false,
		actions = { click = "stop" },
	}))

	return ui.card({ ui.span(s.name, "strong") }, {
		ui.kv(pairs_list),
		ui.node("row", { gap = "sm", wrap = true }, actions),
	}, {
		key = "inspector",
		icon = colab.hardware_icon(s.hardware, s.variant),
		tone = if s.orphaned then "warning" else "muted",
	})
end

local function dock_view(state: State): Node
	local status: { Span | string } = {}
	if state.action_msg then
		table.insert(status, ui.span(state.action_msg, "accent"))
	elseif state.loading then
		table.insert(status, ui.span("Syncing…", "muted"))
	elseif state.fetched then
		table.insert(status, ui.span("Ready", "strong"))
	end
	local line: { Node } = {}
	if #status > 0 then
		table.insert(line, ui.text(status))
	end
	table.insert(line, ui.text({ ui.span("↑↓ move · ⏎ attach · n new · e temp · x stop · X all · b web · K restart · i info · r sync · q hide", "dim") }))
	return ui.col({ ui.row(line) })
end

local def: BlockDef<State> = {
	font = "sans",

	init = function(cx: BlockCx, _args: { string }, saved: any): State
		local prev = running[cx.pane]
		if prev then
			retire(prev)
		end
		local saved_cursor: string? = nil
		local saved_filter: colab.FilterTab = "all"
		local saved_inspector: boolean? = nil
		if type(saved) == "table" then
			if type(saved.cursor) == "string" then
				saved_cursor = saved.cursor
			end
			if saved.filter == "all" or saved.filter == "named" or saved.filter == "orphaned" then
				saved_filter = saved.filter
			end
			if type(saved.show_inspector) == "boolean" then
				saved_inspector = saved.show_inspector
			end
		end
		local snap_bin, snap_sessions, snap_usage, snap_fetched, snap_problem_kind = load_snapshot()
		local eph_names, leaked = load_ephemeral_state()
		local merged_snap: { colab.SessionInfo }? = if snap_sessions then colab.merge_sessions(snap_sessions, nil, eph_names) else nil
		local init_cursor = saved_cursor
		if not init_cursor and merged_snap and #merged_snap > 0 then
			init_cursor = merged_snap[1].key
		end
		local state: State = {
			cx = cx,
			bin = snap_bin,
			py_bin = nil,
			sessions = merged_snap,
			usage = snap_usage,
			cursor = init_cursor,
			filter = saved_filter,
			show_inspector = if saved_inspector ~= nil then saved_inspector else cx.rows >= 22,
			confirm = nil,
			leaked = leaked,
			ephemeral_names = eph_names,
			last_mutation_key = read_mutation_key(),
			loading = false,
			pending_refresh = false,
			action_msg = nil,
			fetched = snap_fetched,
			problem = if snap_problem_kind
				then make_problem(snap_problem_kind, if snap_problem_kind == "failed" then "Retry to refresh session status." else "")
				else nil,
			timer = nil,
			sync_timer = nil,
			retry_timers = {},
			stopped = false,
		}
		running[cx.pane] = state
		refresh(state)
		schedule_poll(state)
		schedule_sync(state)
		return state
	end,

	title = function(state: State): string?
		if state.usage then
			return "Colab · " .. state.usage.balance .. " CU"
		elseif state.sessions then
			local count = #state.sessions
			return "Colab · " .. tostring(count) .. (if count == 1 then " session" else " sessions")
		end
		return "Colab Sessions"
	end,

	view = function(state: State, _cx: BlockCx): BlockView
		local counts = colab.count_kinds(state.sessions or {})
		local nodes: { Node } = {}
		if state.usage then
			table.insert(nodes, stats_view(state.usage, counts.orphaned))
		end
		table.insert(nodes, toolbar_view(state, counts))

		if state.sessions and (#state.sessions > 0 or state.filter ~= "all") then
			table.insert(nodes, filter_pills_view(state, counts))
		end

		if #state.leaked > 0 then
			table.insert(nodes, leaked_view(state))
		end

		if state.confirm then
			table.insert(nodes, confirm_view(state.confirm))
		end

		if state.sessions then
			if state.problem then
				table.insert(nodes, problem_view(state.problem))
			end
			table.insert(nodes, sessions_table_view(state))
			local sel = selected_session(state)
			if state.show_inspector and sel then
				table.insert(nodes, inspector_view(state, sel))
			end
		elseif state.problem then
			table.insert(nodes, problem_view(state.problem))
		else
			table.insert(nodes, ui.progress(nil, "Querying Google Colab sessions & quota…"))
		end

		return {
			main = ui.col(nodes),
			dock = dock_view(state),
		}
	end,

	key = function(state: State, key: Key, cx: BlockCx): boolean?
		if key.ctrl or key.alt or key.meta then
			return false
		end
		local k = key.text or key.name
		local idx = index_of(state)
		if key.name == "up" or k == "k" then
			move_cursor(state, idx - 1)
		elseif key.name == "down" or k == "j" then
			move_cursor(state, idx + 1)
		elseif key.name == "home" or k == "g" then
			move_cursor(state, 1)
		elseif key.name == "end" or k == "G" then
			local n = #visible_sessions(state)
			move_cursor(state, math.max(1, n))
		elseif key.name == "enter" then
			if state.confirm then
				execute_confirm(state, cx)
			else
				connect_session(selected_session(state), cx)
			end
		elseif k == "o" then
			if not state.confirm then
				connect_session(selected_session(state), cx)
			end
		elseif k == "n" then
			cx:open("colab-ssh://new")
		elseif k == "e" then
			cx:open("colab-ssh://new-rm")
		elseif k == "c" then
			cx:open("colab-ssh://ssh-config")
		elseif k == "x" or key.name == "backspace" or key.name == "delete" then
			request_stop_one(state, selected_session(state), cx)
		elseif k == "X" then
			request_stop_all(state, cx)
		elseif k == "b" then
			open_browser(state, selected_session(state), cx)
		elseif k == "K" then
			request_restart_kernel(state, selected_session(state), cx)
		elseif k == "i" then
			state.show_inspector = not state.show_inspector
		elseif k == "1" then
			set_filter(state, "all")
		elseif k == "2" then
			set_filter(state, "named")
		elseif k == "3" then
			set_filter(state, "orphaned")
		elseif k == "r" then
			refresh(state)
		elseif key.name == "escape" then
			if state.confirm then
				state.confirm = nil
			else
				cx:open("colab-ssh://hide")
			end
		elseif k == "q" then
			cx:open("colab-ssh://hide")
		else
			return false
		end
		return true
	end,

	event = function(state: State, ev: UiEvent, cx: BlockCx)
		if ev.ev == "action" then
			local act = ev.act
			local item_sess = find_session_by_key(state, ev.item)
			if act == "refresh" or act == "retry" then
				refresh(state)
			elseif act == "new" then
				cx:open("colab-ssh://new")
			elseif act == "new_rm" then
				cx:open("colab-ssh://new-rm")
			elseif act == "connect" then
				connect_session(selected_session(state), cx)
			elseif act == "stop" then
				request_stop_one(state, selected_session(state), cx)
			elseif act == "stop_orphans" then
				request_stop_orphans(state, cx)
			elseif act == "open_web" then
				open_browser(state, selected_session(state), cx)
			elseif act == "restart_kernel" then
				request_restart_kernel(state, selected_session(state), cx)
			elseif act == "row_attach" or act == "Attach SSH" then
				connect_session(item_sess, cx)
			elseif act == "row_web" or act == "Open in Browser" then
				open_browser(state, item_sess, cx)
			elseif act == "row_stop" or act == "Stop" then
				request_stop_one(state, item_sess, cx)
			elseif act == "Copy SSH Config" or act == "ssh_config" then
				cx:open("colab-ssh://ssh-config")
			elseif act == "Restart Kernel" then
				request_restart_kernel(state, item_sess, cx)
			elseif act == "confirm_yes" then
				execute_confirm(state, cx)
			elseif act == "confirm_no" then
				state.confirm = nil
			elseif act == "filter_all" then
				set_filter(state, "all")
			elseif act == "filter_named" then
				set_filter(state, "named")
			elseif act == "filter_orphaned" then
				set_filter(state, "orphaned")
			elseif act == "leak_stop" and type(ev.value) == "string" then
				stop_leaked(state, ev.value, cx)
			elseif act == "leak_dismiss" and type(ev.value) == "string" then
				remove_ephemeral_entry(ev.value)
				state.ephemeral_names, state.leaked = load_ephemeral_state()
			elseif act == "docs" then
				cx:open(DOCS_URL)
			end
		elseif (ev.ev == "select" or ev.ev == "activate") and type(ev.item) == "string" then
			local target = find_session_by_key(state, ev.item)
			if target ~= nil then
				if ev.item ~= state.cursor then
					state.confirm = nil
				end
				state.cursor = ev.item
				if ev.ev == "activate" then
					connect_session(target, cx)
				end
			end
		end
	end,

	save = function(state: State): any
		return {
			cursor = state.cursor,
			filter = state.filter,
			show_inspector = state.show_inspector,
		}
	end,
}

do
	local _, snap_sessions, snap_usage, _, snap_problem_kind = load_snapshot()
	latest_sessions = snap_sessions
	latest_usage = snap_usage
	latest_problem_kind = snap_problem_kind
end

tern.block.define("sessions", def)

tern.chrome.widget("cu", {
	name = "Colab CU",
	icon = "server",
	styles = { "text" },
	render = function(_pane: StatusPaneInfo?): WidgetView?
		local view = colab.format_widget_view(latest_usage, latest_sessions, latest_problem_kind)
		return {
			text = view.text,
			icon = view.icon,
			tone = view.tone,
			title = view.title,
			command = "plugin.tern-colab.open",
		}
	end,
})

tern.on("unload", function()
	for _, state in running do
		retire(state)
	end
end)
