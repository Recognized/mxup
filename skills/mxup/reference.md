# mxup config reference

Full config shape for `~/.config/mxup/<name>.yml` or a project-local `./.mxup/<name>.yml`. The skill's [SKILL.md](SKILL.md) covers the common editing rules; this file is the detailed field-by-field reference.

## Where mxup looks for a config

In order: `-f <path>` → `./.mxup/<name>.yml` → `~/.config/mxup/<name>.yml` → `./mxup.yml` → sole `*.yml` in `./.mxup/` → sole `*.yml` in `~/.config/mxup/`. Project-local always wins over global.

## Example

```yaml
mxup_version: '1'                   # optional; config format generation (omitting it means 0, still supported)
session: my-proj
root: ~/app                         # optional; relative is resolved against the config file's dir
setup: |                            # optional; runs in every window before its command
  eval "$(direnv export bash)"
live_env:                           # optional; env vars sourced from a command; changed output auto-restarts dependent windows
  GRAZIE_TOKEN: cat ~/.grazie-token
required_env:                       # optional; vars that must be filled in before `mxup up` will start
  DATABASE_PASSWORD:                # list form (just names) or map form (name => description, shown below)
  API_KEY: API key from the dashboard
windows:
  db:
    root: .                         # relative → resolved against the top-level root
    command: docker compose up postgres
  backend:
    root: backend                   # = ~/app/backend
    wait_for: localhost:5432        # shorthand = tcp; also { http:, path:, script: }
    live_env: [GRAZIE_TOKEN]        # re-exported via the command above; output change → restart
    env: { DATABASE_URL: postgres://localhost/myapp_dev }
    command: ./start.sh
  shell:                            # no `command` → interactive shell
    root: .

layouts:                            # optional; first is default, override with --layout
  full:
    services: { panes: [db, backend], split: even-horizontal }
  flat: {}                          # empty → all windows standalone

default_profile: [db, backend]      # optional; selection used when -p is omitted

profiles:                           # optional; additive slices, several selectable at once
  db:
    windows:
      db: {}                        # include as declared above
  backend:
    windows:
      backend: {}
  staging-backend:                  # include with per-key overrides
    windows:
      backend:
        command: ./connect-staging.sh
        env: { DATABASE_URL: postgres://staging-db/myapp }   # merges into base env
  no-db:
    windows:
      backend: {}
      db: ~                         # null vetoes: collides with any profile including db
```

## Top-level fields

