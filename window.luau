--!strict

local colab = require("./lib/colab")

local BLOCK_ID = "tern-colab.sessions"
local BATCH_CONCURRENCY = 2
local MISSING_PYTHON_DETAIL = "no compatible Python interpreter found"
local glimpse_panes: { [number]: boolean } = {}
local ephemeral_sessions: { [number]: string } = {}
local provisioning_names: { [string]: boolean } = {}

type SessionCallback = (sessions: { colab.SessionInfo }?, err_kind: string?, err_detail: string?, cx: WindowCx?) -> ()

local function is_desktop(): boolean
	return tern.runtime.os ~= "ios"
end

local function desktop_available(_cx: WindowCx): boolean
	return is_desktop()
end

local function safe_exists(path: string): boolean
	local ok, exists = pcall(tern.fs.exists, path)
	return ok and exists == true
end

local function safe_window_key(cx: WindowCx?): string
	if cx == nil then
		return ""
	end
	local ok, key = pcall(function()
		return cx:window_key()
	end)
	if ok and type(key) == "string" then
		return key
	end
	return ""
end

local function resolve_bin(): string
	local override = tern.getenv("TERN_COLAB_BIN")
	if override and override ~= "" then
		if not colab.is_absolute_path(override) or safe_exists(override) then
			return override
		end
	end

	-- The host half may cache a bare name from its own shell PATH. The window
	-- process does not share that PATH, so prefer an absolute candidate here.
	local ok_kv, cached = pcall(tern.kv.get, colab.KV.resolved_bin)
	if ok_kv and type(cached) == "string" and cached ~= "" then
		if colab.is_absolute_path(cached) and safe_exists(cached) then
			return cached
		end
	end

	local candidates = colab.candidate_bins(tern.getenv, tern.plugin.dir)
	for _, candidate in ipairs(candidates) do
		if colab.is_absolute_path(candidate) and safe_exists(candidate) then
			return candidate
		end
	end
	return "colab"
end

local function bump_mutation(op: string, target: string?)
	local ok, prev = pcall(tern.kv.get, colab.KV.mutation)
	local next_mut = colab.next_mutation(if ok then prev else nil, op, target, os.time())
	pcall(tern.kv.set, colab.KV.mutation, next_mut)
end

local function read_ephemeral_kv(): { [string]: colab.EphemeralEntry }
	local out: { [string]: colab.EphemeralEntry } = {}
	local ok, raw = pcall(tern.kv.get, colab.KV.ephemeral_panes)
	if not ok or type(raw) ~= "table" then
		return out
	end
	for k, v in pairs(raw :: { [any]: any }) do
		if type(v) == "table" and type(v.session) == "string" and v.session ~= "" then
			local status = v.status
			out[tostring(k)] = {
				session = v.session,
				window_key = if type(v.window_key) == "string" then v.window_key else "",
				created_at = if type(v.created_at) == "number" then v.created_at else 0,
				status = if status == "stopping"
					then "stopping"
					elseif status == "leaked" then "leaked"
					else "active",
			}
		end
	end
	return out
end

local function set_ephemeral_kv(pane_key: string, entry: colab.EphemeralEntry?)
	local map = read_ephemeral_kv()
	map[pane_key] = entry :: any
	pcall(tern.kv.set, colab.KV.ephemeral_panes, if next(map) ~= nil then map else nil)
end

local function clear_ephemeral_for_session(session_name: string)
	for pane, name in pairs(ephemeral_sessions) do
		if name == session_name then
			ephemeral_sessions[pane] = nil
		end
	end
	local map = read_ephemeral_kv()
	local changed = false
	for k, entry in pairs(map) do
		if entry.session == session_name then
			map[k] = nil
			changed = true
		end
	end
	if changed then
		pcall(tern.kv.set, colab.KV.ephemeral_panes, if next(map) ~= nil then map else nil)
	end
end

local function generate_session_name(preset_id: string): string
	local secs = math.floor(tern.now() / 1000)
	local suffix = string.format("%04d", math.abs(secs) % 10000)
	return "colab-" .. preset_id .. "-" .. suffix
end

local function toast_cli_error(cx: WindowCx, title: string, kind: string, detail: string)
	if kind == "auth" then
		cx:toast("error", title .. " (Colab auth required)", "Run `colab usage` once in a terminal to sign in.")
	elseif kind == "key" then
		cx:toast("error", title .. " (Ed25519/ECDSA SSH key required)", "Create one with: ssh-keygen -t ed25519")
	else
		local msg = if detail ~= "" then detail else "colab command failed"
		cx:toast("error", title, msg)
	end
end

local function is_import_error(res: ProcessResult): boolean
	local lower = string.lower(res.stderr .. "\n" .. res.stdout)
	return string.find(lower, "modulenotfounderror", 1, true) ~= nil
		or string.find(lower, "importerror", 1, true) ~= nil
end

local function first_leaf_pane(node: TabTree, exclude_pane: number?): number?
	if node.pane ~= nil then
		if node.pane ~= exclude_pane then
			return node.pane
		end
		return nil
	end
	if node[1] ~= nil then
		local left = first_leaf_pane(node[1], exclude_pane)
		if left ~= nil then
			return left
		end
	end
	if node[2] ~= nil then
		return first_leaf_pane(node[2], exclude_pane)
	end
	return nil
end

local function is_pane_in_tree(node: TabTree, pane_id: number): boolean
	if node.pane ~= nil then
		return node.pane == pane_id
	end
	if node[1] ~= nil and is_pane_in_tree(node[1], pane_id) then
		return true
	end
	if node[2] ~= nil and is_pane_in_tree(node[2], pane_id) then
		return true
	end
	return false
end

local function is_glimpse_pane(cx: WindowCx, p: PaneInfo): boolean
	if not glimpse_panes[p.pane] then
		return false
	end
	if p.tab ~= nil then
		local layout = cx.session:layout(p.tab)
		if layout ~= nil and is_pane_in_tree(layout.root, p.pane) then
			glimpse_panes[p.pane] = nil
			return false
		end
	end
	return not p.floating and not p.parked
end

