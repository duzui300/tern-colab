--!strict
-- Shared helpers for tern-colab (used by host.luau, window.luau, and unit tests).

export type Preset = {
	id: string,
	label: string,
	detail: string,
	icon: string,
	gpu: string?,
	tpu: string?,
	high_mem: boolean,
}

export type SessionKind = "named" | "ephemeral" | "orphaned"
export type RuntimeStatus = "IDLE" | "BUSY" | "UNKNOWN"
export type FilterTab = "all" | "named" | "orphaned"

export type SessionInfo = {
	key: string,
	name: string,
	endpoint: string,
	hardware: string,
	shape: string,
	variant: string,
	orphaned: boolean,
	kind: SessionKind,
	status: RuntimeStatus,
	running: string?,
	last_exec: string?,
}

export type SessionStatus = {
	name: string,
	endpoint: string,
	hardware: string,
	shape: string,
	variant: string,
	status: RuntimeStatus,
	running: string?,
	last_exec: string?,
}

export type ConfirmAction =
	{ kind: "stop_one", session: SessionInfo }
	| { kind: "stop_orphans", targets: { SessionInfo } }
	| { kind: "stop_all", targets: { SessionInfo } }
	| { kind: "restart_kernel", session: SessionInfo }

export type ConfirmPrompt = {
	title: string,
	detail: string,
	confirm_label: string,
	tone: "warning" | "error",
}

export type KvMutation = {
	seq: number,
	op: string,
	target: string?,
	at: number,
}

export type EphemeralEntry = {
	session: string,
	window_key: string,
	created_at: number,
	status: "active" | "stopping" | "leaked",
}

export type CommandSpec = {
	kind: "cli" | "python",
	args: { string },
	timeout_ms: number,
}

export type RefreshInput = {
	sess_ok: boolean,
	sess_stdout: string,
	sess_stderr: string,
	sess_status: number,
	sess_timed_out: boolean?,
	usage_ok: boolean,
	usage_stdout: string,
	usage_stderr: string?,
	usage_err_status: number?,
	usage_timed_out: boolean?,
	status_ok: boolean?,
	status_stdout: string?,
	prev_sessions: { SessionInfo }?,
	prev_usage: UsageInfo?,
	ephemeral_names: { [string]: boolean }?,
}

export type RefreshOutcome = {
	sessions: { SessionInfo }?,
	usage: UsageInfo?,
	problem_kind: string?,
	problem_detail: string?,
	updated_sessions: boolean,
}

export type WidgetSnapshot = {
	bin: string?,
	sessions: { SessionInfo }?,
	usage: UsageInfo?,
	fetched: number?,
	problem_kind: string?,
}

export type WidgetSpecView = {
	text: string,
	icon: string,
	tone: string,
	title: string,
}

export type UsageInfo = {
	balance: string,
	rate: string,
	assignments: string,
}

export type SshLaunchOpts = {
	session: string?,
	gpu: string?,
	tpu: string?,
	high_mem: boolean?,
	rm: boolean?,
	proxy_mode: boolean?,
	identity: string?,
}

local Colab = {}

Colab.KV = {
	snapshot = "snapshot",
	resolved_bin = "resolved_bin",
	resolved_python = "resolved_python",
	ephemeral_panes = "ephemeral_panes",
	mutation = "mutation",
}

Colab.PRESETS = {
	{ id = "cpu", label = "CPU (Standard)", detail = "Default CPU runtime", icon = "cpu", gpu = nil, tpu = nil, high_mem = false },
	{ id = "cpu-high", label = "CPU (High-RAM)", detail = "High-memory CPU (Pro)", icon = "cpu", gpu = nil, tpu = nil, high_mem = true },
	{ id = "t4", label = "GPU T4", detail = "NVIDIA T4", icon = "bolt", gpu = "T4", tpu = nil, high_mem = false },
	{ id = "t4-high", label = "GPU T4 (High-RAM)", detail = "NVIDIA T4 · High-RAM", icon = "bolt", gpu = "T4", tpu = nil, high_mem = true },
	{ id = "l4", label = "GPU L4", detail = "NVIDIA L4", icon = "bolt", gpu = "L4", tpu = nil, high_mem = false },
	{ id = "g4", label = "GPU G4", detail = "NVIDIA G4", icon = "bolt", gpu = "G4", tpu = nil, high_mem = false },
	{ id = "a100", label = "GPU A100", detail = "NVIDIA A100", icon = "flame", gpu = "A100", tpu = nil, high_mem = false },
	{ id = "a100-high", label = "GPU A100 (High-RAM)", detail = "NVIDIA A100 · High-RAM", icon = "flame", gpu = "A100", tpu = nil, high_mem = true },
	{ id = "h100", label = "GPU H100", detail = "NVIDIA H100", icon = "rocket", gpu = "H100", tpu = nil, high_mem = false },
	{ id = "h100-high", label = "GPU H100 (High-RAM)", detail = "NVIDIA H100 · High-RAM", icon = "rocket", gpu = "H100", tpu = nil, high_mem = true },
	{ id = "v5e1", label = "TPU v5e1", detail = "Cloud TPU v5e", icon = "sparkle", gpu = nil, tpu = "v5e1", high_mem = false },
	{ id = "v6e1", label = "TPU v6e1", detail = "Cloud TPU v6e", icon = "sparkle", gpu = nil, tpu = "v6e1", high_mem = false },
} :: { Preset }

