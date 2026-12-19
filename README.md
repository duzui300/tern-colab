# tern-colab

> Personal adaptation of [dbydd/tern-colab](https://github.com/dbydd/tern-colab) tailored for personal Windows PowerShell and `google-colab-cli` `0.8.0` use. This fork is maintained on `main` for personal use rather than upstream submission.

Google Colab runtime provisioning, session management, and SSH launcher plugin for [Tern](https://docs.stencil.so/tern/index.html), backed by Google's official [`google-colab-cli`](https://github.com/googlecolab/google-colab-cli) (`colab`).

![tern-colab popup panel](assets/screenshot.png)

## Features

- **Centered popup dashboard (`glimpse`)**: Press `Alt+Shift+Cmd+C` to open the `tern-colab.sessions` panel over the active tab without disturbing your split layout. Click outside, press `q` or `Esc`, or press `Alt+Shift+Cmd+C` again to dismiss. Use `Colab: Dock in Split / Popup` to dock it into a right split.
- **Session management table and inspector**: View named, ephemeral, and untracked `[?]` runtimes in a priority-ordered table that drops low-priority columns (`Shape`, `Endpoint`) in narrow docks. Filter with **All**, **Named**, and **Untracked**. Inspect endpoint, hardware, kind, `IDLE`/`BUSY` status, and last execution from `colab status`.
- **Close untracked `[?]` runtimes**: Stop sessions created outside Tern (for example, in the Colab web UI or from another client) that `colab stop -s` cannot target. The plugin calls `colab_cli.common.state.client.unassign(endpoint)` through the CLI virtual environment Python with a validated bare endpoint ID passed via `sys.argv[1]`. If no compatible Python interpreter is found, it falls back to opening the session in your browser.
- **Safe confirmations and batch cleanup**: Single-runtime stops, kernel restarts, **Clean Untracked**, and **Stop All** require confirmation in an inline card inside the panel or a picker from the palette and `colab-ssh://` links. Only `Enter` confirms the inline card (`o` does not).
- **Browser attach URL and kernel restart**: Open any named or untracked `[?]` runtime directly in Colab web using the same URL format as `colab url`. Restart kernels on named sessions without reprovisioning.
- **Provisioning and ephemeral mode**: Provision CPU, CPU High-RAM, NVIDIA T4, L4, G4, A100, H100 (Standard or High-RAM), and Cloud TPU `v5e1` or `v6e1` runtimes via `colab new` after checking `colab sessions` to avoid duplicate names. Ephemeral sessions persist leases in `tern.kv`, stop when their SSH pane closes (tracked by `pane_closed` plus a 2 s pane poll), stop immediately if pane creation fails, and surface leaked runtimes on restart.
- **Compute units widget and live sync**: A `tern.chrome.widget("cu")` status widget renders balance, burn rate, and untracked count from cached snapshots. Window mutations bump a `tern.kv` marker so open panels refresh within about 2.5 s.
- **Error recovery and CLI reliability**: Strips the `google-colab-cli` auto-update banner, extracts unwrapped Rich traceback errors, classifies TLS and network errors separately from `auth` and `key` failures, surfaces hidden auth errors when local `sessions.json` is empty, and retries read-only `sessions` and `usage` network failures once after 800 ms.
- **`~/.ssh/config` `ProxyCommand` generator**: Copies a `Host` and `ProxyCommand colab ssh --proxy-mode ...` stanza to your clipboard for `ssh` and `tern ssh <alias>`.

## Architecture

- **`lib/colab.luau`**: Pure shared helpers with zero `tern.*` dependencies. Holds presets, CLI command builders, endpoint and name validation, banner stripping, Rich traceback extraction, error classification, status merging, refresh reconciliation, Colab URL generation, Python candidate probing, confirmation copy, mutation keys, and widget formatting.
- **`host.luau`**: Runs on the machine hosting your panes. Defines the `tern-colab.sessions` block and the `cu` status widget, resolves `colab` and Python (including Windows drive-letter paths and `where.exe colab`), runs `colab sessions`, `colab usage`, `colab status`, `colab stop`, `colab restart-kernel`, and orphan `unassign`, and watches `tern.kv` for mutations and leaked ephemeral leases.
- **`window.luau`**: Runs in each desktop Tern window. Registers palette commands, keybinds, and `colab-ssh://` link routes (confirming destructive links), handles popup and dock layout, opens SSH panes (prepending `&` only on Windows for PowerShell), prevents concurrent duplicate `colab new` calls, and manages ephemeral pane leases across reloads.

## Prerequisites

1. Install `google-colab-cli` on the host running Tern's daemon.

   ```sh
   uv tool install google-colab-cli
   ```

   Ensure `colab` is on `PATH` or in `%USERPROFILE%/.local/bin/colab.exe` (Windows) or `$HOME/.local/bin`, `/opt/homebrew/bin`, or `/usr/local/bin` (macOS and Linux). Set `TERN_COLAB_BIN` if installed elsewhere.
2. Sign in once with browser OAuth.

   ```sh
   colab usage
   ```
3. Ensure an Ed25519 or ECDSA SSH key exists. Colab rejects legacy `ssh-rsa` keys (`id_rsa`).

   ```sh
   ssh-keygen -t ed25519
   ```

## Install

Install this personal fork directly in Tern.

```sh
tern plugin install github.com/duzui300/tern-colab
```

Or link a local clone for development.

```sh
git clone https://github.com/duzui300/tern-colab.git
tern plugin link ./tern-colab
tern plugin list
```

If you connect Tern to a remote host and manage Colab runtimes from that host, install the plugin there too so the host half can run `colab` locally.

## Usage

### Command palette and global shortcuts

| Command | Shortcut | Action |
| --- | --- | --- |
| `Colab: Toggle Popup Panel` | `Alt+Shift+Cmd+C` | Open or close the centered `glimpse` popup |
| `Colab: Dock in Split / Popup` | None | Switch between the popup and a docked right split |
| `Colab: SSH Connect / Provision…` | `Alt+Shift+Cmd+G` | Attach to a named session or provision a new runtime |
| `Colab: Ephemeral SSH…` | None | Provision a runtime that stops when its SSH pane closes |
| `Colab: Stop Session…` | None | Stop a named session or unassign an untracked `[?]` runtime |
| `Colab: Clean Untracked [?] Runtimes` | None | Unassign all untracked `[?]` runtimes after confirmation |
| `Colab: Stop All Runtimes` | None | Stop all active named and untracked runtimes after confirmation |
| `Colab: Open Session in Browser…` | None | Open a named or untracked runtime in Colab web |
| `Colab: Restart Kernel…` | None | Restart the kernel of a named session |
| `Colab: Check Compute Units` | None | Toast balance, burn rate, and active VM count |
| `Colab: Copy ~/.ssh/config Entry` | None | Copy a `ProxyCommand` host stanza for `ssh` and `tern ssh` |

### Panel keyboard shortcuts

When the **Colab Sessions** panel has focus, use these keys.

| Key | Action |
| --- | --- |
| `j` / `k` / `↑` / `↓` | Move session selection |
| `g` / `G` / `Home` / `End` | Jump to the first or last session |
| `Enter` / `o` | Attach SSH to the selected named session (`Enter` also confirms an open confirmation card) |
| `n` | Provision and attach a new runtime |
| `e` | Provision an ephemeral runtime that stops when its pane closes |
| `x` / `Backspace` / `Delete` | Open confirmation to stop or unassign the selected runtime |
| `X` | Open confirmation to stop all active runtimes |
| `b` | Open the selected runtime in Colab web |
| `K` | Open confirmation to restart the selected named session's kernel |
| `i` | Toggle the selected-session inspector card |
| `1` / `2` / `3` | Filter **All**, **Named**, or **Untracked** |
| `r` | Refresh sessions, usage, and status |
| `c` | Copy a `~/.ssh/config` `ProxyCommand` entry |
| `Esc` / `q` | Cancel an open confirmation card (`Esc`) or dismiss the popup |

## Configuration

- **`TERN_COLAB_BIN`**: Optional path to a custom `colab` executable.
- **`TERN_COLAB_PYTHON`**: Optional path to a Python interpreter that can import `colab_cli.client` for untracked `[?]` session unassignment.

## Known limitations

- Stopping untracked `[?]` runtimes depends on `colab_cli.common.state.client.unassign` from `google-colab-cli` `0.8.0` because `colab stop -s` only resolves local `sessions.json`.
- Ephemeral cleanup uses `pane_closed` plus a 2 s `cx.session:pane` poll. If Tern exits before the poll runs, the runtime is flagged as leaked the next time that window key opens.
- `google-colab-cli` `0.8.0` has no duplicate-name check on `colab new -s`. Avoid creating the same session name outside Tern while provisioning is in flight.
- The `build_ssh_config_entry` helper keeps upstream POSIX quoting. On Windows, adjust the copied `ProxyCommand` quotes if OpenSSH requires double quotes.

## Development and tests

Run the unit tests with `luau` or `lune`.

```sh
luau tests/colab_spec.luau
lune run tests/colab_spec.luau
```

Expected output is `colab_spec: 35 passed, 0 failed`.

To type-check with `luau-lsp` or regenerate Tern definitions, run these commands.

```sh
luau-lsp analyze --definitions=tern.d.luau lib/colab.luau host.luau window.luau tests/colab_spec.luau
tern plugin types .
```

## License

[MIT](LICENSE)