local function find_tiled_anchor(cx: WindowCx, exclude_pane: number?): number?
	local focused = cx.session:focused()
	local target_tab: number? = nil
	if focused ~= nil then
		local info = cx.session:pane(focused)
		if info ~= nil then
			target_tab = info.tab
			if not info.floating and not info.parked and not is_glimpse_pane(cx, info) and focused ~= exclude_pane then
				return focused
			end
			if info.tab ~= nil then
				local layout = cx.session:layout(info.tab)
				if layout ~= nil then
					if info.floating then
						for _, fl in ipairs(layout.floats) do
							if fl.pane == focused and fl.over ~= exclude_pane then
								return fl.over
							end
						end
					end
					local leaf = first_leaf_pane(layout.root, exclude_pane)
					if leaf ~= nil then
						return leaf
					end
				end
			end
		end
	end

	for _, p in ipairs(cx.session:panes()) do
		if
			not p.floating
			and not p.parked
			and not is_glimpse_pane(cx, p)
			and p.tab ~= nil
			and (target_tab == nil or p.tab == target_tab)
			and p.pane ~= exclude_pane
			and p.block ~= BLOCK_ID
		then
			return p.pane
		end
	end
	return nil
end

local function find_sessions_pane(cx: WindowCx): PaneInfo?
	for _, pane in ipairs(cx.session:panes()) do
		if pane.block == BLOCK_ID then
			return pane
		end
	end
	return nil
end

local function close_popup_panel(cx: WindowCx)
	local existing = find_sessions_pane(cx)
	if existing == nil then
		return
	end
	if is_glimpse_pane(cx, existing) then
		glimpse_panes[existing.pane] = nil
		cx.layout:close(existing.pane)
	elseif existing.floating then
		cx.layout:park(existing.pane)
	end
end

local function open_ssh_pane(cx: WindowCx, cmd: string): number?
	local target = find_tiled_anchor(cx, nil)
	close_popup_panel(cx)
	if target ~= nil then
		local created = cx.layout:split(target, "right", { command = cmd })
		if created ~= nil then
			cx.layout:focus(created)
			return created
		end
	end
	return cx.layout:new_tab({ command = cmd })
end

local function launch_ssh(cx: WindowCx, opts: colab.SshLaunchOpts, subtitle: string): number?
	local bin = resolve_bin()
	local cmd = colab.build_ssh_command(bin, opts)
	-- Tern runs pane commands through the login shell. PowerShell needs the call
	-- operator before a quoted executable.
	if tern.runtime.os == "windows" then
		cmd = "& " .. cmd
	end
	local pane = open_ssh_pane(cx, cmd)
	if pane == nil then
		cx:toast("error", "Failed to open Colab SSH pane", subtitle)
		return nil
	end
	cx:toast("info", "Opening Colab SSH pane", subtitle)
	return pane
end

local function run_colab(
	subargs: { string },
	timeout_ms: number,
	cb: (res: ProcessResult?, err_kind: string?, err_detail: string?, cx: WindowCx?) -> ()
)
	local argv: { string } = { resolve_bin() }
	for _, arg in ipairs(subargs) do
		table.insert(argv, arg)
	end
	local spawned = pcall(function()
		tern.process.run(argv, { timeout_ms = timeout_ms, stdin = "" }):next(
			function(res: ProcessResult?, err: string?, next_cx: WindowCx?)
				if err ~= nil then
					cb(nil, "failed", err, next_cx)
					return
				end
				if res == nil then
					cb(nil, "failed", "colab returned no result", next_cx)
					return
				end
				if res.status ~= 0 then
					local kind, detail = colab.classify_error(res.status, res.stderr, res.stdout, res.timed_out)
					cb(nil, kind, detail, next_cx)
					return
				end
				cb(res, nil, nil, next_cx)
			end
		)
	end)
	if not spawned then
		cb(nil, "failed", "Failed to spawn " .. argv[1], nil)
	end
end

local function resolve_python_async(cb: (py_bin: string?, cx: WindowCx?) -> ())
	local colab_bin = resolve_bin()
	local shebang: string? = nil
	if tern.runtime.os ~= "windows" and colab.is_absolute_path(colab_bin) then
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

	local function try_next(i: number, last_cx: WindowCx?)
		if i > #candidates then
			cb(nil, last_cx)
			return
		end
		local cand = candidates[i]
		if colab.is_absolute_path(cand) and not safe_exists(cand) then
			try_next(i + 1, last_cx)
			return
		end
		local spawned = pcall(function()
			tern.process.run({ cand, "-c", "import colab_cli.client" }, { timeout_ms = 5000, stdin = "" }):next(
				function(res: ProcessResult?, err: string?, next_cx: WindowCx?)
					if err == nil and res ~= nil and res.status == 0 then
						pcall(tern.kv.set, colab.KV.resolved_python, cand)
						cb(cand, next_cx or last_cx)
					else
						try_next(i + 1, next_cx or last_cx)
					end
				end
			)
		end)
		if not spawned then
			try_next(i + 1, last_cx)
		end
	end

	try_next(1, nil)
end

local function run_spec(
	spec: colab.CommandSpec,
	cb: (res: ProcessResult?, err_kind: string?, err_detail: string?, cx: WindowCx?) -> ()
)
	if spec.kind == "cli" then
		run_colab(spec.args, spec.timeout_ms, cb)
		return
	end
	local spawned = pcall(function()
		tern.process.run(spec.args, { timeout_ms = spec.timeout_ms, stdin = "" }):next(
			function(res: ProcessResult?, err: string?, next_cx: WindowCx?)
				if err ~= nil then
					cb(nil, "failed", err, next_cx)
					return
				end
				if res == nil then
					cb(nil, "failed", "python returned no result", next_cx)
					return
				end
				if res.status ~= 0 then
					local kind, detail = colab.classify_error(res.status, res.stderr, res.stdout, res.timed_out)
					cb(res, kind, detail, next_cx)
					return
				end
				cb(res, nil, nil, next_cx)
			end
		)
	end)
	if not spawned then
		cb(nil, "failed", "Failed to spawn " .. (spec.args[1] or "python"), nil)
	end
end