function Colab.trim(s: string): string
	local trimmed = string.gsub(s, "^%s+", "")
	trimmed = string.gsub(trimmed, "%s+$", "")
	return trimmed
end

function Colab.shell_quote(s: string): string
	return "'" .. string.gsub(s, "'", "'\\''") .. "'"
end

function Colab.is_absolute_path(path: string): boolean
	return string.sub(path, 1, 1) == "/" or string.match(path, "^%a:[/\\]") ~= nil
end

function Colab.sanitize_name(raw: string?): string?
	if raw == nil then
		return nil
	end
	local s = Colab.trim(raw)
	if s == "" then
		return nil
	end
	if string.match(s, "^[%w%.%-_]+$") == nil then
		return nil
	end
	return s
end

function Colab.sanitize_endpoint(raw: string?): string?
	if raw == nil then
		return nil
	end
	local s = Colab.trim(raw)
	if s == "" then
		return nil
	end
	if string.match(s, "^[%w%-_]+$") == nil then
		return nil
	end
	return s
end

function Colab.strip_update_banner(s: string): string
	if string.find(s, "[colab] A new version of Colab CLI is available", 1, true) == nil then
		return s
	end
	local kept: { string } = {}
	local in_banner = false
	local start = 1
	local len = #s
	while start <= len + 1 do
		local nl = string.find(s, "\n", start, true)
		local line: string
		if nl then
			line = string.sub(s, start, nl - 1)
			start = nl + 1
		else
			if start > len then
				break
			end
			line = string.sub(s, start)
			start = len + 1
		end
		local raw_line = string.gsub(line, "\r$", "")
		local trimmed = Colab.trim(raw_line)
		if string.find(trimmed, "^%[colab%] A new version of Colab CLI is available") then
			in_banner = true
		elseif in_banner then
			if trimmed == "" then
				in_banner = false
			elseif string.find(trimmed, "colab update --install", 1, true)
				or (string.find(trimmed, "Run '", 1, true) and string.find(trimmed, "to update", 1, true))
				or string.find(trimmed, '"enable_update_check": false', 1, true)
				or string.find(trimmed, "^%[colab%] You can run ")
				or string.find(trimmed, "^%[colab%] To silence this check")
			then
				-- Skip continuation lines belonging to the auto-update banner.
			else
				in_banner = false
				table.insert(kept, raw_line)
			end
		else
			table.insert(kept, raw_line)
		end
	end
	return table.concat(kept, "\n")
end

function Colab.url_encode(s: string): string
	local encoded = string.gsub(s, "([^%w%-_%.~])", function(ch: string): string
		return string.format("%%%02X", string.byte(ch))
	end)
	return encoded
end

function Colab.url_decode(s: string): string
	local with_spaces = string.gsub(s, "+", " ")
	local decoded = string.gsub(with_spaces, "%%(%x%x)", function(hex: string): string
		local code = tonumber(hex, 16)
		if code then
			return string.char(code)
		end
		return "%" .. hex
	end)
	return decoded
end

function Colab.parse_query(qs: string?): { [string]: string }
	local params: { [string]: string } = {}
	if qs == nil or qs == "" then
		return params
	end
	for pair in string.gmatch(qs, "[^&]+") do
		local k, v = string.match(pair, "^([^=]+)=(.*)$")
		if k and v then
			params[Colab.url_decode(k)] = Colab.url_decode(v)
		else
			params[Colab.url_decode(pair)] = ""
		end
	end
	return params
end

function Colab.resolve_home(getenv: (string) -> string?, plugin_dir: string?): string?
	local home = getenv("HOME")
	if home and home ~= "" then
		return home
	end
	if plugin_dir and plugin_dir ~= "" then
		local mac_home = string.match(plugin_dir, "^(/Users/[^/]+)")
		if mac_home then
			return mac_home
		end
		local linux_home = string.match(plugin_dir, "^(/home/[^/]+)")
		if linux_home then
			return linux_home
		end
	end
	return nil
end

