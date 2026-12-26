# Maintenance

Recipes for everything you will want to change. One rule above all:
**the target files in `$HOME` are symlinks — always edit the source in the
repo**, never the symlinked file (edits through a symlink do land in the
repo, but check `git -C ~/.dotfiles diff` before wondering where a change
came from).

## Add an alias / a shell function / an option

Create a file in `zsh/` (e.g. `zsh/docker.zsh` containing `alias dk=…`).
It is sourced on the next shell. No registration anywhere.

Autoloaded functions go in `functions/` (that directory is on `fpath`);
completions for them are `_name` files next to them.

## Add a dotfile

- targets `$HOME/.foo` → create `topic/foo.symlink`
- targets `~/.config/foo/*` → create `topic/config/foo/*.symlink`
  (a whole config directory can be one `topic/config/foo.symlink` directory)
- targets a nested dot-path like `~/.ssh/config` → `topic/home/.ssh/config.symlink`
- only on one OS → put it under `topic/darwin/` or `topic/linux/`

Then `bin/dot` (or `~/.dotfiles/script/bootstrap`).

## Add a tool (the full topic recipe)

1. `mkdir mytool/`
2. Its dotfiles as `*.symlink` per the rules above.
3. Its shell glue as `*.zsh` (sourced automatically).
4. Optionally `mytool/install.sh` — must be idempotent; if slow, wrap the
   expensive part in a gate:
   `. "$(cd "$(dirname "$0")/.." && pwd -P)/script/gate.sh"`
   `gate mytool input-file && { do_things && gate_done mytool input-file; }`
5. Packages: add the brew formula to `Brewfile` **and** a row to
   `local/manifest` (both are hash-gated). The manifest wants one line:
   `name|version|owner/repo|tag|asset-x86_64|asset-aarch64|min` — the
   assets are the exact release file names, written out per arch. A tool
   that is a whole tree rather than one binary goes in `local/prefix.sh`
   (versioned `~/.local/opt` dir + unversioned symlinks); a tool with no
   upstream binary goes in `local/build.sh` (guarded source build).
6. Re-run `bin/dot`.

## Bump a pinned zsh plugin

Edit the pin in `zsh/install.sh` (version tag or commit SHA), run
`~/.dotfiles/script/install` — a drifted clone is fetched and re-detached
automatically. That file is the single source for plugin versions.

## Force everything to re-run

Hash-gates compare input files, not scripts. After changing an installer:

```sh
rm -rf "${XDG_STATE_HOME:-$HOME/.local/state}/dotfiles"
~/.dotfiles/script/install
```

(The directory also holds the namespaced layer gates —
`gate-<layer>/<key>` — and the `claude-sync` gate; all reset together.)

## Change the compiler / machine flags

`~/.localrc` (never committed):

```sh
export CC=clang CXX=clang++
export DOTFILES_VCPKG=1                  # opt-in: bootstrap vcpkg into ~/vcpkg
export DOTFILES_SKIP_VSCODE_EXTENSIONS=1 # opt-out: skip the public VS Code set
export DOTFILES_SKIP_LLVM=1              # opt-out: skip the ~2 GB LLVM prefix
```

## Public vs private

This repo is the **public plumbing**: generic, reusable, no personal data, no
secrets, no hints about specific environments or services. Anything personal
lives in a **private layer** — a git repo conforming to
[docs/LAYERS.md](LAYERS.md) (a `layer.json` + topics, no scripts), applied by
this repo's engine on top of it.

## Layer recipes

The stack on this machine lives in `~/.config/dotfiles/layers` (one layer per
line, `name TAB url TAB path`, order = apply order; the engine is always
layer 0). `script/layers` is its only writer besides your editor.

```sh
~/.dotfiles/script/layers list                 # stack order + git state
~/.dotfiles/script/layers add <url>            # clone + register
~/.dotfiles/script/layers add <existing-dir>   # register in place (records origin)
~/.dotfiles/script/layers remove <name>        # unregister (clone stays on disk)
~/.dotfiles/script/audit                       # pairwise target disjointness — must print nothing
```

After adding files to any layer, run `script/audit` on every OS that layer
targets — two layers resolving the same `$HOME` target is the one hard
collision in the model. Gate keys inside a layer are namespaced
(`<layer>/<key>`); *Force everything to re-run* resets them with the rest.

## Claude convergence

A layer carrying `claude/manifest.json` gets its MCP servers, marketplaces
and plugins converged to the manifest union (machine-filtered by
`DOTFILES_MCP_SERVERS` / `DOTFILES_SKIP_PLUGINS`) whenever its install runs
— the converger is `script/claude-sync`, gated on the manifests + the
`~/.localrc` values it reads (the two selections and the `env:` URLs):

```sh
~/.dotfiles/script/claude-sync --force         # re-run despite the gate
~/.dotfiles/script/claude-sync --force --prune # disable undeclared enabled plugins / drop undeclared servers
```

Plugin mutations are disable-not-uninstall; `--prune` says so in its output.
A server already registered with the wanted URL is never re-registered:
`claude mcp remove` also deletes its OAuth token.
Regression suite: `script/tests/claude-sync.bash`.

## Before pushing

```sh
gitleaks detect --source ~/.dotfiles -v          # secrets
git -C ~/.dotfiles remote -v                      # github-kilua77 only
```

CI runs gitleaks, shellcheck on every sh/bash script, and a smoke bootstrap
in an isolated fake `$HOME` on every push.

## Troubleshooting

- **A dotfile changed but nothing happened** → it is not a `*.symlink` file,
  or it is in `darwin/`/`linux/` on the wrong OS. Check with
  `~/.dotfiles/script/bootstrap --dry-run`.
- **An installer did not re-run** → its gate: see *Force everything*.
- **A shell file has a syntax error** → `zsh -n <file>`; the loader is
  depth-1 (`*/*.zsh`), nested files are not sourced by design.
- **Something got clobbered** → look in `~/.dotfiles-backup/<stamp>/`.
- **Disk-tight machine** → `DOTFILES_SKIP_LLVM=1` (the LLVM prefix is
  ~6 GB installed); the manifest tools are a few hundred MB total.
- **Where did my old config go?** → the pre-rebuild state is preserved in
  the git tags `legacy` (2016) and `chezmoi-v1` (2026 intermediate state).