local function fetch_sessions(cb: SessionCallback)
	run_colab({ "sessions" }, 12000, function(
		res: ProcessResult?,
		err_kind: string?,
		err_detail: string?,
		next_cx: WindowCx?
	)
		if err_kind ~= nil or res == nil then
			cb(nil, err_kind or "failed", err_detail or "", next_cx)
			return
		end
		local sessions = colab.parse_sessions(res.stdout)
		if #sessions > 0 then
			cb(sessions, nil, nil, next_cx)
			return
		end
		-- Cross-check usage on an empty session list so CLI 0.8.0's hidden auth
		-- failure (exit 0 with empty sessions.json) still surfaces cleanly.
		run_colab({ "usage" }, 8000, function(
			_u_res: ProcessResult?,
			u_kind: string?,
			u_detail: string?,
			usage_cx: WindowCx?
		)
			local active_cx = usage_cx or next_cx
			if u_kind ~= nil then
				cb(nil, u_kind, u_detail or "", active_cx)
				return
			end
			cb(sessions, nil, nil, active_cx)
		end)
	end)
end

local function stop_ephemeral(cx: WindowCx, pane_key: string, session_name: string)
	local existing = read_ephemeral_kv()[pane_key]
	local entry: colab.EphemeralEntry = {
		session = session_name,
		window_key = if existing then existing.window_key else safe_window_key(cx),
		created_at = if existing then existing.created_at else os.time(),
		status = "stopping",
	}
	set_ephemeral_kv(pane_key, entry)
	run_colab({ "stop", "-s", session_name }, 20000, function(
		_res: ProcessResult?,
		err_kind: string?,
		err_detail: string?,
		done_cx: WindowCx?
	)
		local active_cx = done_cx or cx
		if err_kind == nil then
			set_ephemeral_kv(pane_key, nil)
			bump_mutation("stop", session_name)
			return
		end
		fetch_sessions(function(
			sessions: { colab.SessionInfo }?,
			f_err: string?,
			_f_detail: string?,
			f_cx: WindowCx?
		)
			local check_cx = f_cx or active_cx
			if f_err == nil and sessions ~= nil then
				local still_exists = false
				for _, s in ipairs(sessions) do
					if not s.orphaned and s.name == session_name then
						still_exists = true
						break
					end
				end
				if not still_exists then
					set_ephemeral_kv(pane_key, nil)
					bump_mutation("stop", session_name)
					return
				end
			end
			if read_ephemeral_kv()[pane_key] == nil then
				return
			end
			entry.status = "leaked"
			set_ephemeral_kv(pane_key, entry)
			toast_cli_error(check_cx, "Leaked ephemeral Colab runtime: " .. session_name, err_kind, err_detail or "")
		end)
	end)
end

tern.on("pane_closed", function(ev: PaneEvent, cx: WindowCx)
	glimpse_panes[ev.pane] = nil
	local session_name = ephemeral_sessions[ev.pane]
	if session_name == nil then
		return
	end
	ephemeral_sessions[ev.pane] = nil
	local pane_key = tostring(ev.pane)
	if read_ephemeral_kv()[pane_key] == nil then
		return
	end
	stop_ephemeral(cx, pane_key, session_name)
end)

local ephemeral_timer: TimerHandle? = nil

local function schedule_ephemeral_poll()
	if ephemeral_timer ~= nil then
		return
	end
	ephemeral_timer = tern.timer(2000, function(cx: WindowCx?)
		ephemeral_timer = nil
		if next(ephemeral_sessions) == nil then
			return
		end
		if cx ~= nil then
			for pane, session_name in pairs(ephemeral_sessions) do
				if cx.session:pane(pane) == nil then
					ephemeral_sessions[pane] = nil
					local pane_key = tostring(pane)
					if read_ephemeral_kv()[pane_key] ~= nil then
						stop_ephemeral(cx, pane_key, session_name)
					end
				end
			end
		end
		if next(ephemeral_sessions) ~= nil then
			schedule_ephemeral_poll()
		end
	end)
end

tern.on("window_start", function(cx: WindowCx)
	local my_key = safe_window_key(cx)
	local entries = read_ephemeral_kv()
	local absent: { { pane_key: string, entry: colab.EphemeralEntry } } = {}
	local watching = false

	for pane_key, entry in pairs(entries) do
		if entry.window_key == my_key then
			local pane_id = tonumber(pane_key)
			local p = if pane_id ~= nil then cx.session:pane(pane_id) else nil
			if pane_id ~= nil and p ~= nil and (p.kind == nil or p.kind == "terminal") then
				if entry.status == "active" then
					ephemeral_sessions[pane_id] = entry.session
					watching = true
				end
			elseif entry.status ~= "leaked" then
				table.insert(absent, { pane_key = pane_key, entry = entry })
			end
		end
	end

	if watching then
		schedule_ephemeral_poll()
	end
	if #absent == 0 then
		return
	end

	fetch_sessions(function(
		sessions: { colab.SessionInfo }?,
		err_kind: string?,
		err_detail: string?,
		fetch_cx: WindowCx?
	)
		if err_kind ~= nil or sessions == nil then
			local active_cx = fetch_cx or cx
			local detail = if err_detail and err_detail ~= "" then err_detail else (err_kind or "unknown error")
			active_cx:toast("error", "Could not verify ephemeral runtime(s)", detail)
			return
		end
		local active_names: { [string]: boolean } = {}
		for _, s in ipairs(sessions) do
			if not s.orphaned then
				active_names[s.name] = true
			end
		end
		local active_cx = fetch_cx or cx
		for _, item in ipairs(absent) do
			if active_names[item.entry.session] then
				item.entry.status = "leaked"
				set_ephemeral_kv(item.pane_key, item.entry)
				active_cx:toast(
					"error",
					"Leaked ephemeral Colab runtime: " .. item.entry.session,
					"Open Colab panel to stop or dismiss."
				)
			else
				set_ephemeral_kv(item.pane_key, nil)
			end
		end
	end)
end)