function Colab.candidate_bins(getenv: (string) -> string?, plugin_dir: string?): { string }
	local out: { string } = {}
	local seen: { [string]: boolean } = {}
	local function add(path: string?)
		if path and path ~= "" and not seen[path] then
			seen[path] = true
			table.insert(out, path)
		end
	end

	add(getenv("TERN_COLAB_BIN"))
	local userprofile = getenv("USERPROFILE")
	if userprofile and userprofile ~= "" then
		add(userprofile .. "/.local/bin/colab.exe")
		add(userprofile .. "/.local/bin/colab")
	end
	local home = Colab.resolve_home(getenv, plugin_dir)
	if home then
		add(home .. "/.local/bin/colab")
		add(home .. "/.cargo/bin/colab")
	end
	add("/opt/homebrew/bin/colab")
	add("/usr/local/bin/colab")
	add("/usr/bin/colab")
	add("colab")
	return out
end

function Colab.parse_sessions(stdout: string): { SessionInfo }
	local clean = Colab.strip_update_banner(stdout)
	local list: { SessionInfo } = {}
	for line in string.gmatch(clean, "[^\r\n]+") do
		local name, endpoint, hw, shape, variant = string.match(
			line,
			"^%[([^%]]+)%]%s+([^%s|]+)%s*|%s*Hardware:%s*([^|]+)%s*|%s*Shape:%s*([^|]+)%s*|%s*Variant:%s*(.+)$"
		)
		if name and endpoint and hw and shape and variant then
			local clean_name = Colab.trim(name)
			local clean_endpoint = Colab.trim(endpoint)
			local variant_part = string.match(variant, "^([^|]+)%s*|%s*Status:%s*.*$") or variant
			local orphaned = clean_name == "?"
			table.insert(list, {
				key = if orphaned then "orphan:" .. clean_endpoint else "sess:" .. clean_name,
				name = clean_name,
				endpoint = clean_endpoint,
				hardware = Colab.trim(hw),
				shape = Colab.trim(shape),
				variant = Colab.trim(variant_part),
				orphaned = orphaned,
				kind = if orphaned then "orphaned" else "named",
				status = "UNKNOWN",
			})
		end
	end
	return list
end

function Colab.parse_status(stdout: string): { SessionStatus }
	local clean = Colab.strip_update_banner(stdout)
	local list: { SessionStatus } = {}
	local last: SessionStatus? = nil
	for line in string.gmatch(clean, "[^\r\n]+") do
		local name, endpoint, hw, shape, variant, status_raw = string.match(
			line,
			"^%[([^%]]+)%]%s+([^%s|]+)%s*|%s*Hardware:%s*([^|]+)%s*|%s*Shape:%s*([^|]+)%s*|%s*Variant:%s*([^|]+)%s*|%s*Status:%s*(.+)$"
		)
		if name and endpoint and hw and shape and variant and status_raw then
			local st_trim = Colab.trim(status_raw)
			local status: RuntimeStatus = "UNKNOWN"
			local running: string? = nil
			if st_trim == "IDLE" then
				status = "IDLE"
			elseif string.sub(st_trim, 1, 4) == "BUSY" then
				status = "BUSY"
				local inside = string.match(st_trim, "^BUSY%s*%((.*)%)%s*$")
				if inside then
					local r = Colab.trim(inside)
					if r ~= "" then
						running = r
					end
				end
			end
			local entry: SessionStatus = {
				name = Colab.trim(name),
				endpoint = Colab.trim(endpoint),
				hardware = Colab.trim(hw),
				shape = Colab.trim(shape),
				variant = Colab.trim(variant),
				status = status,
				running = running,
				last_exec = nil,
			}
			table.insert(list, entry)
			last = entry
		elseif last ~= nil then
			local exec_info = string.match(line, "^%s+Last Execution:%s*(.+)$")
			if exec_info then
				last.last_exec = Colab.trim(exec_info)
			end
		end
	end
	return list
end