| Field      | Required | Notes                                                            |
|------------|----------|------------------------------------------------------------------|
| `session`  | yes      | tmux session name. Profiles must not override this.              |
| `mxup_version` | no | **Config format generation** this config is written for (`'1'`). mxup reads every generation up to its own, so **omitting it means major 0** (the pre-1.0 format) and the config keeps running unchanged — the declared major selects how `profiles:` is read, it is not a gate. Only a generation *newer* than the running mxup is refused. Only the major is read, so `'1'`, `'1.0'` and `'1.4.2'` are equivalent; majors compare numerically (`10.x` > `9.x`). Resolved before any other validation, so a config from the future says so instead of tripping over unknown keys. |
| `setup`    | no       | Shell snippet run in every window before its `command`.          |
| `root`     | no       | Base for relative window roots. Relative values are resolved against the config file's directory — except when the config sits inside a project-local `.mxup/` directory, where they're resolved against `.mxup/`'s parent (the project root). Supports `$VAR` / `${VAR}` env-var expansion (an unset variable is an error). |
| `windows`  | yes      | Map of logical window name → window spec. Order matters. Under `mxup_version: '1'` with profiles declared this is a catalog: a window only runs if a selected profile includes it. Under format 0 (no `mxup_version`) every window here runs unless the active profile drops it with `~`. |
| `layouts`  | no       | Named layouts. The first defined layout is the default.          |
| `profiles` | no       | Named additive slices of `windows`; several can be selected at once. |
| `default_profile` | no | Profile name, or list of names, selected when `--profile` is omitted. Defaults to the first declared profile. |
| `live_env` | no       | Map of env var name → shell command (run in the config's base dir). Window listing one of these names in its own `live_env:` re-exports the command's stdout on each (re)start. A background watcher (spawned by `mxup up`, killed by `mxup down`) restarts dependent windows when a command's output changes. |
| `required_env` | no   | Vars that must hold a value before `mxup up` starts anything. List form (`[A, B]`) or map form (`{ A: "description" }`). On `up`, mxup reads `<config-name>.env` (next to the config file); if any required var is unset/blank it scaffolds a template there — descriptions become comments — and aborts until the user fills it in. The launcher sources that file, so every window inherits the values. See [Required env vars](#required-env-vars). |

## Window fields

| Field      | Required | Notes                                                                                 |
|------------|----------|---------------------------------------------------------------------------------------|
| `root`     | yes      | Working directory. `~` and absolute paths are kept as-is; relative paths resolve against the top-level `root` (or CWD if unset). Supports `$VAR` / `${VAR}` env-var expansion (an unset variable is an error). |
| `command`  | no       | Command to run. Omit for an interactive shell.                                        |
| `env`      | no       | Map merged on top of the inherited environment.                                        |
| `live_env` | no       | List of names from the top-level `live_env` pool. Each becomes `export NAME="$(command)"` before `env`. A change in the command's output restarts this window. |
| `wait_for` | no       | Readiness check before starting the command. See below.                                |

### `wait_for` forms

- Shorthand string `host:port` — TCP check.
- Expanded object — `{ tcp: …, http: …, path: …, script: … }`, plus optional `timeout`, `interval`, `label`.

## Layout fields

A layout maps *group name* → `{ panes: [window, …], split: <tmux split-layout> }`. An empty layout (`{}`) flattens to one window per pane.

Common `split` values: `even-horizontal`, `even-vertical`, `main-horizontal`, `main-vertical`, `tiled`.

## Required env vars

`required_env` gates `mxup up` on a set of values being present.

- Values live in a dotenv-style file named after the config, sitting next to it: `~/.config/mxup/myapp-dev.yml` → `~/.config/mxup/myapp-dev.env`; `.mxup/dev.yml` → `.mxup/dev.env`.
- On `mxup up`, mxup checks each required var has a non-empty value in that file. If any are missing it **creates or extends** the file with a `NAME=` line for each (descriptions become `# comment` lines), prints which are missing, and aborts. Existing values are never overwritten.
- Fill in the blanks, then re-run `mxup up`.
- Each window's launcher sources the env file (`set -a; . <file>; set +a`) before `setup`/`command`, so all windows inherit the values.
- `--dry-run` reports what's missing but writes nothing and doesn't abort.
- The env file holds secrets — git-ignore it (e.g. add `*.env` / `.mxup/*.env` to `.gitignore`).

## Profile semantics

Under `mxup_version: '1'`, selection is **additive**. `-p` is repeatable and comma-separated (`-p a,b` == `-p a -p b`), and the live window set is the union of what the selected profiles include.

Under format 0 (no `mxup_version`) selection is **subtractive** and single: every window in `windows:` runs, the active profile overrides some and drops others with `~`, and `-p a,b` is rejected. `mxup migrations` prints the full comparison.

- A window runs only if at least one selected profile lists it under `windows:`. Base windows nobody lists stay down.
- `name: {}` includes a window as declared; a non-empty block includes it with per-key overrides; `name: ~` is an explicit **veto**.
- Per-key overrides merge onto the catalog entry. `env` and `commands` are merged entry-by-entry, not replaced. A profile may also declare a window absent from the catalog.
- `setup` / `root` / `layouts` replace their base value wholesale.
- Layout groups are pruned to the windows that run; names vanish from `panes:` and an emptied group is dropped from its layout.
- A profile including no windows is an error — it would bring up an empty session.
- Overriding the top-level `session` from a profile is an error.

### Collisions

Overlap is fine when the selected profiles agree; a disagreement aborts before anything starts, naming the setting and both profiles. Every conflict is reported at once.

| Situation | Result |
|-----------|--------|
| Several profiles include the same window | fine — included once |
| One includes plainly, another with overrides | fine |
| Two profiles override different keys of one window | fine — merged |
| Two profiles set the same key to the same value | fine |
| Two profiles set the same key to different values | **collision** |
| One profile vetoes (`~`) a window another includes | **collision** |
| Several profiles veto the same window | fine — it stays down |

The same rule applies to `setup` / `root` / `layouts` (compared whole) and `live_env` (compared per variable).

### Switching

One selection may be live at a time. `mxup up` under a different selection runs `down` first, then rebuilds from a clean slate. Order is irrelevant — `-p a,b` and `-p b,a` are the same live stack, so re-running either leaves the panes alone. The selection is stored in the session's `MXUP_PROFILE` tmux environment variable (comma-joined) and shown in the `mxup status` header.