local function stop_orphan_with_py(
	cx: WindowCx,
	s: colab.SessionInfo,
	py_bin: string?,
	allow_open_url: boolean,
	allow_retry: boolean,
	cb: (ok: boolean, detail: string?, done_cx: WindowCx?) -> (),
	on_py_retry: ((next_py: string?) -> ())?
)
	if py_bin == nil or py_bin == "" then
		local url = colab.build_colab_url(s.endpoint)
		if allow_open_url then
			cx:toast(
				"error",
				"No Python with colab_cli found",
				if url then "Opening Colab web UI to stop " .. s.endpoint else "Set TERN_COLAB_PYTHON to enable orphan unassign."
			)
			if url then
				cx:open(url)
			end
		end
		cb(false, MISSING_PYTHON_DETAIL, cx)
		return
	end
	local spec, spec_err = colab.build_stop_spec(s, py_bin)
	if spec == nil then
		cb(false, spec_err or "invalid orphaned endpoint", cx)
		return
	end
	run_spec(spec, function(res: ProcessResult?, err_kind: string?, err_detail: string?, done_cx: WindowCx?)
		local finish_cx = done_cx or cx
		if err_kind == nil then
			bump_mutation("stop", s.endpoint)
			cb(true, nil, finish_cx)
			return
		end
		if res ~= nil and is_import_error(res) then
			pcall(tern.kv.set, colab.KV.resolved_python, nil)
			if allow_retry then
				resolve_python_async(function(next_py: string?, py_cx: WindowCx?)
					if on_py_retry then
						on_py_retry(next_py)
					end
					stop_orphan_with_py(py_cx or finish_cx, s, next_py, allow_open_url, false, cb)
				end)
				return
			end
		end
		cb(false, err_detail or err_kind, finish_cx)
	end)
end

local function stop_session_obj(
	cx: WindowCx,
	s: colab.SessionInfo,
	allow_open_url: boolean,
	cb: (ok: boolean, detail: string?, done_cx: WindowCx?) -> (),
	resolved_py_ready: boolean?,
	resolved_py: string?,
	allow_py_retry: boolean?,
	on_py_retry: ((next_py: string?) -> ())?
)
	if not s.orphaned then
		local spec, spec_err = colab.build_stop_spec(s, nil)
		if spec == nil then
			cb(false, spec_err or "invalid session name", cx)
			return
		end
		run_spec(spec, function(_res: ProcessResult?, err_kind: string?, err_detail: string?, done_cx: WindowCx?)
			if err_kind ~= nil then
				cb(false, err_detail or err_kind, done_cx or cx)
				return
			end
			clear_ephemeral_for_session(s.name)
			bump_mutation("stop", s.name)
			cb(true, nil, done_cx or cx)
		end)
		return
	end

	if resolved_py_ready then
		stop_orphan_with_py(cx, s, resolved_py, allow_open_url, allow_py_retry == true, cb, on_py_retry)
		return
	end

	resolve_python_async(function(py_bin: string?, py_cx: WindowCx?)
		stop_orphan_with_py(py_cx or cx, s, py_bin, allow_open_url, true, cb, on_py_retry)
	end)
end

local function build_preset_items(label_prefix: string): { PickItem }
	local items: { PickItem } = {}
	for _, preset in ipairs(colab.PRESETS) do
		table.insert(items, {
			id = "preset:" .. preset.id,
			label = label_prefix .. preset.label,
			detail = preset.detail,
			icon = preset.icon,
		})
	end
	return items
end

local function prompt_safe_name(
	cx: WindowCx,
	title: string,
	placeholder: string,
	default_name: () -> string,
	on_valid: (WindowCx, string) -> ()
)
	cx:prompt({
		title = title,
		placeholder = placeholder,
	}):next(function(raw: string?, _err: string?, next_cx: WindowCx?)
		if raw == nil then
			return
		end
		local active_cx = next_cx or cx
		local trimmed = colab.trim(raw)
		local resolved: string?
		if trimmed == "" then
			resolved = default_name()
		else
			resolved = colab.sanitize_name(trimmed)
		end
		if resolved == nil then
			active_cx:toast("error", "Invalid name", "Use letters, digits, ., _, or - only.")
			return
		end
		on_valid(active_cx, resolved)
	end)
end

local function prompt_and_launch_preset(cx: WindowCx, preset: colab.Preset, ephemeral: boolean)
	local title = if ephemeral
		then "Ephemeral Colab SSH: " .. preset.label
		else "Provision Colab SSH: " .. preset.label
	prompt_safe_name(
		cx,
		title,
		"Session name (leave blank to auto-generate)",
		function(): string
			return generate_session_name(preset.id)
		end,
		function(prompt_cx: WindowCx, session_name: string)
			if provisioning_names[session_name] then
				prompt_cx:toast("info", "Already provisioning", session_name)
				return
			end
			provisioning_names[session_name] = true
			fetch_sessions(function(
				sessions: { colab.SessionInfo }?,
				err_kind: string?,
				err_detail: string?,
				fetch_cx: WindowCx?
			)
				local active_cx = fetch_cx or prompt_cx
				if err_kind ~= nil then
					provisioning_names[session_name] = nil
					toast_cli_error(active_cx, "Failed to list Colab sessions", err_kind, err_detail or "")
					return
				end
				local existing: colab.SessionInfo? = nil
				if sessions ~= nil then
					for _, s in ipairs(sessions) do
						if not s.orphaned and s.name == session_name then
							existing = s
							break
						end
					end
				end
				if existing ~= nil then
					provisioning_names[session_name] = nil
					if ephemeral then
						active_cx:toast(
							"error",
							"Ephemeral sessions need a new name",
							session_name .. " already exists; choose a new name."
						)
						return
					end
					active_cx:toast("info", "Session exists, attaching", session_name .. " · " .. existing.hardware)
					launch_ssh(active_cx, { session = session_name }, session_name .. " · " .. existing.hardware)
					return
				end
				active_cx:toast("info", "Provisioning Colab runtime…", session_name .. " · " .. preset.label)
				run_colab(colab.build_new_args(session_name, preset), 180000, function(
					_res: ProcessResult?,
					new_err: string?,
					detail: string?,
					done_cx: WindowCx?
				)
					provisioning_names[session_name] = nil
					local launch_cx = done_cx or active_cx
					if new_err ~= nil then
						toast_cli_error(launch_cx, "Failed to provision " .. session_name, new_err, detail or "")
						return
					end
					local pane = launch_ssh(launch_cx, { session = session_name }, session_name .. " · " .. preset.label)
					if ephemeral and pane ~= nil then
						ephemeral_sessions[pane] = session_name
						set_ephemeral_kv(tostring(pane), {
							session = session_name,
							window_key = safe_window_key(launch_cx),
							created_at = os.time(),
							status = "active",
						})
						schedule_ephemeral_poll()
						bump_mutation("new-rm", session_name)
					elseif ephemeral then
						bump_mutation("new-rm", session_name)
						stop_ephemeral(launch_cx, "unopened:" .. session_name, session_name)
					else
						bump_mutation("new", session_name)
					end
				end)
			end)
		end
	)
