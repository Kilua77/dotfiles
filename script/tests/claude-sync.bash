#!/usr/bin/env bash
#
# claude-sync.bash — regression suite for script/claude-sync.
#
# Runs the REAL script in a throwaway $HOME against a one-layer stack and a
# stub `claude` that keeps its state in $HOME and logs every mutation. The
# failures this guards against:
#   - the gate ignored the content of ~/.localrc, so changing
#     DOTFILES_MCP_SERVERS or DOTFILES_SKIP_PLUGINS had no effect until
#     --force (fixed 2026-12-27);
#   - re-registering an unchanged MCP server deletes its OAuth token,
#     because `claude mcp remove` clears it (fixed 2026-12-27);
#   - --prune disabled the built-in plugins of Claude Code (fixed 2026-12-27).
#
# Run: script/tests/claude-sync.bash   (exit 0 = all green)

set -u
ROOT="$(cd "$(dirname "$0")/../.." && pwd -P)"
command -v jq >/dev/null 2>&1 || { echo 'claude-sync test: jq is required' >&2; exit 1; }
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/home/.config/dotfiles" "$tmp/bin" "$tmp/layer/claude"
calls="$tmp/calls"

# --- stub claude: state in $HOME, one log line per mutation ----------------------
cat > "$tmp/bin/claude" <<'STUB'
#!/usr/bin/env bash
state="$HOME/.claude.json" plugins="$HOME/plugins.json" markets="$HOME/markets.json"
edit() { f="$1"; shift; jq "$@" "$f" > "$f.new" && mv "$f.new" "$f"; }
last="${*: -1}"
case "$*" in
  'plugin list --json')             cat "$plugins"; exit 0 ;;
  'plugin marketplace list --json') cat "$markets"; exit 0 ;;
esac
echo "$*" >> "$CALLS"
case "$1 $2" in
  'mcp remove') edit "$state" --arg n "$last" 'del(.mcpServers[$n])' ;;
  'mcp add')    edit "$state" --arg n "$7" --arg u "$8" '.mcpServers[$n] = {type: "http", url: $u}' ;;
  'plugin marketplace') edit "$markets" --arg n "${last##*/}" '. + [{name: $n}]' ;;
  'plugin install') edit "$plugins" --arg n "$last" '. + [{id: $n, enabled: true}]' ;;
  'plugin enable')  edit "$plugins" --arg n "$last" 'map(if .id == $n then .enabled = true else . end)' ;;
  'plugin disable') edit "$plugins" --arg n "$last" 'map(if .id == $n then .enabled = false else . end)' ;;
esac
STUB
chmod +x "$tmp/bin/claude"

echo '{"contract": 1, "name": "demo"}' > "$tmp/layer/layer.json"
printf 'demo\t%s\t%s\n' "$tmp/layer" "$tmp/layer" > "$tmp/home/.config/dotfiles/layers"
cat > "$tmp/layer/claude/manifest.json" <<'JSON'
{ "mcp": { "alpha": { "transport": "http", "url": "env:ALPHA_MCP_URL" },
           "beta":  { "transport": "http", "url": "env:BETA_MCP_URL" },
           "local": { "transport": "stdio", "mode": "manual" } },
  "marketplaces": { "market": { "source": "owner/market" } },
  "plugins": { "one@market": { "enabled": true }, "two@market": { "enabled": true } } }
JSON
# `local` is registered by hand, as a manual stdio server is.
echo '{"mcpServers": {"local": {"type": "stdio", "command": "demo"}}}' > "$tmp/home/.claude.json"
echo '[{"id": "core@builtin", "enabled": true}, {"id": "stray@market", "enabled": true}]' > "$tmp/home/plugins.json"
echo '[]' > "$tmp/home/markets.json"

localrc() { printf '%s\n' "$@" > "$tmp/home/.localrc"; }
sync() {
  : > "$calls"
  env -i HOME="$tmp/home" PATH="$tmp/bin:$PATH" CALLS="$calls" \
    "$ROOT/script/claude-sync" "$@" > "$tmp/out" 2>&1
}
servers() { jq -r '.mcpServers | keys | join(" ")' "$tmp/home/.claude.json"; }
enabled() { jq -r '[.[] | select(.enabled) | .id] | sort | join(" ")' "$tmp/home/plugins.json"; }

pass=0 fail=0
check() {  # check <label> <actual> <expected>
  if [ "$2" = "$3" ]; then
    echo "PASS $1"; pass=$((pass + 1))
  else
    echo "FAIL $1"; printf '  got:      %s\n  expected: %s\n' "$2" "$3"
    sed 's/^/  | /' "$tmp/out"; fail=$((fail + 1))
  fi
}

A="export ALPHA_MCP_URL='https://alpha.test/mcp'"
B="export BETA_MCP_URL='https://beta.test/mcp'"

localrc "$A" "$B"
sync
check 'first run registers the whole union'   "$(servers)" 'alpha beta local'
check 'first run installs the plugins'        "$(enabled)" 'core@builtin one@market stray@market two@market'
check 'only the undeclared plugin is noted'   "$(grep -c 'note: plugin' "$tmp/out")" '1'

sync
check 'unchanged stack is a no-op'            "$(cat "$calls")" ''
check 'unchanged stack says it was skipped'   "$(grep -c 'skipped (claude-sync --force' "$tmp/out")" '1'

localrc "$A" "$B" "export UNRELATED_TOKEN='rotated'"
sync
check 'unrelated localrc change stays gated'  "$(grep -c 'skipped (claude-sync --force' "$tmp/out")" '1'

sync --force
check '--force leaves unchanged servers alone' "$(grep -c '^mcp' "$calls")" '0'

localrc "$A" "$B" "export DOTFILES_MCP_SERVERS='alpha local'"
sync
check 'MCP selection change is applied'       "$(servers)" 'alpha local'
check 'the kept server is not re-registered'  "$(grep -c ' alpha' "$calls")" '0'

localrc "$A" "$B" "export DOTFILES_MCP_SERVERS='alpha local'" "export DOTFILES_SKIP_PLUGINS='two@market'"
sync
check 'plugin skip-list change is applied'    "$(enabled)" 'core@builtin one@market stray@market'

localrc "export ALPHA_MCP_URL='https://alpha2.test/mcp'" "$B" \
  "export DOTFILES_MCP_SERVERS='alpha local'" "export DOTFILES_SKIP_PLUGINS='two@market'"
sync
check 'URL change re-registers the server' \
  "$(jq -r '.mcpServers.alpha.url' "$tmp/home/.claude.json")" 'https://alpha2.test/mcp'

sync --force --prune
check '--prune keeps a declared manual server' "$(servers)" 'alpha local'
check '--prune disables only the undeclared'  "$(enabled)" 'core@builtin one@market'

echo "----"
echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]