function Colab.merge_sessions(
	sessions: { SessionInfo },
	statuses: { SessionStatus }?,
	ephemeral_names: { [string]: boolean }?,
	prev_sessions: { SessionInfo }?
): { SessionInfo }
	local by_name_ep: { [string]: SessionStatus } = {}
	local by_name_no_ep: { [string]: SessionStatus } = {}
	local by_name: { [string]: SessionStatus } = {}
	if statuses then
		for _, st in statuses do
			if st.name ~= "" and st.name ~= "?" then
				by_name[st.name] = st
				if st.endpoint ~= "" then
					by_name_ep[st.name .. "\0" .. st.endpoint] = st
				else
					by_name_no_ep[st.name] = st
				end
			end
		end
	end

	local prev_by_name_ep: { [string]: SessionInfo } = {}
	if statuses == nil and prev_sessions ~= nil then
		for _, p in prev_sessions do
			if not p.orphaned and p.name ~= "" and p.endpoint ~= "" then
				prev_by_name_ep[p.name .. "\0" .. p.endpoint] = p
			end
		end
	end

	local out: { SessionInfo } = {}
	for _, s in sessions do
		local st: SessionStatus? = nil
		local prev: SessionInfo? = nil
		if not s.orphaned then
			if statuses then
				if s.endpoint ~= "" then
					st = by_name_ep[s.name .. "\0" .. s.endpoint] or by_name_no_ep[s.name]
				else
					st = by_name[s.name]
				end
			elseif prev_sessions ~= nil and s.endpoint ~= "" then
				prev = prev_by_name_ep[s.name .. "\0" .. s.endpoint]
			end
		end
		local kind: SessionKind
		if s.orphaned then
			kind = "orphaned"
		elseif ephemeral_names and ephemeral_names[s.name] then
			kind = "ephemeral"
		else
			kind = "named"
		end
		table.insert(out, {
			key = s.key,
			name = s.name,
			endpoint = s.endpoint,
			hardware = s.hardware,
			shape = s.shape,
			variant = s.variant,
			orphaned = s.orphaned,
			kind = kind,
			status = if st then st.status elseif prev then prev.status else s.status,
			running = if st then st.running elseif prev then prev.running else s.running,
			last_exec = if st then st.last_exec elseif prev then prev.last_exec else s.last_exec,
		})
	end
	return out
end

function Colab.parse_usage(stdout: string): UsageInfo?
	local clean = Colab.strip_update_banner(stdout)
	local balance = string.match(clean, "Current balance:%s*([%d%.]+)")
	local rate = string.match(clean, "Usage rate:%s*([%d%.]+/hr)")
	local assignments = string.match(clean, "Active assignments:%s*(%d+)")
	if not balance and not rate and not assignments then
		return nil
	end
	return {
		balance = balance or "?",
		rate = rate or "?/hr",
		assignments = assignments or "?",
	}
end

function Colab.reconcile_refresh(input: RefreshInput): RefreshOutcome
	local usage: UsageInfo? = input.prev_usage
	if input.usage_ok then
		local parsed_usage = Colab.parse_usage(input.usage_stdout)
		if parsed_usage then
			usage = parsed_usage
		end
	end

	if input.sess_ok then
		local parsed = Colab.parse_sessions(input.sess_stdout)
		local statuses: { SessionStatus }? = nil
		if input.status_ok and input.status_stdout then
			statuses = Colab.parse_status(input.status_stdout)
		end
		local merged = Colab.merge_sessions(
			parsed,
			statuses,
			input.ephemeral_names,
			if statuses == nil then input.prev_sessions else nil
		)
		-- google-colab-cli 0.8.0 exits 0 with an empty list when auth fails and
		-- sessions.json is empty; cross-check the failing usage call and refuse to
		-- treat an empty list as authoritative on any usage error.
		if #merged == 0 and not input.usage_ok and input.usage_err_status ~= nil then
			local uk, ud = Colab.classify_error(
				input.usage_err_status,
				input.usage_stderr or "",
				input.usage_stdout,
				input.usage_timed_out
			)
			return {
				sessions = input.prev_sessions,
				usage = usage,
				problem_kind = uk,
				problem_detail = ud,
				updated_sessions = false,
			}
		end
		return {
			sessions = merged,
			usage = usage,
			problem_kind = nil,
			problem_detail = nil,
			updated_sessions = true,
		}
	end

	local sk, sd = Colab.classify_error(input.sess_status, input.sess_stderr, input.sess_stdout, input.sess_timed_out)
	return {
		sessions = input.prev_sessions,
		usage = usage,
		problem_kind = sk,
		problem_detail = sd,
		updated_sessions = false,
	}
end

function Colab.hardware_icon(hardware: string, variant: string): string
	local hw = string.upper(hardware)
	if hw == "H100" then
		return "rocket"
	elseif hw == "A100" then
		return "flame"
	elseif string.upper(variant) == "TPU" or string.sub(hw, 1, 1) == "V" then
		return "sparkle"
	elseif string.upper(variant) == "GPU" or hw == "T4" or hw == "L4" or hw == "G4" then
		return "bolt"
	end
	return "cpu"
end

function Colab.build_ssh_argv(bin: string, opts: SshLaunchOpts): { string }
	local argv: { string } = { bin, "ssh" }
	if opts.proxy_mode then
		table.insert(argv, "--proxy-mode")
	end
	local sess = Colab.sanitize_name(opts.session)
	if sess then
		table.insert(argv, "-s")
		table.insert(argv, sess)
	end
	if opts.gpu and opts.gpu ~= "" then
		table.insert(argv, "--gpu")
		table.insert(argv, opts.gpu)
	elseif opts.tpu and opts.tpu ~= "" then
		table.insert(argv, "--tpu")
		table.insert(argv, opts.tpu)
	end
	if opts.high_mem then
		table.insert(argv, "--high-mem")
	end
	if opts.rm then
		table.insert(argv, "--rm")
	end
	if opts.identity and opts.identity ~= "" then
		table.insert(argv, "-i")
		table.insert(argv, opts.identity)
	end
	return argv