end

local function start_preset_picker(
	cx: WindowCx,
	title: string,
	label_prefix: string,
	on_select: (WindowCx, colab.Preset) -> ()
)
	cx:pick({
		title = title,
		items = build_preset_items(label_prefix),
	}):next(function(item: PickItem?, _err: string?, next_cx: WindowCx?)
		if item == nil then
			return
		end
		local active_cx = next_cx or cx
		local preset_id = string.gsub(item.id, "^preset:", "")
		local preset = colab.find_preset(preset_id)
		if preset == nil then
			active_cx:toast("error", "Unknown Colab preset", item.id)
			return
		end
		on_select(active_cx, preset)
	end)
end

local function start_connect_flow(cx: WindowCx)
	fetch_sessions(function(
		sessions: { colab.SessionInfo }?,
		err_kind: string?,
		err_detail: string?,
		fetch_cx: WindowCx?
	)
		local active_cx = fetch_cx or cx
		if err_kind == "auth" then
			toast_cli_error(active_cx, "Unable to list Colab sessions", "auth", err_detail or "")
			return
		end

		local items: { PickItem } = {}
		if sessions ~= nil then
			for _, s in ipairs(sessions) do
				if not s.orphaned and s.name ~= "?" then
					local desc = s.hardware
					if s.shape ~= "" then
						desc = desc .. " (" .. s.shape .. ")"
					end
					if s.endpoint ~= "" then
						desc = desc .. " · " .. s.endpoint
					end
					table.insert(items, {
						id = "session:" .. s.name,
						label = "Attach: " .. s.name,
						detail = desc,
						icon = colab.hardware_icon(s.hardware, s.variant),
					})
				end
			end
		end

		for _, preset_item in ipairs(build_preset_items("New: ")) do
			table.insert(items, preset_item)
		end

		active_cx:pick({
			title = "Colab SSH: Attach or Provision",
			items = items,
		}):next(function(item: PickItem?, _err: string?, next_cx: WindowCx?)
			if item == nil then
				return
			end
			local pick_cx = next_cx or active_cx
			if string.sub(item.id, 1, 8) == "session:" then
				local raw_name = string.sub(item.id, 9)
				local safe_name = colab.sanitize_name(raw_name)
				if safe_name == nil then
					pick_cx:toast("error", "Invalid session name", raw_name)
					return
				end
				launch_ssh(pick_cx, { session = safe_name }, safe_name)
				return
			end

			local preset_id = string.gsub(item.id, "^preset:", "")
			local preset = colab.find_preset(preset_id)
			if preset ~= nil then
				prompt_and_launch_preset(pick_cx, preset, false)
			end
		end)
	end)
end

local function start_ephemeral_flow(cx: WindowCx)
	start_preset_picker(cx, "Ephemeral Colab SSH", "", function(next_cx: WindowCx, preset: colab.Preset)
		prompt_and_launch_preset(next_cx, preset, true)
	end)
end

local function start_ssh_config_flow(cx: WindowCx)
	start_preset_picker(
		cx,
		"Copy ~/.ssh/config ProxyCommand Entry",
		"",
		function(next_cx: WindowCx, preset: colab.Preset)
			local default_alias = "colab-" .. preset.id
			prompt_safe_name(
				next_cx,
				"SSH Host alias for " .. preset.label,
				default_alias,
				function(): string
					return default_alias
				end,
				function(done_cx: WindowCx, alias: string)
					local entry = colab.build_ssh_config_entry(resolve_bin(), preset, alias)
					done_cx:copy(entry)
					done_cx:toast(
						"success",
						"Copied SSH config for " .. alias,
						"Paste into ~/.ssh/config, then use `tern ssh " .. alias .. "`."
					)
				end
			)
		end
	)
end

local function session_pick_item(s: colab.SessionInfo): PickItem
	if s.orphaned then
		return {
			id = s.key,
			label = "[?] " .. s.hardware .. " · " .. s.endpoint,
			detail = "untracked",
			icon = colab.hardware_icon(s.hardware, s.variant),
		}
	end
	local desc = s.hardware .. (if s.shape ~= "" then " (" .. s.shape .. ")" else "")
	if s.endpoint ~= "" then
		desc ..= " · " .. s.endpoint
	end
	return {
		id = s.key,
		label = s.name,
		detail = desc,
		icon = colab.hardware_icon(s.hardware, s.variant),
	}
end

local function stop_session_flow(cx: WindowCx)
	fetch_sessions(function(
		sessions: { colab.SessionInfo }?,
		err_kind: string?,
		err_detail: string?,
		fetch_cx: WindowCx?
	)
		local active_cx = fetch_cx or cx
		if err_kind ~= nil then
			toast_cli_error(active_cx, "Failed to list Colab sessions", err_kind, err_detail or "")
			return
		end
		local items: { PickItem } = {}
		local by_key: { [string]: colab.SessionInfo } = {}
		if sessions ~= nil then
			for _, s in ipairs(sessions) do
				by_key[s.key] = s
				table.insert(items, session_pick_item(s))
			end
		end
		if #items == 0 then
			active_cx:toast("info", "No active Colab sessions", nil)
			return
		end

		active_cx:pick({
			placeholder = "Stop Colab Session",
			items = items,
		}):next(function(item: PickItem?, _err: string?, next_cx: WindowCx?)
			if item == nil then
				return
			end
			local pick_cx = next_cx or active_cx
			local target = by_key[item.id]
			if target == nil then
				return
			end
			local label = if target.orphaned then target.endpoint else target.name
			pick_cx:toast("info", if target.orphaned then "Unassigning runtime…" else "Stopping Colab session…", label)
			stop_session_obj(pick_cx, target, true, function(ok: boolean, detail: string?, done_cx: WindowCx?)
				local stop_cx = done_cx or pick_cx
				if ok then
					stop_cx:toast("success", if target.orphaned then "Unassigned runtime" else "Stopped Colab session", label)
				elseif detail ~= MISSING_PYTHON_DETAIL then
					stop_cx:toast("error", "Failed to stop " .. label, detail or "")
				end
			end)
		end)
	end)
