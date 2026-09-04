---
name: mxup
description: Manage tmux sessions via mxup — a declarative tmux session manager. Use when the user mentions mxup, tmux panes/windows/sessions, or when running, restarting, or capturing output from commands in tmux panes started by mxup. Prefer `mxup exec` over raw `tmux send-keys` / `tmux wait-for` / `tmux capture-pane`. Also use when editing mxup config files (typically `~/.config/mxup/<name>.yml`, project-local `./.mxup/<name>.yml`, or files matching `mxup*.yml`).
---

# mxup

**Declarative tmux session manager with reconciliation.** A YAML file describes windows, commands, and layouts. `mxup up` brings the live tmux session into agreement with it: creates missing, restarts crashed, removes undeclared, leaves healthy alone. Idempotent — re-running `up` is safe.

Configs live in `~/.config/mxup/<name>.yml`, in a project-local `./.mxup/<name>.yml` (takes precedence over the global dir), or via `-f <path>`.

## When to use this skill

Activate this skill whenever the agent needs to:

- Run a command inside a tmux pane that was started by `mxup` and capture its output.
- Restart a window after editing its config.
- Inspect pane status or recent output.
- Edit a user's `mxup` YAML config (respecting the rules in [Editing an mxup config](#editing-an-mxup-config) below).

When in doubt: if tmux panes are involved and `mxup` is available, prefer `mxup` over raw `tmux` commands.

## Running commands in panes — prefer `mxup exec`

Instead of the manual `tmux send-keys … tmux wait-for … tmux capture-pane` dance, use `mxup exec`. It resolves logical names, blocks until the command finishes, prints captured output, and exits with the command's real return code:

```bash
mxup exec -t my-proj:backend "./gradlew test 2>&1 | tail -n 30"
echo "exit: $?"
```

It refuses to target a pane running a non-shell process unless `--force` is passed. Use `--timeout N` to avoid hanging (exits `124` on timeout). Use `-q` to suppress the command echo.

## Command reference

```
mxup up [name]                     # reconcile (default when no subcommand)
mxup status [name]                 # per-window status + recent output
mxup down [name]                   # graceful stop + kill-session
mxup restart [name:]w1,w2          # restart specific windows
mxup restart [name]                # restart all windows
mxup layout [name] <layout>        # switch layout, preserves running PIDs
mxup target [name:]<window>        # print tmux target for a logical name
mxup exec -t <target> "<cmd>"      # run + wait + capture output + exit rc
mxup migrations                    # what each major changed in the config format
```

Flags:

- `-f <path>` — explicit config path.
- `--dry-run` — preview without changes.
- `--layout NAME` — layout override for `up`.
- `-p` / `--profile NAME` — for `up` / `status` / `restart`; repeatable and comma-separated (`-p a,b`), auto-tears down a live session running under a different selection.
- `--timeout N`, `--force`, `-q` — for `exec`.

## Editing an mxup config

See [reference.md](reference.md) for the full config shape. Key rules when editing a user's config:

- **Preserve window declaration order** — it drives pane/window order.
- A window without `command` is an interactive shell (useful for scratch panes).
- Changing `wait_for`, `env`, or `command` takes effect on the next `mxup restart <window>` or `mxup up` *after the pane goes idle* — `up` alone won't restart a still-running healthy process. After editing, remind the user to restart the affected window (or do it yourself when appropriate).
- `required_env` gates `mxup up`: vars listed there must hold a value in `<config-name>.env` (next to the config) or `up` scaffolds that file and aborts until they're filled in. Suggest git-ignoring `*.env`. See [reference.md](reference.md#required-env-vars).
- `mxup_version` names the **config format generation** the config is written for (`mxup_version: '1'`). mxup reads every generation up to its own, so it is optional: a config omitting it is read as the pre-1.0 format (major 0) and keeps working under 1.x, profiles included. Only a config from the future — a generation newer than the running mxup — is refused. Don't raise it for ordinary edits; only a new config-format generation warrants a new major. `mxup migrations` prints what each generation changed.

## Profiles

- Profiles are **additive** under `mxup_version: '1'`: the base `windows:` block is a catalog, and each profile lists the windows it runs. Any number may be selected at once (`-p a,b`); the live set is their union. A window no selected profile lists does not start.
- Under a config with **no `mxup_version`** (format 0), profiles keep their pre-1.0 **subtractive** meaning: every window in `windows:` runs, the one active profile overrides some and drops others with `~`, and exactly one profile is selectable. Don't rewrite such a config to the additive form unless the user asks — it already works. When editing one, either keep the 0.x meaning or migrate it fully and add `mxup_version: '1'`.
- `{}` includes a window as declared; a non-empty block includes it with per-key overrides; `~` is an explicit veto.
- Selected profiles must agree. Same window from two profiles is fine, as is the same key set to the same value; a differing value for one key — or a veto against another profile's include — aborts with a collision report naming both profiles.
- One selection of a group may be live at a time. `mxup up -p X` while a different selection is running triggers a `down` first; the same set in a different order is not a switch.
- Profiles share the top-level `session` name; overriding `session` from a profile is an error.
- `mxup status` shows the live selection in the header.
