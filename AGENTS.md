# AGENTS.md

## What this fork is

This is a personal adaptation of [dbydd/tern-colab](https://github.com/dbydd/tern-colab) forked at commit `f9fc0d1`, version `0.2.0`. It is maintained on `main` in the user's own repository (`fork`, `https://github.com/duzui300/tern-colab.git`) for personal use.

It adds these local changes on top of upstream for Windows PowerShell and `google-colab-cli` `0.8.0`.

1. **PowerShell call operator and executable path.** `launch_ssh` in `window.luau` prepends `&` to the SSH command only when `tern.runtime.os` is `"windows"`. Tern runs pane commands through the login shell, which stays PowerShell. PowerShell needs the call operator before a quoted executable, or it exits with `UnexpectedToken`. Both halves treat drive-letter paths as absolute via `Colab.is_absolute_path`. `candidate_bins` includes `%USERPROFILE%/.local/bin/colab.exe`, `host.luau` falls back to `where.exe colab` on Windows, and `resolve_bin` ignores a cached bare `colab` from the host half.
2. **CLI `0.8.0` provisioning and ephemeral leases.** Interactive `colab ssh -s NEW` does not create a session, and `colab new -s NAME` has no duplicate-name check. `window.luau` checks `colab sessions` first, prevents concurrent duplicate `colab new` calls via `provisioning_names`, attaches when the name exists, and creates runtimes with `Colab.build_new_args`. Ephemeral leases persist in `tern.kv["ephemeral_panes"]`, stop through `pane_closed` plus a 2 s `cx.session:pane` poll, stop immediately if `launch_ssh` returns `nil`, clear on manual named stops, and flag leaked runtimes on restart.
3. **Comprehensive session management and orphan cleanup.** `colab stop -s` only resolves local `sessions.json`. Untracked `[?]` runtimes are stopped through `colab_cli.common.state.client.unassign(sys.argv[1])` using a resolved CLI venv Python (`TERN_COLAB_PYTHON`, `uv tool`, `pipx`, sibling, or POSIX shebang) with strict `sanitize_endpoint` validation and browser URL fallback (`build_colab_url`, host-allowlisted to `colab.research.google.com` and `*.colab.dev`). Destructive actions in the panel, palette, and `colab-ssh://` links require confirmation. `host.luau` renders a priority-ordered `tern.ui.table`, filter pills, inline confirm card, `ui.kv` inspector, leaked-runtime card, and `tern.chrome.widget("cu")`.
4. **Error handling and cross-VM sync.** `lib/colab.luau` strips the `google-colab-cli` auto-update banner, extracts unwrapped Rich Unicode and ASCII traceback lines via `extract_error_detail`, classifies TLS, network, and timeout errors before `auth` and `key`, and refuses to treat empty `colab sessions` output as authoritative when `colab usage` fails. `host.luau` queues overlapping refreshes with `pending_refresh`, retries read-only `sessions` and `usage` network failures once after 800 ms, passes `stdin = ""` to non-interactive subprocesses, matches `reconcile_confirm` and `merge_sessions` by endpoint, and watches composite `mutation_key` values in `tern.kv`.

## Remotes and workflow

- `origin` is upstream (`https://github.com/dbydd/tern-colab`), base commit `f9fc0d1`. Never push to `origin`.
- `fork` is the user's own repository (`https://github.com/duzui300/tern-colab.git`). Push personal updates to `fork` on `main` (and `windows-powershell` if kept). Do not open pull requests for personal updates.

To sync with upstream later, run these commands.

```sh
git fetch origin
git rebase origin/main
```

After a rebase, verify these local behaviors.

- Keep the `&` prefix block and the `tern.runtime.os == "windows"` guard in `launch_ssh`. Confirm the prefix lands after `colab.build_ssh_command` and reaches `open_ssh_pane`.
- Keep the `colab sessions` check, `provisioning_names`, `Colab.build_new_args`, `pane_closed`, and the 2 s `cx.session:pane` poll in `window.luau`. Re-thread fresh callback `cx` values if upstream changes `run_colab`, `fetch_sessions`, or `prompt_and_launch_preset`.
- Keep `build_ssh_argv`, `build_ssh_command`, and `build_ssh_config_entry` unchanged in `lib/colab.luau`.
- Keep the `e` key comment and `btn_new_rm` title (`"Provision a runtime that stops when its pane closes"`) in `host.luau`.

## Files

The fork changes are kept in `lib/colab.luau`, `host.luau`, `window.luau`, `tests/colab_spec.luau`, `plugin.toml`, `README.md`, and `AGENTS.md`. Do not create extra Luau runtime modules unless necessary.

## Tests

From the repo root, run either command.

```sh
luau tests/colab_spec.luau
lune run tests/colab_spec.luau
```

Expected output is `colab_spec: 35 passed, 0 failed`.

## End-to-end checks

Link the plugin and open a Tern window on Windows.

```sh
tern plugin link .
```

1. **New.** Run `Colab: SSH Connect / Provision…`, pick a preset, and leave the name blank or enter a fresh name. Confirm `colab new` provisions the runtime and the SSH pane starts with `& 'colab' 'ssh' -s <name>` without `UnexpectedToken`. Re-run with the same name and confirm Tern attaches instead of creating a second runtime.
2. **Ephemeral.** Run `Colab: Ephemeral SSH…` with a fresh name. Close the SSH pane and confirm `colab sessions` drops the runtime within a few seconds. Re-run with an existing name and confirm it is rejected.
3. **PowerShell quoting.** Run this standalone check.

   ```sh
   powershell.exe -NoProfile -Command "& 'colab' 'ssh' '--help'"
   ```

## Do not

- Do not push to `origin` or open PRs for personal changes. Push only to `fork`.
- Do not rely on bare `colab` for `run_colab`. Resolve `%USERPROFILE%/.local/bin/colab.exe` or set `TERN_COLAB_BIN`.
- Do not call `colab new` without checking `colab sessions` first and holding `provisioning_names`.
- Do not rely on `--rm` or `pane_closed` alone for ephemeral cleanup. Keep the 2 s pane poll and `tern.kv["ephemeral_panes"]` persistence.
- Do not interpolate endpoints into Python code strings. Validate with `sanitize_endpoint` and pass via `sys.argv[1]`.
- Do not commit personal data such as real session names, endpoints, compute-unit balances, proxy addresses, SSH keys, tokens, or local paths. Use placeholders such as `train-t4` and `m-s-abc123`.
- Do not link or reload the plugin while an edit is half-applied.
- Do not change Tern's login shell or the user's `~/.ssh/config` from this repo.