end

local function stop_batch_flow(cx: WindowCx, targets: { colab.SessionInfo }, op: string)
	local n = #targets
	local label = "Confirm stop " .. tostring(n) .. (if n == 1 then " runtime" else " runtimes")
	cx:pick({
		placeholder = label .. "?",
		items = {
			{ id = "confirm", label = label, icon = "stop" },
			{ id = "cancel", label = "Cancel" },
		},
	}):next(function(item: PickItem?, _err: string?, next_cx: WindowCx?)
		if item == nil or item.id ~= "confirm" then
			return
		end
		local active_cx = next_cx or cx
		active_cx:toast("info", "Stopping " .. tostring(n) .. " runtimes…", nil)

		local needs_py = false
		for _, t in ipairs(targets) do
			if t.orphaned then
				needs_py = true
				break
			end
		end

		local function run_all(py_bin: string?, run_cx: WindowCx?)
			local start_cx = run_cx or active_cx
			local next_idx = 1
			local in_flight = 0
			local ok_count = 0
			local fail_count = 0
			local first_err: string? = nil
			local py_retried = false

			local function launch_more()
				while in_flight < BATCH_CONCURRENCY and next_idx <= n do
					local target = targets[next_idx]
					next_idx += 1
					in_flight += 1
					stop_session_obj(start_cx, target, false, function(ok: boolean, detail: string?, done_cx: WindowCx?)
						in_flight -= 1
						if ok then
							ok_count += 1
						else
							fail_count += 1
							if detail == MISSING_PYTHON_DETAIL then
								first_err = "No Python with colab_cli found. Set TERN_COLAB_PYTHON or open the runtime in Browser to stop it."
							elseif not first_err then
								first_err = detail or target.endpoint
							end
						end
						if next_idx <= n then
							launch_more()
						elseif in_flight == 0 then
							local finish_cx = done_cx or start_cx
							local summary = "Stopped " .. tostring(ok_count) .. "/" .. tostring(n) .. " runtimes"
							if fail_count == 0 then
								finish_cx:toast("success", summary, nil)
							else
								finish_cx:toast("error", summary, first_err)
							end
							if ok_count > 0 then
								bump_mutation(op, nil)
							end
						end
					end, true, py_bin, not py_retried, function(next_py: string?)
						py_retried = true
						py_bin = next_py
					end)
				end
			end

			launch_more()
		end

		if needs_py then
			resolve_python_async(function(py_bin: string?, py_cx: WindowCx?)
				run_all(py_bin, py_cx or active_cx)
			end)
		else
			run_all(nil, active_cx)
		end
	end)
end

local function stop_orphans_flow(cx: WindowCx)
	fetch_sessions(function(
		sessions: { colab.SessionInfo }?,
		err_kind: string?,
		err_detail: string?,
		fetch_cx: WindowCx?
	)
		local active_cx = fetch_cx or cx
		if err_kind ~= nil then
			toast_cli_error(active_cx, "Failed to list Colab sessions", err_kind, err_detail or "")
			return
		end
		local orphans: { colab.SessionInfo } = {}
		for _, s in ipairs(sessions or {}) do
			if s.orphaned then
				table.insert(orphans, s)
			end
		end
		if #orphans == 0 then
			active_cx:toast("info", "No untracked Colab runtimes", nil)
			return
		end
		stop_batch_flow(active_cx, orphans, "stop-orphans")
	end)
end

local function stop_all_flow(cx: WindowCx)
	fetch_sessions(function(
		sessions: { colab.SessionInfo }?,
		err_kind: string?,
		err_detail: string?,
		fetch_cx: WindowCx?
	)
		local active_cx = fetch_cx or cx
		if err_kind ~= nil then
			toast_cli_error(active_cx, "Failed to list Colab sessions", err_kind, err_detail or "")
			return
		end
		if sessions == nil or #sessions == 0 then
			active_cx:toast("info", "No active Colab sessions", nil)
			return
		end
		stop_batch_flow(active_cx, sessions, "stop-all")
	end)
end

local function open_url_flow(cx: WindowCx, target_endpoint: string?)
	if target_endpoint ~= nil and target_endpoint ~= "" then
		local url = colab.build_colab_url(target_endpoint)
		if url == nil then
			cx:toast("error", "Invalid Colab endpoint", target_endpoint)
			return
		end
		cx:open(url)
		return
	end
	fetch_sessions(function(
		sessions: { colab.SessionInfo }?,
		err_kind: string?,
		err_detail: string?,
		fetch_cx: WindowCx?
	)
		local active_cx = fetch_cx or cx
		if err_kind ~= nil then
			toast_cli_error(active_cx, "Failed to list Colab sessions", err_kind, err_detail or "")
			return
		end
		local items: { PickItem } = {}
		local urls: { [string]: string } = {}
		for _, s in ipairs(sessions or {}) do
			local url = colab.build_colab_url(s.endpoint)
			if url ~= nil then
				urls[s.key] = url
				table.insert(items, session_pick_item(s))
			end
		end
		if #items == 0 then
			active_cx:toast("info", "No active Colab sessions with browser URLs", nil)
			return
		end
		active_cx:pick({
			placeholder = "Open Colab Session in Browser",
			items = items,
		}):next(function(item: PickItem?, _err: string?, next_cx: WindowCx?)
			if item == nil then
				return
			end
			local url = urls[item.id]
			if url ~= nil then
				(next_cx or active_cx):open(url)
			end
		end)
	end)
end

