# MuxAgent CLI

![MuxAgent Task TUI](task-tui.png)

MuxAgent is a CLI for running coding agents through graph-based workflows.
Use graph-based workflows to plan, review, approve, implement, and verify code
with Codex or Claude Code.

## What MuxAgent Does

- **Task System** — Run code tasks through graph-based workflows with explicit
  planning, review, approval, implementation, and verification steps. Five
  ready-made configs cover different risk tolerances. Supports Codex and
  Claude Code runtimes.
- **Remote Control** — Monitor and control supported agent sessions from your
  phone via a paired mobile app, including Claude Code, Codex, Gemini CLI,
  GitHub Copilot, OpenCode, and Goose.

## Installation

### macOS / Linux

```bash
curl -fsSL https://raw.githubusercontent.com/LaLanMo/muxagent/main/install.sh | sh
```

The install script puts `muxagent` in `/usr/local/bin` when writable, otherwise
it falls back to `~/.local/bin`.

### Windows

Download the latest `muxagent-windows-*.zip` bundle from
[GitHub Releases](https://github.com/LaLanMo/muxagent/releases), unzip it,
and run `muxagent.exe`.

#### Upgrade a Windows installation

Place the trusted, extracted Windows binary next to the installed
`muxagent.exe` as `upgrade.exe`. From the repository root run

```powershell
powershell.exe -NoProfile -ExecutionPolicy RemoteSigned -File .\cli\scripts\upgrade.ps1
```

For a downloaded EXE, append `-ExpectedSha256 <64-hex-digits>` using the
extracted executable's digest from a trusted source. A ZIP digest will not
match. The launcher rejects mismatches and requires a trusted digest for
files marked as downloaded unless they match the installed binary exactly.
Trusted local builds without a download mark can still use the command above.
The worker verifies the file again after the delay, then removes the download
mark from that EXE before running it. It checks the installed bytes again
before starting the daemon.

The script looks beside itself first, then on PATH. Use `-InstallDir "C:\path to\Muxagent"`
to select another installation. The launcher returns immediately. An independent
Windows WMI worker waits 15 seconds (override with `-DelaySeconds 30`), closes
the managed Codex Desktop window and waits for its bridge to exit. Finish other
turns first. If the window cannot close normally, the update stops before
replacing the binary. For installations that minimize to the tray, pass
`-WaitForDesktopExit` and choose **Quit** from the desktop tray menu after
the delay. The worker waits up to ten minutes for that process to exit.
The worker stops the daemon, swaps the executable and
uses `daemon ensure` for noninteractive startup. If Desktop was running through
MuxAgent it reuses the original launcher arguments and waits for
`Codex Desktop: shared`. Startup failures trigger a rollback attempt.
Check `upgrade.log` in the installation directory for the outcome.

##### Install a local Windows build

Run this PowerShell example from the repository root. Adjust `$dir` to the
directory of the running daemon. If you already have a trusted local build,
set `$exe` to its full path and skip the build block.

```powershell
$dir = Join-Path $env:LOCALAPPDATA 'Programs\Muxagent'
$exe = Join-Path $env:TEMP "muxagent-$([guid]::NewGuid()).exe"
Push-Location .\cli
try {
    go build -mod=readonly -trimpath -o $exe ./cmd/muxagent
    if ($LASTEXITCODE -ne 0) { throw 'Build failed' }
} finally { Pop-Location }

$sha = (Get-FileHash -LiteralPath $exe -Algorithm SHA256 -ErrorAction Stop).Hash
[IO.File]::Copy($exe, (Join-Path $dir 'upgrade.exe'), $false)
if (!$?) { throw 'Staging failed. Check for an existing upgrade.exe.' }
powershell.exe -NoProfile -ExecutionPolicy RemoteSigned -File .\cli\scripts\upgrade.ps1 `
    -InstallDir $dir -ExpectedSha256 $sha -WaitForDesktopExit
if ($LASTEXITCODE -ne 0) { throw 'Upgrade launcher failed' }
```

With Desktop closed, no manual step is needed. A worker PID confirms launch
only. The phone may disconnect briefly. After reconnecting, check the latest
timestamped entries for `Upgrade successful`, compare the installed SHA256
with `$sha`, and confirm the daemon is running. Only expect a shared bridge
if Desktop was attached before the upgrade.

```powershell
Get-Content -LiteralPath (Join-Path $dir 'upgrade.log') -Tail 10
Get-FileHash -LiteralPath (Join-Path $dir 'muxagent.exe') -Algorithm SHA256
& (Join-Path $dir 'muxagent.exe') daemon status
```

If an attempt fails, inspect the latest error and rollback entries before
retrying. A leftover `upgrade.exe` may belong to a previous attempt. Verify
its hash before reusing it. Keep any backup until the daemon is healthy.

Official installs include everything needed to run MuxAgent with Claude Code.

## Quick Start

### Task System

```bash
muxagent
```

This opens the workflow CLI. Pick a task config (`default`, `plan-only`,
`single-run`, `autonomous`, or `yolo`), describe the task, and MuxAgent routes
the agent through the workflow for you.

### Remote Control

![MuxAgent Remote Control](og-image.png)

1. Download the MuxAgent mobile app.
   [Google Play](https://play.google.com/store/apps/details?id=ai.soloflux.muxagent) | iOS coming soon.
2. Run:

   ```bash
   muxagent daemon start
   ```

3. Scan the QR code in the app to finish setup.

On a new machine, `muxagent daemon start` begins first-time setup, shows a QR
code, waits for approval in the mobile app, and then starts the daemon.

You can also run `muxagent auth login` manually if you want to pair before
starting the daemon.

After pairing, the mobile app can connect to supported runtimes such as Claude
Code, Codex, Gemini CLI, GitHub Copilot, OpenCode, and Goose.

### Share a Codex Desktop session

Quit the existing Codex Desktop application
after its current work finishes. Launch a new instance through the command below.
The override applies only to that launch. A normal launch restores standalone
behavior. No global PATH, registry or launchd changes are needed.

On Windows with the Microsoft Store package `OpenAI.Codex` or on macOS
with Codex in the ChatGPT.app bundle, run:

```sh
muxagent codex-desktop
```

On Windows the launcher reads the current user's package manifest and uses
the bundled `resources\codex.exe`. Use `--cli PATH` to override just the CLI.
For other installations, provide the actual paths
to the bundled CLI and the desktop executable. Replace the sample paths below.

```powershell
muxagent codex-desktop --cli "C:\Codex\resources\codex.exe" -- "C:\Codex\Codex.exe"
```

```sh
muxagent codex-desktop --cli /opt/codex/resources/codex -- /opt/codex/Codex
```

Once the desktop initializes, the bridge starts or reuses the daemon.
The launcher prints `Codex Desktop: shared` after the daemon completes its
handshake. You can also check with `muxagent daemon status`. If an existing
window was activated without sharing, quit Desktop from the tray before
launching again. A phone turn already running on a standalone server must
finish before the daemon can switch to Desktop. Once shared, Desktop can
steer or interrupt subsequent phone turns in the same thread.
The bridge restarts a crashed daemon while the desktop is open. Running
`muxagent daemon stop` stops automatic recovery for this launch.

The desktop build must honor `CODEX_CLI_PATH` and launch its app-server over
stdio. A standalone terminal session or a GUI already running outside the
launcher can still hold an exclusive writer. The phone can browse saved history
in that case. Sharing uses a private Unix socket in `~/.muxagent/codex-ipc`
on Linux and macOS and a local, current-user named pipe on Windows. The bridge
opens no TCP or UDP port. The existing daemon control API stays on loopback.

On the phone, tap the paperclip and choose **Files** to attach up to 20 files
(50 MiB total per message). Both the mobile app and daemon must support
`fs.upload`. The phone uploads the files over the encrypted connection before
submitting the prompt. Codex receives local paths and needs permission to read
them. The daemon stores each file in a separate system temporary directory,
expires incomplete uploads after 10 minutes of inactivity, and removes completed
files after 24 hours or on normal daemon shutdown, whichever comes first.
Reattach files if you need them after cleanup.

The phone imports the session directory on connection and loads history when
a conversation opens. During a turn, choose to queue a follow-up or interrupt
and send. Pending messages are held in daemon memory and expire on daemon exit.
Closing the desktop ends the shared backend. A disconnected phone leaves the
desktop running.

## Workflow Graphs

A task config defines a workflow graph — the sequence of nodes and the edges
between them that an AI agent follows. MuxAgent ships five ready-made configs:

**`default`** — When you want human sign-off before code changes land.

```
        ┌─────────────────────────┐
        │  (approval rejected)    │
        ▼                         │
       plan ──▶ review ──▶ approve ──▶ implement ──▶ verify ──▶ done
        ▲         │                      ▲              │
        └─────────┘                      └──────────────┘
     (review rejected)                    (verify failed)
```

**`plan-only`** — When you want a reviewed plan without touching code.

```
       plan ──▶ review ──▶ done
        ▲         │
        └─────────┘
     (review rejected)
```

**`single-run`** — Handle one request once, then stop.

```
   handle_request ──▶ done
```

**`autonomous`** — When you trust the agent and want fast iteration.

```
       plan ──▶ review ──▶ implement ──▶ verify ──▶ done
        ▲         │           ▲              │
        └─────────┘           └──────────────┘
     (review rejected)         (verify failed)
```

**`yolo`** — Fully autonomous multi-wave mode. No approval, no clarification.

```
       ┌──────────────────────────────────────────────────┐
       │                                    (next wave)   │
       ▼                                                  │
      plan ──▶ review ──▶ implement ──▶ verify ──▶ evaluate ──▶ done
       ▲         │           ▲              │
       └─────────┘           └──────────────┘
    (review rejected)         (verify failed)
```

Workflow configs are different from runtime selection:

- a workflow config chooses the graph, bundled prompts, and product intent
- runtime selection chooses which coding runtime executes agent nodes, for example `codex` or `claude-code`

Follow-up tasks inherit the parent task config by default. From the completed
task screen you can switch the next follow-up to another config before launch.
If a task starts in `single-run`, leaving the follow-up unchanged keeps the
child in `single-run`.

## Customizing Workflows

The included workflow configs are managed under
`~/.muxagent/taskconfigs/builtin/<id>`. You can clone them into normal bundle
paths under `~/.muxagent/taskconfigs` and modify the YAML to change the
workflow graph, prompts, runtime, iteration limits, or clarification settings.

If you already have a user config named `default`, `plan-only`, `single-run`,
`autonomous`, or `yolo`, MuxAgent preserves it and installs the built-in config
under a fallback alias such as `builtin-plan-only`. Existing bundle files are
never overwritten.

See [Task Config Semantics](docs/task-config-semantics.md) for the full edge,
iteration, and schema specification.

## Commands

**Task TUI**

- `muxagent` — Launch the interactive workflow CLI.

**Daemon**

- `muxagent daemon start` — Start first-time setup or start the daemon.
- `muxagent daemon status` — Show daemon status.
- `muxagent daemon stop` — Stop the daemon.

**Auth**

- `muxagent auth status` — Show pairing status.

**General**

- `muxagent version` — Show the installed CLI version.
- `muxagent update` — Update `muxagent`.
