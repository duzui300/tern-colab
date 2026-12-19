--!strict

local colab = require("../lib/colab")

local passed = 0
local failed = 0

local function assert_eq<T>(actual: T, expected: T, msg: string)
	if actual ~= expected then
		error(string.format("%s: expected %q, got %q", msg, tostring(expected), tostring(actual)), 2)
	end
end

local function assert_true(cond: boolean, msg: string)
	if not cond then
		error(msg, 2)
	end
end

local function test(name: string, fn: () -> ())
	local ok, err = (pcall :: any)(fn)
	if ok then
		passed += 1
	else
		failed += 1
		print(string.format("FAIL [%s]: %s", name, tostring(err)))
	end
end

test("trim strips surrounding whitespace", function()
	assert_eq(colab.trim("  hello\t\n "), "hello", "trim")
	assert_eq(colab.trim("   "), "", "trim blanks")
end)

test("shell_quote safely single-quotes POSIX arguments", function()
	assert_eq(colab.shell_quote(""), "''", "empty")
	assert_eq(colab.shell_quote("simple-arg_1.py"), "'simple-arg_1.py'", "plain word")
	assert_eq(colab.shell_quote("/path/with spaces/colab"), "'/path/with spaces/colab'", "spaces")
	assert_eq(colab.shell_quote("it's"), "'it'\\''s'", "single quote")
end)

test("sanitize_name accepts safe names and rejects metacharacters", function()
	assert_eq(colab.sanitize_name("train-t4_01.run"), "train-t4_01.run", "valid")
	assert_eq(colab.sanitize_name("  colab-v6e1  "), "colab-v6e1", "trimmed valid")
	assert_eq(colab.sanitize_name(nil), nil, "nil")
	assert_eq(colab.sanitize_name(""), nil, "empty")
	assert_eq(colab.sanitize_name("bad name"), nil, "space")
	assert_eq(colab.sanitize_name("bad;rm"), nil, "semicolon")
	assert_eq(colab.sanitize_name("$(whoami)"), nil, "subshell")
	assert_eq(colab.sanitize_name("a/b"), nil, "slash")
end)

test("url encode, decode, and parse_query round-trip", function()
	local raw = "exp 1+2=3&ok"
	local enc = colab.url_encode(raw)
	assert_eq(colab.url_decode(enc), raw, "round-trip")
	assert_eq(colab.url_decode("hello+world%21"), "hello world!", "plus and hex")
	local q = colab.parse_query("session=" .. colab.url_encode("my run") .. "&gpu=T4")
	assert_eq(q.session, "my run", "query session")
	assert_eq(q.gpu, "T4", "query gpu")
end)

test("candidate_bins prioritizes TERN_COLAB_BIN, HOME/.local/bin, and plugin_dir fallback", function()
	local bins = colab.candidate_bins(function(key: string): string?
		if key == "TERN_COLAB_BIN" then
			return "/custom/bin/colab"
		elseif key == "HOME" then
			return "/Users/tester"
		end
		return nil
	end)
	assert_eq(bins[1], "/custom/bin/colab", "override first")
	assert_eq(bins[2], "/Users/tester/.local/bin/colab", "HOME/.local/bin second")

	local derived = colab.candidate_bins(function(_key: string): string?
		return nil
	end, "/Users/alice/Documents/progs/tern-colab")
	assert_eq(derived[1], "/Users/alice/.local/bin/colab", "plugin_dir derives user home when HOME is nil")

	local dedup = colab.candidate_bins(function(key: string): string?
		if key == "TERN_COLAB_BIN" then
			return "/opt/homebrew/bin/colab"
		end
		return nil
	end)
	local count = 0
	for _, b in ipairs(dedup) do
		if b == "/opt/homebrew/bin/colab" then
			count += 1
		end
	end
	assert_eq(count, 1, "deduplicates identical candidates")

	local win = colab.candidate_bins(function(key: string): string?
		if key == "USERPROFILE" then
			return "C:\\Users\\tester"
		end
		return nil
	end)
	assert_eq(win[1], "C:\\Users\\tester/.local/bin/colab.exe", "windows exe first")
end)