local function restart_kernel_flow(cx: WindowCx, target_name: string?)
	if target_name ~= nil and target_name ~= "" then
		local spec = colab.build_restart_kernel_spec(target_name)
		if spec == nil then
			cx:toast("error", "Invalid session name", target_name)
			return
		end
		cx:toast("info", "Restarting kernel…", target_name)
		run_spec(spec, function(_res: ProcessResult?, err_kind: string?, err_detail: string?, done_cx: WindowCx?)
			local finish_cx = done_cx or cx
			if err_kind ~= nil then
				toast_cli_error(finish_cx, "Failed to restart kernel for " .. target_name, err_kind, err_detail or "")
				return
			end
			bump_mutation("restart-kernel", target_name)
			finish_cx:toast("success", "Restarted kernel", target_name)
		end)
		return
	end
	fetch_sessions(function(
		sessions: { colab.SessionInfo }?,
		err_kind: string?,
		err_detail: string?,
		fetch_cx: WindowCx?
	)
		local active_cx = fetch_cx or cx
		if err_kind ~= nil then
			toast_cli_error(active_cx, "Failed to list Colab sessions", err_kind, err_detail or "")
			return
		end
		local items: { PickItem } = {}
		local names: { [string]: string } = {}
		for _, s in ipairs(sessions or {}) do
			if not s.orphaned and s.name ~= "?" then
				names[s.key] = s.name
				table.insert(items, session_pick_item(s))
			end
		end
		if #items == 0 then
			active_cx:toast("info", "No active named Colab sessions", nil)
			return
		end
		active_cx:pick({
			placeholder = "Restart Kernel for Session",
			items = items,
		}):next(function(item: PickItem?, _err: string?, next_cx: WindowCx?)
			if item == nil then
				return
			end
			local name = names[item.id]
			if name ~= nil then
				restart_kernel_flow(next_cx or active_cx, name)
			end
		end)
	end)
end

local function check_usage_flow(cx: WindowCx)
	run_colab({ "usage" }, 12000, function(
		res: ProcessResult?,
		err_kind: string?,
		err_detail: string?,
		done_cx: WindowCx?
	)
		local active_cx = done_cx or cx
		if err_kind ~= nil or res == nil then
			toast_cli_error(active_cx, "Failed to check Colab usage", err_kind or "failed", err_detail or "")
			return
		end
		local usage = colab.parse_usage(res.stdout)
		if usage == nil then
			active_cx:toast("info", "Colab Compute Units", colab.first_line(res.stdout))
			return
		end
		active_cx:toast(
			"info",
			"Compute Units: " .. usage.balance,
			"Rate: " .. usage.rate .. " · Active: " .. usage.assignments
		)
	end)
end

local function open_glimpse_panel(cx: WindowCx)
	local created = cx:new_block(BLOCK_ID, nil, "glimpse", { focus = true })
	if created ~= nil then
		glimpse_panes[created] = true
	end
end

local function open_sessions_panel(cx: WindowCx)
	local existing = find_sessions_pane(cx)
	if existing ~= nil then
		if is_glimpse_pane(cx, existing) then
			glimpse_panes[existing.pane] = nil
			cx.layout:close(existing.pane)
			return
		end
		if existing.floating or existing.parked then
			cx.layout:close(existing.pane)
		else
			cx.layout:focus(existing.pane)
			return
		end
	end

	open_glimpse_panel(cx)
end

local function toggle_dock_panel(cx: WindowCx)
	local existing = find_sessions_pane(cx)
	if existing == nil then
		open_glimpse_panel(cx)
		return
	end
	if is_glimpse_pane(cx, existing) or existing.floating then
		local anchor = find_tiled_anchor(cx, existing.pane)
		glimpse_panes[existing.pane] = nil
		local ok = cx.layout:dock(existing.pane, anchor, "right", { focus = true })
		if not ok then
			cx.layout:close(existing.pane)
			cx:new_block(BLOCK_ID, nil, "beside", if anchor ~= nil then { target = anchor } else nil)
		end
		return
	end
	cx.layout:close(existing.pane)
	open_glimpse_panel(cx)
end

tern.command({
	id = "open",
	title = "Colab: Toggle Popup Panel",
	icon = "server",
	group = "Colab",
	keys = { "alt+shift+cmd+c" },
	available = desktop_available,
	run = open_sessions_panel,
})

tern.command({
	id = "toggle-dock",
	title = "Colab: Dock in Split / Popup",
	icon = "server",
	group = "Colab",
	available = desktop_available,
	run = toggle_dock_panel,
})

tern.command({
	id = "connect",
	title = "Colab: SSH Connect / Provision…",
	icon = "terminal",
	group = "Colab",
	keys = { "alt+shift+cmd+g" },
	available = desktop_available,
	run = start_connect_flow,
})

tern.command({
	id = "connect-rm",
	title = "Colab: Ephemeral SSH…",
	icon = "bolt",
	group = "Colab",
	available = desktop_available,
	run = start_ephemeral_flow,
})

tern.command({
	id = "stop",
	title = "Colab: Stop Session…",
	icon = "stop",
	group = "Colab",
	available = desktop_available,
	run = stop_session_flow,
})

tern.command({
	id = "stop-orphans",
	title = "Colab: Clean Untracked [?] Runtimes",
	icon = "stop",
	group = "Colab",
	available = desktop_available,
	run = stop_orphans_flow,
})

tern.command({
	id = "stop-all",
	title = "Colab: Stop All Runtimes",
	icon = "stop",
	group = "Colab",
	available = desktop_available,
	run = stop_all_flow,
})

tern.command({
	id = "open-url",
	title = "Colab: Open Session in Browser…",
	icon = "open",
	group = "Colab",
	available = desktop_available,
	run = function(cx: WindowCx)
		open_url_flow(cx, nil)
	end,
})

tern.command({
	id = "restart-kernel",
	title = "Colab: Restart Kernel…",
	icon = "repeat",
	group = "Colab",
	available = desktop_available,
	run = function(cx: WindowCx)
		restart_kernel_flow(cx, nil)
	end,
})

tern.command({
	id = "usage",
	title = "Colab: Check Compute Units",
	icon = "gauge",
	group = "Colab",
	available = desktop_available,
	run = check_usage_flow,
})