end

function Colab.build_ssh_command(bin: string, opts: SshLaunchOpts): string
	local argv = Colab.build_ssh_argv(bin, opts)
	local parts: { string } = {}
	for i, arg in argv do
		parts[i] = Colab.shell_quote(arg)
	end
	return table.concat(parts, " ")
end

function Colab.build_ssh_config_entry(bin: string, preset: Preset, session_name: string?): string
	local alias = Colab.sanitize_name(session_name) or ("colab-" .. preset.id)
	local proxy_argv = Colab.build_ssh_argv(bin, {
		proxy_mode = true,
		session = alias,
		gpu = preset.gpu,
		tpu = preset.tpu,
		high_mem = preset.high_mem,
	})
	local quoted: { string } = {}
	for i, part in proxy_argv do
		if string.find(part, "[%s'\"]") then
			quoted[i] = Colab.shell_quote(part)
		else
			quoted[i] = part
		end
	end
	local lines = {
		"Host " .. alias,
		"  HostName colab-runtime",
		"  User root",
		"  ProxyCommand " .. table.concat(quoted, " "),
		"  StrictHostKeyChecking no",
		"  UserKnownHostsFile /dev/null",
		"  ServerAliveInterval 30",
	}
	return table.concat(lines, "\n")
end

function Colab.build_new_args(session_name: string, preset: Preset): { string }
	local args: { string } = { "new", "-s", session_name }
	if preset.gpu and preset.gpu ~= "" then
		table.insert(args, "--gpu")
		table.insert(args, preset.gpu)
	elseif preset.tpu and preset.tpu ~= "" then
		table.insert(args, "--tpu")
		table.insert(args, preset.tpu)
	end
	if preset.high_mem then
		table.insert(args, "--high-mem")
	end
	return args
end

function Colab.find_preset(id: string?): Preset?
	if not id then
		return nil
	end
	for _, p in Colab.PRESETS do
		if p.id == id then
			return p
		end
	end
	return nil
end

local BOX_PREFIXES = { "┌", "│", "└", "─", "╭", "╰", "├", "┤", "┬", "┴", "┼" }

local NETWORK_PATTERNS = {
	"unexpected_eof_while_reading",
	"sslerror",
	"ssleoferror",
	"proxyerror",
	"connectionerror",
	"readtimeout",
	"connection reset",
	"max retries exceeded",
	"eof occurred in violation of",
}

local AUTH_PATTERNS = {
	"oauth",
	"credentials",
	"login",
	"401",
	"unauthenticated",
}

local KEY_PATTERNS = {
	"no ssh public key",
	"unsupported key type",
	"ssh-rsa",
	"ed25519",
}

local function matches_any(lower: string, patterns: { string }): boolean
	for _, pat in patterns do
		if string.find(lower, pat, 1, true) ~= nil then
			return true
		end
	end
	return false
end