test("parse_sessions parses named and orphaned Colab CLI lines", function()
	local out = table.concat({
		"[train-t4] https://8080-m-s-abc.us-west1.colab.dev | Hardware: T4 | Shape: HIGHMEM | Variant: GPU",
		"[?] https://8080-m-s-xyz.colab.dev | Hardware: A100 | Shape: STANDARD | Variant: GPU",
		"[tpu-run] ep-1 | Hardware: v6e1 | Shape: Standard | Variant: TPU",
	}, "\r\n")
	local sessions = colab.parse_sessions(out)
	assert_eq(#sessions, 3, "session count")
	assert_eq(sessions[1].name, "train-t4", "s1 name")
	assert_eq(sessions[1].hardware, "T4", "s1 hw")
	assert_eq(sessions[1].shape, "HIGHMEM", "s1 shape")
	assert_eq(sessions[1].variant, "GPU", "s1 variant")
	assert_eq(sessions[1].orphaned, false, "s1 not orphaned")

	assert_eq(sessions[2].name, "?", "s2 orphaned marker")
	assert_eq(sessions[2].orphaned, true, "s2 orphaned true")

	assert_eq(sessions[3].variant, "TPU", "s3 variant")
	assert_eq(#colab.parse_sessions("No active sessions.\n"), 0, "empty output")
end)

test("parse_usage parses balance, rate, and assignments", function()
	local out = table.concat({
		"Current balance: 98.42 compute units",
		"Usage rate: 1.96/hr",
		"Active assignments: 2",
	}, "\n")
	local usage = colab.parse_usage(out)
	assert_true(usage ~= nil, "usage parsed")
	if usage ~= nil then
		assert_eq(usage.balance, "98.42", "balance")
		assert_eq(usage.rate, "1.96/hr", "rate")
		assert_eq(usage.assignments, "2", "assignments")
	end
	assert_true(colab.parse_usage("unrecognized") == nil, "missing fields yields nil")
end)

test("presets lookup and hardware icons work", function()
	local t4 = colab.find_preset("t4")
	assert_true(t4 ~= nil, "t4 preset exists")
	if t4 ~= nil then
		assert_eq(t4.gpu, "T4", "t4 gpu flag")
		assert_eq(t4.high_mem, false, "t4 high_mem")
	end
	local a100h = colab.find_preset("a100-high")
	assert_true(a100h ~= nil, "a100-high preset exists")
	if a100h ~= nil then
		assert_eq(a100h.gpu, "A100", "a100 gpu flag")
		assert_eq(a100h.high_mem, true, "a100 high_mem")
	end
	assert_true(colab.find_preset("nonexistent") == nil, "unknown preset")
	assert_eq(colab.hardware_icon("T4", "GPU"), "bolt", "t4 gpu icon")
	assert_eq(colab.hardware_icon("A100", "GPU"), "flame", "a100 gpu icon")
	assert_eq(colab.hardware_icon("H100", "GPU"), "rocket", "h100 gpu icon")
	assert_eq(colab.hardware_icon("v6e1", "TPU"), "sparkle", "tpu icon")
	assert_eq(colab.hardware_icon("CPU", "DEFAULT"), "cpu", "cpu icon")
end)

test("build_ssh_command builds expected CLI arguments", function()
	local cmd = colab.build_ssh_command("/opt/bin/colab", {
		session = "ml-exp",
		gpu = "L4",
		high_mem = true,
		rm = true,
	})
	assert_eq(cmd, "'/opt/bin/colab' 'ssh' '-s' 'ml-exp' '--gpu' 'L4' '--high-mem' '--rm'", "quoted command")

	local spaced = colab.build_ssh_command("/Applications/Colab CLI/colab", {
		session = "box",
		tpu = "v5e1",
	})
	assert_eq(spaced, "'/Applications/Colab CLI/colab' 'ssh' '-s' 'box' '--tpu' 'v5e1'", "spaced binary command")
end)

test("build_ssh_config_entry generates ProxyCommand stanza", function()
	local t4 = colab.find_preset("t4-high")
	assert_true(t4 ~= nil, "t4-high exists")
	if t4 ~= nil then
		local entry = colab.build_ssh_config_entry("/Users/me/.local/bin/colab", t4, "colab-t4h")
		assert_true(string.find(entry, "Host colab-t4h", 1, true) ~= nil, "Host line")
		assert_true(string.find(entry, "ProxyCommand", 1, true) ~= nil, "ProxyCommand line")
		assert_true(string.find(entry, "--proxy-mode", 1, true) ~= nil, "--proxy-mode flag")
		assert_true(string.find(entry, "--gpu T4", 1, true) ~= nil, "--gpu flag")
		assert_true(string.find(entry, "--high-mem", 1, true) ~= nil, "--high-mem flag")
	end
end)

test("build_new_args builds `colab new` arguments from presets", function()
	local function args_for(preset_id: string): string
		local preset = colab.find_preset(preset_id)
		assert_true(preset ~= nil, preset_id .. " preset exists")
		if preset == nil then
			return ""
		end
		return table.concat(colab.build_new_args("ml-exp", preset), " ")
	end

	assert_eq(args_for("cpu"), "new -s ml-exp", "cpu")
	assert_eq(args_for("cpu-high"), "new -s ml-exp --high-mem", "cpu high-mem")
	assert_eq(args_for("t4-high"), "new -s ml-exp --gpu T4 --high-mem", "t4 high-mem")
	assert_eq(args_for("v5e1"), "new -s ml-exp --tpu v5e1", "tpu")
end)

test("classify_error categorizes auth and ssh key errors", function()
	local k1 = colab.classify_error(1, "Error: User is unauthenticated. Run login.", "")
	assert_eq(k1, "auth", "auth classified")
	local k2 = colab.classify_error(1, "Unsupported ssh-rsa key; ed25519 required", "")
	assert_eq(k2, "key", "key classified")
	local k3, d3 = colab.classify_error(2, "\n  connection reset by peer  \n", "")
	assert_eq(k3, "network", "connection reset classified as network")
	assert_eq(d3, "connection reset by peer", "first line detail")
	local k4, d4 = colab.classify_error(2, "\n  unexpected server error  \n", "")
	assert_eq(k4, "failed", "generic failed")
	assert_eq(d4, "unexpected server error", "generic first line detail")
end)

local UPDATE_BANNER = table.concat({
	"",
	"[colab] A new version of Colab CLI is available: 0.9.0 (current: 0.8.0)",
	"[colab] You can run 'colab update --install' to upgrade in place.",
	"[colab] Run 'uv tool upgrade google-colab-cli' to update.",
	'[colab] To silence this check, set "enable_update_check": false in ~/.config/colab-cli/settings.json',
	"",
}, "\n")

test("is_absolute_path recognizes POSIX and Windows drive paths", function()
	assert_eq(colab.is_absolute_path("/usr/local/bin/colab"), true, "posix abs")
	assert_eq(colab.is_absolute_path("C:\\Users\\tester\\colab.exe"), true, "win backslash")
	assert_eq(colab.is_absolute_path("D:/tools/python.exe"), true, "win slash")
	assert_eq(colab.is_absolute_path("colab"), false, "bare command")
	assert_eq(colab.is_absolute_path("./bin/colab"), false, "relative path")
end)

test("sanitize_endpoint accepts bare endpoints and rejects injection vectors", function()
	assert_eq(colab.sanitize_endpoint("m-s-abc123"), "m-s-abc123", "valid endpoint")
	assert_eq(colab.sanitize_endpoint("  ep_99-xyz  "), "ep_99-xyz", "trimmed valid")
	assert_eq(colab.sanitize_endpoint(nil), nil, "nil")
	assert_eq(colab.sanitize_endpoint(""), nil, "empty")
	assert_eq(colab.sanitize_endpoint("../x"), nil, "traversal")
	assert_eq(colab.sanitize_endpoint("a/b"), nil, "slash")
	assert_eq(colab.sanitize_endpoint("a;b"), nil, "semicolon")
	assert_eq(colab.sanitize_endpoint("a?x=1"), nil, "query")
	assert_eq(colab.sanitize_endpoint("a#frag"), nil, "fragment")
	assert_eq(colab.sanitize_endpoint("a:b"), nil, "colon")
	assert_eq(colab.sanitize_endpoint("a'b"), nil, "quote")
	assert_eq(colab.sanitize_endpoint("a b"), nil, "space")
	assert_eq(colab.sanitize_endpoint("https://8080-m-s-abc123.colab.dev"), nil, "url rejected")
end)

test("strip_update_banner removes auto-update noise without masking errors or data", function()
	local masked = UPDATE_BANNER .. "\nError: Unauthenticated request (401)\n"
	local k, d = colab.classify_error(1, masked, "")
	assert_eq(k, "auth", "banner does not mask auth kind")
	assert_eq(d, "Error: Unauthenticated request (401)", "banner stripped from detail")

	local banner_only = UPDATE_BANNER
	local k2, d2 = colab.classify_error(2, banner_only, "")
	assert_eq(k2, "failed", "banner only falls back to failed")
	assert_eq(d2, "colab exited with status 2", "banner only yields exit status")

	local sess_out = UPDATE_BANNER .. "[train-t4] m-s-abc123 | Hardware: T4 | Shape: STANDARD | Variant: GPU\n"
	local sessions = colab.parse_sessions(sess_out)
	assert_eq(#sessions, 1, "parse_sessions strips banner")
	assert_eq(sessions[1].name, "train-t4", "session name after banner")

	local usage_out = UPDATE_BANNER .. "Current balance: 42.50 compute units\nUsage rate: 1.50/hr\nActive assignments: 1\n"
	local usage = colab.parse_usage(usage_out)
	assert_true(usage ~= nil, "parse_usage strips banner")
	if usage ~= nil then
		assert_eq(usage.balance, "42.50", "usage balance after banner")
	end
end)

test("parse_sessions tolerates optional Status suffix and sets default kind/status", function()
	local out = table.concat({
		"[train-t4] m-s-abc123 | Hardware: T4 | Shape: HIGHMEM | Variant: GPU | Status: IDLE",
		"[?] m-s-xyz999 | Hardware: A100 | Shape: STANDARD | Variant: GPU | Status: BUSY (train.py)",
	}, "\n")
	local sessions = colab.parse_sessions(out)
	assert_eq(#sessions, 2, "count")
	assert_eq(sessions[1].variant, "GPU", "variant trims Status suffix")
	assert_eq(sessions[1].kind, "named", "named kind")
	assert_eq(sessions[1].status, "UNKNOWN", "default UNKNOWN status")
	assert_eq(sessions[2].kind, "orphaned", "orphaned kind")
end)

test("parse_status handles IDLE, BUSY, and indented Last Execution lines", function()
	local out = UPDATE_BANNER .. table.concat({
		"[train-t4] m-s-abc123 | Hardware: T4 | Shape: HIGHMEM | Variant: GPU | Status: IDLE",
		"  Last Execution: train.py | Cell: 3 at 12:00:00",
		"[eval-l4] m-s-def456 | Hardware: L4 | Shape: STANDARD | Variant: GPU | Status: BUSY (eval.py)",
		"[cpu-box] m-s-ghi789 | Hardware: CPU | Shape: STANDARD | Variant: DEFAULT | Status: IDLE",
	}, "\n")
	local statuses = colab.parse_status(out)
	assert_eq(#statuses, 3, "status count")
	assert_eq(statuses[1].name, "train-t4", "s1 name")
	assert_eq(statuses[1].status, "IDLE", "s1 status")
	assert_eq(statuses[1].running, nil, "s1 running nil")
	assert_eq(statuses[1].last_exec, "train.py | Cell: 3 at 12:00:00", "s1 last_exec")

	assert_eq(statuses[2].status, "BUSY", "s2 status")
	assert_eq(statuses[2].running, "eval.py", "s2 running")
	assert_eq(statuses[2].last_exec, nil, "s2 last_exec nil")

	assert_eq(statuses[3].status, "IDLE", "s3 status")
end)

test("merge_sessions enriches named sessions and respects ephemeral and orphaned precedence", function()
	local sessions = colab.parse_sessions(table.concat({
		"[train-t4] m-s-abc123 | Hardware: T4 | Shape: STANDARD | Variant: GPU",
		"[scratch-l4] m-s-def456 | Hardware: L4 | Shape: STANDARD | Variant: GPU",
		"[?] m-s-xyz999 | Hardware: A100 | Shape: STANDARD | Variant: GPU",
	}, "\n"))
	local statuses = colab.parse_status(table.concat({
		"[train-t4] m-s-abc123 | Hardware: T4 | Shape: STANDARD | Variant: GPU | Status: BUSY (fit.py)",
		"  Last Execution: fit.py at 10:15:00",
		"[?] m-s-xyz999 | Hardware: A100 | Shape: STANDARD | Variant: GPU | Status: IDLE",
	}, "\n"))
	local merged = colab.merge_sessions(sessions, statuses, { ["scratch-l4"] = true, ["?"] = true })
	assert_eq(merged[1].kind, "named", "train-t4 kind")
	assert_eq(merged[1].status, "BUSY", "train-t4 status")
	assert_eq(merged[1].running, "fit.py", "train-t4 running")
	assert_eq(merged[1].last_exec, "fit.py at 10:15:00", "train-t4 last_exec")
	assert_eq(merged[2].kind, "ephemeral", "scratch-l4 ephemeral")
	assert_eq(merged[3].kind, "orphaned", "orphan precedence over ephemeral_names")
	assert_eq(merged[3].status, "UNKNOWN", "orphan does not inherit named status")
	assert_eq(sessions[1].status, "UNKNOWN", "does not mutate input sessions")
end)

test("reconcile_refresh catches hidden auth failure on empty sessions", function()
	local outcome = colab.reconcile_refresh({
		sess_ok = true,
		sess_stdout = "[colab] No active sessions.\n",
		sess_stderr = "",
		sess_status = 0,
		usage_ok = false,
		usage_stdout = "",
		usage_stderr = UPDATE_BANNER .. "Error: invalid OAuth credentials",
		usage_err_status = 1,
		prev_sessions = nil,
		prev_usage = nil,
	})
	assert_eq(outcome.updated_sessions, false, "sessions retained when usage fails")
	assert_eq(outcome.problem_kind, "auth", "hidden auth failure surfaced")
	assert_eq(outcome.problem_detail, "Error: invalid OAuth credentials", "auth detail stripped")

	local prev_sessions = colab.parse_sessions("[keep-me] m-s-k1 | Hardware: T4 | Shape: STANDARD | Variant: GPU")
	local prev_usage = { balance = "50.0", rate = "0.00/hr", assignments = "1" }
	local failed = colab.reconcile_refresh({
		sess_ok = false,
		sess_stdout = "",
		sess_stderr = "network timeout",
		sess_status = 1,
		usage_ok = true,
		usage_stdout = "Current balance: 49.5\nUsage rate: 1.00/hr\nActive assignments: 1\n",
		prev_sessions = prev_sessions,
		prev_usage = prev_usage,
	})
	assert_eq(failed.updated_sessions, false, "sessions retained on failure")
	assert_true(failed.sessions ~= nil and #failed.sessions == 1, "kept prev_sessions")
	assert_true(failed.usage ~= nil and failed.usage.balance == "49.5", "updated usage")
	assert_eq(failed.problem_kind, "failed", "sess error classified")
end)

test("build_colab_url encodes bare endpoints and preserves https URLs", function()
	local url = colab.build_colab_url("m-s-abc123")
	assert_eq(
		url,
		"https://colab.research.google.com/notebooks/empty.ipynb?dbu=%2Ftun%2Fm%2Fm-s-abc123#datalabBackendUrl=https://colab.research.google.com/tun/m/m-s-abc123",
		"bare endpoint url"
	)
	local custom = colab.build_colab_url("m-s-abc123", "https://example.colab.test/")
	assert_eq(
		custom,
		"https://example.colab.test/notebooks/empty.ipynb?dbu=%2Ftun%2Fm%2Fm-s-abc123#datalabBackendUrl=https://example.colab.test/tun/m/m-s-abc123",
		"custom host trailing slash trimmed"
	)
	local direct = "https://colab.research.google.com/notebooks/empty.ipynb?dbu=custom"
	assert_eq(colab.build_colab_url(direct), direct, "https url returned verbatim")
	assert_eq(colab.build_colab_url("../bad"), nil, "invalid endpoint rejected")
	assert_eq(colab.build_colab_url("https://bad url/x"), nil, "whitespace url rejected")
end)

test("extract_shebang_python parses direct, quoted, and env shebangs", function()
	assert_eq(colab.extract_shebang_python("#!/opt/venv/bin/python3\nimport sys"), "/opt/venv/bin/python3", "direct")
	assert_eq(colab.extract_shebang_python('#!"/path with spaces/python3.12"\r\n'), "/path with spaces/python3.12", "quoted")
	assert_eq(colab.extract_shebang_python("#!/usr/bin/env python3\n"), "python3", "env python3")
	assert_eq(colab.extract_shebang_python("#!/usr/bin/env -S python3 -u\n"), "python3", "env -S")
	assert_eq(colab.extract_shebang_python("#!/bin/sh\n"), nil, "non-python ignored")
	assert_eq(colab.extract_shebang_python("binary garbage"), nil, "missing shebang")
end)

test("candidate_pythons prioritizes overrides, Windows uv venv, and deduplicates", function()
	local win = colab.candidate_pythons("C:\\Users\\tester\\.local\\bin\\colab.exe", function(k: string): string?
		if k == "TERN_COLAB_PYTHON" then
			return "D:\\custom\\python.exe"
		elseif k == "APPDATA" then
			return "C:\\Users\\tester\\AppData\\Roaming"
		elseif k == "LOCALAPPDATA" then
			return "C:\\Users\\tester\\AppData\\Local"
		end
		return nil
	end, "windows", nil)
	assert_eq(win[1], "D:\\custom\\python.exe", "env override first")
	assert_eq(win[2], "C:\\Users\\tester\\AppData\\Roaming/uv/tools/google-colab-cli/Scripts/python.exe", "appdata uv venv second")
	assert_eq(win[3], "C:\\Users\\tester\\AppData\\Local/uv/tools/google-colab-cli/Scripts/python.exe", "localappdata uv venv third")

	local posix = colab.candidate_pythons("/home/tester/.local/bin/colab", function(k: string): string?
		if k == "HOME" then
			return "/home/tester"
		end
		return nil
	end, "linux", "#!/home/tester/.local/share/uv/tools/google-colab-cli/bin/python\n")
	assert_eq(posix[1], "/home/tester/.local/share/uv/tools/google-colab-cli/bin/python", "shebang first")
	local uv_count = 0
	for _, p in ipairs(posix) do
		if p == "/home/tester/.local/share/uv/tools/google-colab-cli/bin/python" then
			uv_count += 1
		end
	end
	assert_eq(uv_count, 1, "deduplicates shebang and uv path")
end)

test("build_unassign_spec passes endpoint via argv and never interpolates code", function()
	local spec = colab.build_unassign_spec("/opt/py/python3", "m-s-abc123")
	assert_true(spec ~= nil, "valid spec created")
	if spec ~= nil then
		assert_eq(spec.kind, "python", "python kind")
		assert_eq(spec.args[1], "/opt/py/python3", "py bin")
		assert_eq(spec.args[2], "-c", "-c flag")
		assert_true(string.find(spec.args[3], "m-s-abc123", 1, true) == nil, "endpoint not interpolated into script")
		assert_true(string.find(spec.args[3], "sys.argv[1]", 1, true) ~= nil, "script reads sys.argv[1]")
		assert_eq(spec.args[4], "m-s-abc123", "endpoint passed as args[4]")
		assert_eq(spec.timeout_ms, 20000, "timeout")
	end
	assert_eq(colab.build_unassign_spec("/opt/py/python3", "a;os.system('x')"), nil, "injection rejected")
	assert_eq(colab.build_unassign_spec("", "m-s-abc123"), nil, "empty py rejected")
end)

test("build_stop_spec and build_restart_kernel_spec validate inputs", function()
	local parsed = colab.parse_sessions(table.concat({
		"[train-t4] m-s-abc123 | Hardware: T4 | Shape: STANDARD | Variant: GPU",
		"[?] m-s-xyz999 | Hardware: A100 | Shape: STANDARD | Variant: GPU",
	}, "\n"))
	local named_spec, named_err = colab.build_stop_spec(parsed[1], nil)
	assert_eq(named_err, nil, "named stop ok")
	assert_true(named_spec ~= nil and named_spec.kind == "cli" and named_spec.args[3] == "train-t4", "named cli args")

	local orph_no_py, orph_err = colab.build_stop_spec(parsed[2], nil)
	assert_eq(orph_no_py, nil, "orphan requires py_bin")
	assert_true(orph_err ~= nil, "reason provided")

	local orph_spec, orph_ok_err = colab.build_stop_spec(parsed[2], "/opt/py/python")
	assert_eq(orph_ok_err, nil, "orphan stop ok with py_bin")
	assert_true(orph_spec ~= nil and orph_spec.kind == "python" and orph_spec.args[4] == "m-s-xyz999", "orphan argv")

	local rk = colab.build_restart_kernel_spec("train-t4")
	assert_true(rk ~= nil and rk.args[1] == "restart-kernel" and rk.args[3] == "train-t4", "restart-kernel spec")
	assert_eq(colab.build_restart_kernel_spec("bad;name"), nil, "restart-kernel rejects unsafe name")
end)

test("filter_sessions and count_kinds match pill tabs", function()
	local parsed = colab.parse_sessions(table.concat({
		"[train-t4] m-s-1 | Hardware: T4 | Shape: STANDARD | Variant: GPU",
		"[temp-l4] m-s-2 | Hardware: L4 | Shape: STANDARD | Variant: GPU",
		"[?] m-s-3 | Hardware: A100 | Shape: STANDARD | Variant: GPU",
	}, "\n"))
	local merged = colab.merge_sessions(parsed, nil, { ["temp-l4"] = true })
	local counts = colab.count_kinds(merged)
	assert_eq(counts.total, 3, "total")
	assert_eq(counts.named, 2, "named includes ephemeral")
	assert_eq(counts.ephemeral, 1, "ephemeral")
	assert_eq(counts.orphaned, 1, "orphaned")
	assert_eq(#colab.filter_sessions(merged, "all"), 3, "all tab")
	assert_eq(#colab.filter_sessions(merged, "named"), 2, "named tab")
	assert_eq(#colab.filter_sessions(merged, "orphaned"), 1, "orphaned tab")
end)

test("confirm_prompt covers single, batch, and restart actions", function()
	local parsed = colab.parse_sessions(table.concat({
		"[train-t4] m-s-1 | Hardware: T4 | Shape: STANDARD | Variant: GPU",
		"[?] m-s-2 | Hardware: A100 | Shape: STANDARD | Variant: GPU",
	}, "\n"))
	local p1 = colab.confirm_prompt({ kind = "stop_one", session = parsed[1] })
	assert_eq(p1.tone, "error", "stop_one tone")
	assert_eq(p1.confirm_label, "Stop", "stop_one label")

	local p2 = colab.confirm_prompt({ kind = "stop_one", session = parsed[2] })
	assert_eq(p2.confirm_label, "Unassign", "orphan stop_one label")

	local p3 = colab.confirm_prompt({ kind = "stop_orphans", targets = { parsed[2] } })
	assert_eq(p3.tone, "error", "stop_orphans tone")
	assert_true(string.find(p3.title, "1 untracked runtime", 1, true) ~= nil, "singular count")

	local p4 = colab.confirm_prompt({ kind = "stop_all", targets = parsed })
	assert_eq(p4.confirm_label, "Stop All (2)", "stop_all label")

	local p5 = colab.confirm_prompt({ kind = "restart_kernel", session = parsed[1] })
	assert_eq(p5.tone, "warning", "restart tone")
end)

test("build_unassign_spec handles EOFError as auth and preserves argv safety", function()
	local spec = colab.build_unassign_spec("/opt/py/python3", "m-s-abc123")
	assert_true(spec ~= nil, "valid spec created")
	if spec ~= nil then
		local eof_pos = string.find(spec.args[3], "except EOFError:", 1, true)
		local exc_pos = string.find(spec.args[3], "except Exception as e:", 1, true)
		assert_true(eof_pos ~= nil and exc_pos ~= nil and eof_pos < exc_pos, "EOFError caught before Exception")
		local msg = string.match(spec.args[3], 'print%("([^"]+)"')
		assert_true(msg ~= nil, "EOFError message printed")
		if msg ~= nil then
			local kind, detail = colab.classify_error(1, msg, "")
			assert_eq(kind, "auth", "EOFError stderr classified as auth")
			assert_eq(detail, msg, "EOFError detail preserved")
		end
	end
end)

test("next_mutation increments seq safely from nil or prior record", function()
	local m1 = colab.next_mutation(nil, "new", "train-t4", 100)
	assert_eq(m1.seq, 1, "initial seq")
	assert_eq(m1.op, "new", "op")
	assert_eq(m1.target, "train-t4", "target")
	assert_eq(m1.at, 100, "at")

	local m2 = colab.next_mutation(m1, "stop", "train-t4", 200)
	assert_eq(m2.seq, 2, "incremented seq")
end)

test("mutation_key builds stable keys and detects same-seq races", function()
	assert_eq(colab.mutation_key(nil), "", "nil invalid")
	assert_eq(colab.mutation_key("bad"), "", "string invalid")
	assert_eq(colab.mutation_key({ seq = 1, op = "new" }), "", "missing at invalid")
	assert_eq(colab.mutation_key({ seq = 1, at = 100, op = "stop", target = "train-t4" }), "1:100:stop:train-t4", "full key")
	assert_eq(colab.mutation_key({ seq = 1, at = 100, op = "stop-all", target = nil }), "1:100:stop-all:", "nil target")

	local host_write = colab.next_mutation(nil, "stop", "a", 100)
	local window_write = colab.next_mutation(nil, "new", "b", 100)
	assert_eq(host_write.seq, window_write.seq, "same seq race setup")
	assert_true(colab.mutation_key(host_write) ~= colab.mutation_key(window_write), "distinct keys despite same seq")
end)

test("format_widget_view formats idle, burning, orphan, low CU, empty, and error states", function()
	local empty = colab.format_widget_view(nil, nil, nil)
	assert_eq(empty.text, "Colab", "empty text")
	assert_eq(empty.tone, "muted", "empty tone")

	local err = colab.format_widget_view({ balance = "98.42", rate = "1.96/hr", assignments = "1" }, nil, "auth")
	assert_eq(err.text, "Colab (!)", "error text")
	assert_eq(err.tone, "warning", "error tone")

	local idle = colab.format_widget_view({ balance = "98.42", rate = "0.00/hr", assignments = "0" }, nil, nil)
	assert_eq(idle.text, "98.4 CU", "idle text")
	assert_eq(idle.tone, "muted", "idle tone")

	local burning = colab.format_widget_view({ balance = "98.42", rate = "1.96/hr", assignments = "1" }, nil, nil)
	assert_eq(burning.text, "98.4 CU · 1.96/hr", "burning text")
	assert_eq(burning.tone, "accent", "burning tone")

	local orphans = colab.parse_sessions("[?] m-s-abc123 | Hardware: T4 | Shape: STANDARD | Variant: GPU")
	local with_orph = colab.format_widget_view({ balance = "98.42", rate = "1.96/hr", assignments = "1" }, orphans, nil)
	assert_eq(with_orph.text, "98.4 CU · 1.96/hr · 1?", "orphan suffix")
	assert_eq(with_orph.tone, "warning", "orphan warning tone")

	local low = colab.format_widget_view({ balance = "8.50", rate = "0.00/hr", assignments = "0" }, nil, nil)
	assert_eq(low.tone, "warning", "low balance warning tone")
end)

test("extract_error_detail and classify_error handle wrapped Rich Unicode and ASCII SSL tracebacks", function()
	local unicode_tb = table.concat({
		"┌───────────────────── Traceback (most recent call last) ──────────────────────┐",
		"│ C:\\Users\\u\\.venv\\Lib\\site-packages\\google\\oauth2\\credentials.py:401          │",
		"│   ssh key note: ed25519 check in frame                                       │",
		"└──────────────────────────────────────────────────────────────────────────────┘",
		"SSLError: [SSL: UNEXPECTED_EOF_WHILE_READING] EOF occurred in violation of ",
		"protocol (_ssl.c:1032)",
	}, "\n")
	local expected = "SSLError: [SSL: UNEXPECTED_EOF_WHILE_READING] EOF occurred in violation of protocol (_ssl.c:1032)"
	assert_eq(colab.extract_error_detail(unicode_tb), expected, "unicode traceback unwrapped")
	local uk, ud = colab.classify_error(1, unicode_tb, "")
	assert_eq(uk, "network", "unicode SSL traceback classified as network")
	assert_eq(ud, expected, "unicode SSL detail preserved")

	local ascii_tb = table.concat({
		"+--------------------- Traceback (most recent call last) ----------------------+",
		"| C:\\Users\\u\\.venv\\Lib\\site-packages\\google\\oauth2\\credentials.py:401          |",
		"|   ed25519 mentioned in traceback body                                        |",
		"--------------------------------------------------------------------------------",
		"SSLError: [SSL: UNEXPECTED_EOF_WHILE_READING] EOF occurred in violation of ",
		"protocol (_ssl.c:1032)",
	}, "\n")
	assert_eq(colab.extract_error_detail(ascii_tb), expected, "ascii traceback unwrapped")
	local ak, ad = colab.classify_error(1, ascii_tb, "")
	assert_eq(ak, "network", "ascii SSL traceback classified as network")
	assert_eq(ad, expected, "ascii SSL detail preserved")
end)

test("classify_error treats timed_out as network", function()
	local kind, detail = colab.classify_error(-1, "", "", true)
	assert_eq(kind, "network", "timed_out kind")
	assert_eq(detail, "Command timed out waiting for Google Colab", "timed_out detail")
end)

test("reconcile_refresh retains prev_sessions when empty sessions pairs with network usage failure", function()
	local prev_sessions = colab.parse_sessions("[train-t4] m-s-keep | Hardware: T4 | Shape: STANDARD | Variant: GPU")
	local outcome = colab.reconcile_refresh({
		sess_ok = true,
		sess_stdout = "[colab] No active sessions.\n",
		sess_stderr = "",
		sess_status = 0,
		usage_ok = false,
		usage_stdout = "",
		usage_stderr = "SSLError: [SSL: UNEXPECTED_EOF_WHILE_READING] EOF occurred in violation of protocol",
		usage_err_status = 1,
		prev_sessions = prev_sessions,
		prev_usage = nil,
	})
	assert_eq(outcome.updated_sessions, false, "empty list not authoritative on network failure")
	assert_true(outcome.sessions ~= nil and #outcome.sessions == 1 and outcome.sessions[1].endpoint == "m-s-keep", "prev_sessions retained")
	assert_eq(outcome.problem_kind, "network", "network problem surfaced")
end)

test("merge_sessions refuses mismatched endpoint status and preserves prev_sessions when statuses is nil", function()
	local replaced = colab.parse_sessions("[train-t4] m-s-new | Hardware: T4 | Shape: STANDARD | Variant: GPU")
	local old_status = colab.parse_status(table.concat({
		"[train-t4] m-s-old | Hardware: T4 | Shape: STANDARD | Variant: GPU | Status: BUSY (old.py)",
		"  Last Execution: old.py at 09:00:00",
	}, "\n"))
	local after_replace = colab.merge_sessions(replaced, old_status, nil)
	assert_eq(after_replace[1].status, "UNKNOWN", "does not attach old endpoint BUSY status")
	assert_eq(after_replace[1].running, nil, "does not attach old endpoint running command")

	local prev = colab.merge_sessions(
		colab.parse_sessions("[train-t4] m-s-old | Hardware: T4 | Shape: STANDARD | Variant: GPU"),
		old_status,
		nil
	)
	local same_ep = colab.parse_sessions("[train-t4] m-s-old | Hardware: T4 | Shape: STANDARD | Variant: GPU")
	local preserved = colab.merge_sessions(same_ep, nil, nil, prev)
	assert_eq(preserved[1].status, "BUSY", "preserves status for matching name+endpoint")
	assert_eq(preserved[1].running, "old.py", "preserves running for matching name+endpoint")
	assert_eq(preserved[1].last_exec, "old.py at 09:00:00", "preserves last_exec for matching name+endpoint")

	local diff_ep = colab.merge_sessions(replaced, nil, nil, prev)
	assert_eq(diff_ep[1].status, "UNKNOWN", "does not carry prev status to different endpoint")
end)

test("build_colab_url allowlists Colab hosts and rejects untrusted URLs", function()
	local prod = "https://colab.research.google.com/notebooks/empty.ipynb?dbu=custom"
	local runtime = "https://8080-m-s-abc123.us-west1.colab.dev/term"
	assert_eq(colab.build_colab_url(prod), prod, "colab.research.google.com allowed")
	assert_eq(colab.build_colab_url(runtime), runtime, "*.colab.dev allowed")
	assert_eq(colab.build_colab_url("https://evil.example/phish"), nil, "untrusted host rejected")
	assert_eq(colab.build_colab_url("https://user@colab.dev/x"), nil, "userinfo and bare colab.dev rejected")
	assert_eq(colab.build_colab_url("https://user@8080-m-s-abc.colab.dev/x"), nil, "userinfo on subdomain rejected")
	assert_eq(colab.build_colab_url("https://colab.research.google.com/x'y"), nil, "quote rejected")
end)

print(string.format("colab_spec: %d passed, %d failed", passed, failed))
if failed > 0 then
	error("tests failed")
end