tern.command({
	id = "ssh-config",
	title = "Colab: Copy ~/.ssh/config Entry",
	icon = "copy",
	group = "Colab",
	available = desktop_available,
	run = start_ssh_config_flow,
})

tern.bind("alt+shift+cmd+c", "plugin.tern-colab.open")
tern.bind("alt+shift+cmd+g", "plugin.tern-colab.connect")

local function confirm_link_action(cx: WindowCx, label: string, icon: string, on_confirm: (WindowCx) -> ())
	cx:pick({
		placeholder = label .. "?",
		items = {
			{ id = "confirm", label = label, icon = icon },
			{ id = "cancel", label = "Cancel" },
		},
	}):next(function(item: PickItem?, _err: string?, next_cx: WindowCx?)
		if item == nil or item.id ~= "confirm" then
			return
		end
		on_confirm(next_cx or cx)
	end)
end

tern.route.link(function(link: LinkRequest, cx: WindowCx): RouteDecision?
	local prefix = "colab-ssh://"
	if string.sub(link.url, 1, #prefix) ~= prefix then
		return nil
	end
	if not is_desktop() then
		cx:toast("error", "Colab SSH requires desktop Tern", nil)
		return { handled = true }
	end

	local rest = string.sub(link.url, #prefix + 1)
	local qpos = string.find(rest, "?", 1, true)
	local action = if qpos ~= nil then string.sub(rest, 1, qpos - 1) else rest
	local qs = if qpos ~= nil then string.sub(rest, qpos + 1) else ""
	local q = colab.parse_query(qs)

	if action == "connect" then
		local name = colab.sanitize_name(q.session)
		if name == nil then
			cx:toast("error", "Invalid Colab session link", link.url)
			return { handled = true }
		end
		launch_ssh(cx, { session = name }, name)
		return { handled = true }
	elseif action == "new" then
		start_connect_flow(cx)
		return { handled = true }
	elseif action == "new-rm" then
		start_ephemeral_flow(cx)
		return { handled = true }
	elseif action == "stop" then
		if q.session and q.session ~= "" then
			local name = colab.sanitize_name(q.session)
			if name == nil then
				cx:toast("error", "Invalid Colab session name", q.session)
				return { handled = true }
			end
			local target: colab.SessionInfo = {
				key = "sess:" .. name,
				name = name,
				endpoint = "",
				hardware = "",
				shape = "",
				variant = "",
				orphaned = false,
				kind = "named",
				status = "UNKNOWN",
			}
			confirm_link_action(cx, "Confirm stop " .. name, "stop", function(confirm_cx: WindowCx)
				confirm_cx:toast("info", "Stopping Colab session…", name)
				stop_session_obj(confirm_cx, target, true, function(ok: boolean, detail: string?, done_cx: WindowCx?)
					local stop_cx = done_cx or confirm_cx
					if ok then
						stop_cx:toast("success", "Stopped Colab session", name)
					else
						stop_cx:toast("error", "Failed to stop " .. name, detail or "")
					end
				end)
			end)
		elseif q.endpoint and q.endpoint ~= "" then
			local ep = colab.sanitize_endpoint(q.endpoint)
			if ep == nil then
				cx:toast("error", "Invalid Colab endpoint", q.endpoint)
				return { handled = true }
			end
			local target: colab.SessionInfo = {
				key = "orphan:" .. ep,
				name = "?",
				endpoint = ep,
				hardware = "",
				shape = "",
				variant = "",
				orphaned = true,
				kind = "orphaned",
				status = "UNKNOWN",
			}
			confirm_link_action(cx, "Confirm unassign " .. ep, "stop", function(confirm_cx: WindowCx)
				confirm_cx:toast("info", "Unassigning runtime…", ep)
				stop_session_obj(confirm_cx, target, true, function(ok: boolean, detail: string?, done_cx: WindowCx?)
					local stop_cx = done_cx or confirm_cx
					if ok then
						stop_cx:toast("success", "Unassigned runtime", ep)
					elseif detail ~= MISSING_PYTHON_DETAIL then
						stop_cx:toast("error", "Failed to stop " .. ep, detail or "")
					end
				end)
			end)
		else
			stop_session_flow(cx)
		end
		return { handled = true }
	elseif action == "stop-orphans" then
		stop_orphans_flow(cx)
		return { handled = true }
	elseif action == "stop-all" then
		stop_all_flow(cx)
		return { handled = true }
	elseif action == "open-url" then
		if q.endpoint and q.endpoint ~= "" then
			open_url_flow(cx, q.endpoint)
		elseif q.session and q.session ~= "" then
			local target_name = colab.sanitize_name(q.session)
			if target_name == nil then
				cx:toast("error", "Invalid Colab session name", q.session)
				return { handled = true }
			end
			fetch_sessions(function(
				sessions: { colab.SessionInfo }?,
				err_kind: string?,
				err_detail: string?,
				fetch_cx: WindowCx?
			)
				local active_cx = fetch_cx or cx
				if err_kind ~= nil then
					toast_cli_error(active_cx, "Failed to list Colab sessions", err_kind, err_detail or "")
					return
				end
				for _, s in ipairs(sessions or {}) do
					if not s.orphaned and s.name == target_name then
						open_url_flow(active_cx, s.endpoint)
						return
					end
				end
				active_cx:toast("error", "Session not found", target_name)
			end)
		else
			open_url_flow(cx, nil)
		end
		return { handled = true }
	elseif action == "restart-kernel" then
		if q.session and q.session ~= "" then
			local name = colab.sanitize_name(q.session)
			if name == nil then
				cx:toast("error", "Invalid session name", q.session)
				return { handled = true }
			end
			confirm_link_action(cx, "Confirm restart kernel for " .. name, "repeat", function(confirm_cx: WindowCx)
				restart_kernel_flow(confirm_cx, name)
			end)
		else
			restart_kernel_flow(cx, nil)
		end
		return { handled = true }
	elseif action == "ssh-config" then
		start_ssh_config_flow(cx)
		return { handled = true }
	elseif action == "hide" then
		close_popup_panel(cx)
		return { handled = true }
	end

	cx:toast("error", "Unknown Colab action", action)
	return { handled = true }
end)