local function is_box_border_line(trimmed: string): boolean
	if trimmed == "" then
		return false
	end
	for _, p in BOX_PREFIXES do
		if string.sub(trimmed, 1, #p) == p then
			return true
		end
	end
	if string.sub(trimmed, 1, 3) == "+--" then
		return true
	end
	if string.sub(trimmed, 1, 1) == "|" then
		return true
	end
	if string.match(trimmed, "^%-%-%-+") ~= nil then
		return true
	end
	return false
end

function Colab.extract_error_detail(s: string): string
	local clean = Colab.strip_update_banner(s)
	local first_non_border = ""
	local has_traceback = false
	local exc_block: { string } = {}
	local last_exc_block: { string } = {}
	local block_open = false
	local saw_box_after_tb = false

	local start = 1
	local len = #clean
	while start <= len + 1 do
		local nl = string.find(clean, "\n", start, true)
		local line: string
		if nl then
			line = string.sub(clean, start, nl - 1)
			start = nl + 1
		else
			if start > len then
				break
			end
			line = string.sub(clean, start)
			start = len + 1
		end
		local raw_line = string.gsub(line, "\r$", "")
		local trimmed = Colab.trim(raw_line)
		local is_border = is_box_border_line(trimmed)

		if first_non_border == "" and trimmed ~= "" and not is_border then
			first_non_border = trimmed
		end

		if string.find(trimmed, "Traceback (most recent call last)", 1, true) ~= nil then
			has_traceback = true
			saw_box_after_tb = is_border
			exc_block = {}
			last_exc_block = {}
			block_open = false
		elseif is_border then
			if #exc_block > 0 then
				last_exc_block = exc_block
				exc_block = {}
			end
			if has_traceback then
				saw_box_after_tb = true
			end
			block_open = false
		elseif has_traceback then
			if trimmed == "" then
				if #exc_block > 0 then
					last_exc_block = exc_block
					exc_block = {}
				end
				block_open = false
			elseif string.find(trimmed, "^During handling of the above exception")
				or string.find(trimmed, "^The above exception was the direct cause")
			then
				if #exc_block > 0 then
					last_exc_block = exc_block
					exc_block = {}
				end
				block_open = false
			elseif saw_box_after_tb then
				if block_open or #last_exc_block == 0 then
					table.insert(exc_block, trimmed)
					block_open = true
				end
			else
				if string.match(raw_line, "^%S") ~= nil then
					table.insert(exc_block, trimmed)
					block_open = true
				elseif block_open then
					last_exc_block = exc_block
					exc_block = {}
					block_open = false
				end
			end
		end
	end

	if has_traceback then
		local chosen = if #exc_block > 0 then exc_block else last_exc_block
		if #chosen > 0 then
			return table.concat(chosen, " ")
		end
	end
	return first_non_border
end

function Colab.first_line(s: string): string
	local trimmed = Colab.trim(Colab.strip_update_banner(s))
	local line = string.match(trimmed, "^([^\r\n]+)")
	return line or trimmed
end

function Colab.classify_error(status: number, stderr: string, stdout: string, timed_out: boolean?): (string, string)
	if timed_out == true then
		return "network", "Command timed out waiting for Google Colab"
	end
	local clean_err = Colab.strip_update_banner(stderr)
	local clean_out = Colab.strip_update_banner(stdout)
	local err_has_content = Colab.trim(clean_err) ~= ""
	local primary = if err_has_content then clean_err else clean_out
	local secondary = if err_has_content then clean_out else clean_err
	local detail = Colab.extract_error_detail(primary)
	if detail == "" then
		detail = Colab.extract_error_detail(secondary)
	end
	if detail == "" then
		detail = "colab exited with status " .. tostring(status)
	end
	local detail_lower = string.lower(detail)
	if matches_any(detail_lower, NETWORK_PATTERNS) then
		return "network", detail
	end
	if matches_any(detail_lower, AUTH_PATTERNS) then
		return "auth", detail
	end
	if matches_any(detail_lower, KEY_PATTERNS) then
		return "key", detail
	end
	local combined = clean_err .. "\n" .. clean_out
	local combined_lower = string.lower(combined)
	local has_tb = string.find(combined_lower, "traceback (most recent call last)", 1, true) ~= nil
	if not has_tb then
		if matches_any(combined_lower, AUTH_PATTERNS) then
			return "auth", detail
		end
		if matches_any(combined_lower, KEY_PATTERNS) then
			return "key", detail
		end
	end
	return "failed", detail
end

function Colab.build_colab_url(endpoint: string, host: string?): string?
	local trimmed = Colab.trim(endpoint)
	if string.sub(trimmed, 1, 8) == "https://" then
		if string.find(trimmed, "[%s'\"]") ~= nil then
			return nil
		end
		local authority = string.match(trimmed, "^https://([^/%?#]+)")
		if not authority or authority == "" or string.find(authority, "@", 1, true) ~= nil then
			return nil
		end
		local host_part = string.match(authority, "^([^:]+)$") or string.match(authority, "^([^:]+):%d+$")
		if not host_part then
			return nil
		end
		local h = string.lower(host_part)
		if string.match(h, "^[%w%.%-]+$") == nil or string.find(h, "..", 1, true) ~= nil then
			return nil
		end
		if h == "colab.research.google.com" or string.match(h, "^[%w%-%.]+%.colab%.dev$") ~= nil then
			if string.sub(h, 1, 1) ~= "." then
				return trimmed
			end
		end
		return nil
	end
	local ep = Colab.sanitize_endpoint(trimmed)
	if not ep then
		return nil
	end
	local host_clean = string.gsub(Colab.trim(host or "https://colab.research.google.com"), "/+$", "")
	return host_clean
		.. "/notebooks/empty.ipynb?dbu="
		.. Colab.url_encode("/tun/m/" .. ep)
		.. "#datalabBackendUrl="
		.. host_clean
		.. "/tun/m/"
		.. ep
end

function Colab.extract_shebang_python(text: string): string?
	local first = string.match(text, "^([^\r\n]+)")
	if not first then
		return nil
	end
	local line = Colab.trim(string.gsub(first, "\r$", ""))
	if string.sub(line, 1, 2) ~= "#!" then
		return nil
	end
	local rest = Colab.trim(string.sub(line, 3))
	if rest == "" then
		return nil
	end
	local env_rest = string.match(rest, "^/usr/bin/env%s+(.+)$")
	if env_rest then
		rest = string.match(env_rest, "^%-S%s+(.+)$") or env_rest
		rest = Colab.trim(rest)
	end
	local token: string?
	local first_ch = string.sub(rest, 1, 1)
	if first_ch == '"' then
		token = string.match(rest, '^"([^"]+)"')
	elseif first_ch == "'" then
		token = string.match(rest, "^'([^']+)'")
	else
		token = string.match(rest, "^(%S+)")
	end
	if not token or token == "" then
		return nil
	end
	if string.find(string.lower(token), "python", 1, true) == nil then
		return nil
	end
	return token
end

function Colab.candidate_pythons(
	colab_bin: string?,
	getenv: (string) -> string?,
	os_name: string?,
	shebang_line: string?
): { string }
	local out: { string } = {}
	local seen: { [string]: boolean } = {}
	local function add(path: string?)
		if path and path ~= "" and not seen[path] then
			seen[path] = true
			table.insert(out, path)
		end
	end

	add(getenv("TERN_COLAB_PYTHON"))
	if shebang_line and shebang_line ~= "" then
		add(Colab.extract_shebang_python(shebang_line))
	end
	if os_name == "windows" then
		local appdata = getenv("APPDATA")
		if appdata and appdata ~= "" then
			add(appdata .. "/uv/tools/google-colab-cli/Scripts/python.exe")
		end
		local localappdata = getenv("LOCALAPPDATA")
		if localappdata and localappdata ~= "" then
			add(localappdata .. "/uv/tools/google-colab-cli/Scripts/python.exe")
		end
	end
	if colab_bin and Colab.is_absolute_path(colab_bin) then
		local dir = string.match(colab_bin, "^(.*)[/\\][^/\\]+$")
		if dir and dir ~= "" then
			if os_name == "windows" then
				add(dir .. "/python.exe")
				add(dir .. "/python")
			else
				add(dir .. "/python3")
				add(dir .. "/python")
			end
		end
	end
	if os_name ~= "windows" then
		local home = getenv("HOME")
		if home and home ~= "" then
			add(home .. "/.local/share/uv/tools/google-colab-cli/bin/python")
			add(home .. "/.local/pipx/venvs/google-colab-cli/bin/python")
		end
	end
	add("python3")
	add("python")
	return out
end

function Colab.build_unassign_spec(py_bin: string, endpoint: string): CommandSpec?
	if py_bin == "" then
		return nil
	end
	local ep = Colab.sanitize_endpoint(endpoint)
	if not ep then
		return nil
	end
	-- Pass the validated endpoint via sys.argv[1] so it is never interpolated into code.
	local script = table.concat({
		"import sys",
		"from colab_cli.common import state",
		"ep = sys.argv[1]",
		"try:",
		"    state.client.unassign(ep)",
		"except EOFError:",
		"    print(\"[colab] OAuth authentication required (or token refresh failed due to a network error); run 'colab usage' to verify\", file=sys.stderr)",
		"    sys.exit(1)",
		"except Exception as e:",
		"    print(f'[colab] Failed to unassign {ep}: {e}', file=sys.stderr)",
		"    sys.exit(1)",
		"print(f'[colab] Unassigned {ep}')",
	}, "\n")
	return {
		kind = "python",
		args = { py_bin, "-c", script, ep },
		timeout_ms = 20000,
	}
end

function Colab.build_stop_spec(session: SessionInfo, py_bin: string?): (CommandSpec?, string?)
	if not session.orphaned then
		local safe = Colab.sanitize_name(session.name)
		if not safe then
			return nil, "invalid session name"
		end
		return {
			kind = "cli",
			args = { "stop", "-s", safe },
			timeout_ms = 20000,
		}, nil
	end
	if not py_bin or py_bin == "" then
		return nil, "no compatible Python interpreter found for unassign"
	end
	local spec = Colab.build_unassign_spec(py_bin, session.endpoint)
	if not spec then
		return nil, "invalid orphaned endpoint"
	end
	return spec, nil
end

function Colab.build_restart_kernel_spec(session_name: string): CommandSpec?
	local safe = Colab.sanitize_name(session_name)
	if not safe then
		return nil
	end
	return {
		kind = "cli",
		args = { "restart-kernel", "-s", safe },
		timeout_ms = 20000,
	}
end

function Colab.filter_sessions(sessions: { SessionInfo }, tab: FilterTab): { SessionInfo }
	local out: { SessionInfo } = {}
	for _, s in sessions do
		if tab == "all" or (tab == "named" and not s.orphaned) or (tab == "orphaned" and s.orphaned) then
			table.insert(out, s)
		end
	end
	return out
end

function Colab.count_kinds(sessions: { SessionInfo }): { total: number, named: number, ephemeral: number, orphaned: number }
	local named = 0
	local ephemeral = 0
	local orphaned = 0
	for _, s in sessions do
		if s.orphaned then
			orphaned += 1
		else
			named += 1
			if s.kind == "ephemeral" then
				ephemeral += 1
			end
		end
	end
	return {
		total = #sessions,
		named = named,
		ephemeral = ephemeral,
		orphaned = orphaned,
	}
end

function Colab.confirm_prompt(action: ConfirmAction): ConfirmPrompt
	if action.kind == "stop_one" then
		local s = action.session
		if s.orphaned then
			return {
				title = "Unassign untracked runtime?",
				detail = s.hardware .. " · " .. s.endpoint .. " — stops the VM immediately.",
				confirm_label = "Unassign",
				tone = "error",
			}
		end
		local shape_suffix = if s.shape ~= "" then " · " .. s.shape else ""
		return {
			title = "Stop " .. s.name .. "?",
			detail = s.hardware .. shape_suffix .. " — unsaved VM state will be lost.",
			confirm_label = "Stop",
			tone = "error",
		}
	elseif action.kind == "stop_orphans" then
		local n = #action.targets
		return {
			title = "Clean " .. tostring(n) .. " untracked " .. (if n == 1 then "runtime" else "runtimes") .. "?",
			detail = "Calls Colab unassign on each orphaned [?] endpoint.",
			confirm_label = "Clean " .. tostring(n),
			tone = "error",
		}
	elseif action.kind == "stop_all" then
		local n = #action.targets
		return {
			title = "Stop all " .. tostring(n) .. " active " .. (if n == 1 then "runtime" else "runtimes") .. "?",
			detail = "Stops every named and untracked Colab runtime shown.",
			confirm_label = "Stop All (" .. tostring(n) .. ")",
			tone = "error",
		}
	end
	return {
		title = "Restart kernel for " .. action.session.name .. "?",
		detail = "In-memory Python variables and running cells will be reset.",
		confirm_label = "Restart",
		tone = "warning",
	}
end

function Colab.next_mutation(prev: any, op: string, target: string?, now: number): KvMutation
	local prev_seq = if type(prev) == "table" and type(prev.seq) == "number" then prev.seq else 0
	return {
		seq = prev_seq + 1,
		op = op,
		target = target,
		at = now,
	}
end

function Colab.mutation_key(mut: any): string
	if type(mut) ~= "table" or type(mut.seq) ~= "number" or type(mut.at) ~= "number" or type(mut.op) ~= "string" then
		return ""
	end
	local target = if type(mut.target) == "string" then mut.target else ""
	return tostring(mut.seq) .. ":" .. tostring(mut.at) .. ":" .. mut.op .. ":" .. target
end

function Colab.format_widget_view(usage: UsageInfo?, sessions: { SessionInfo }?, problem_kind: string?): WidgetSpecView
	local orphans = 0
	if sessions then
		for _, s in sessions do
			if s.orphaned then
				orphans += 1
			end
		end
	end
	if problem_kind ~= nil then
		return {
			text = "Colab (!)",
			icon = "warn",
			tone = "warning",
			title = "Colab error: " .. problem_kind,
		}
	end
	if not usage then
		if orphans > 0 then
			return {
				text = "Colab · " .. tostring(orphans) .. "?",
				icon = "server",
				tone = "warning",
				title = tostring(orphans) .. " untracked Colab runtime(s)",
			}
		end
		return {
			text = "Colab",
			icon = "server",
			tone = "muted",
			title = "Open Colab Sessions",
		}
	end
	local balance_num = tonumber(usage.balance)
	local rate_num = tonumber(string.match(usage.rate, "^[%d%.]+")) or 0
	local bal_str = if balance_num then string.format("%.1f", balance_num) else usage.balance
	local text = bal_str .. " CU"
	if rate_num > 0 then
		text ..= " · " .. usage.rate
	end
	if orphans > 0 then
		text ..= " · " .. tostring(orphans) .. "?"
	end
	local tone = if orphans > 0 or (balance_num ~= nil and balance_num < 10)
		then "warning"
		elseif rate_num > 0 then "accent"
		else "muted"
	local title = "Balance: " .. usage.balance .. " CU · Rate: " .. usage.rate .. " · Active: " .. usage.assignments
	if orphans > 0 then
		title ..= " · Untracked: " .. tostring(orphans)
	end
	return {
		text = text,
		icon = "server",
		tone = tone,
		title = title,
	}
end

return Colab
