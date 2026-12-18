#!/usr/bin/env bash
# agents/claude/pic.sh — `pic` launcher: run Claude Code against a local
# splash LLM server inside an ephemeral Docker container.
#
# bash 3.2 compatible (macOS): no declare -A, no ${var,,}, no mapfile.

set -euo pipefail

# --- Usage --------------------------------------------------------------------
usage() {
  cat <<'EOF'
Використання:
  pic [--model <slug>] [аргументи claude...]
  pic gc
  pic -h | --help

Запускає Claude Code у ефемерному Docker-контейнері поруч із локальним
сервером splash (Anthropic Messages API). Модель та порт піднімаються
автоматично; після завершення сесії сервер вимикається за бездіяльністю.

Кожна сесія працює із safety-налаштуваннями стеку (permissions.ask для БД +
hooks git-ask/sql-ask: git-команди крім status та SQL — лише з підтвердженням);
файл agent-stack-settings.json сіється в том при встановленні (copy-if-absent).

Опції:
  --model <slug>   модель із каталогу (за замовчуванням: $PIC_DEFAULT_MODEL
                   або qwen4)
  gc               очистити всі порожні splash-сервери
  -h, --help       показати це довідкове повідомлення

Усі інші аргументи передаються claude без змін.
Змінні середовища:
  PIC_DEFAULT_MODEL  модель за замовчуванням
  PIC_IMAGE          образ контейнера (за замовчуванням: claude-agent)
  AGENT_STACK_HOME   корінь стеку (перевизначає автопошук)
  ANTHROPIC_AUTH_TOKEN токен для splash (за замовчуванням: dummy)
  CONTEXT7_API_KEY   API-ключ Context7 (у .env, необов'язково): сесія
                     завжди отримує Context7 MCP; з ключем — вищі ліміти,
                     без ключа — анонімний режим
EOF
}

# --- Stack root resolution -----------------------------------------------------
# First candidate containing lib/common.sh wins:
#   1. $AGENT_STACK_HOME, 2. repo dev mode, 3. installed layout.
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
stack_root=""
for candidate in \
  "${AGENT_STACK_HOME:-}" \
  "$SCRIPT_DIR/../.." \
  "$HOME/.local/share/claude-agent-stack"; do
  [ -n "$candidate" ] || continue
  if [ -f "$candidate/lib/common.sh" ]; then
    stack_root="$(cd "$candidate" && pwd)"
    break
  fi
done
if [ -z "$stack_root" ]; then
  printf '❌ Не знайдено корінь стеку: ані AGENT_STACK_HOME, ані repo-режим, ані %s не містять lib/common.sh\n' \
    "$HOME/.local/share/claude-agent-stack" >&2
  exit 1
fi

# --- Source libs (each has a double-source guard) ------------------------------
# shellcheck source=../../lib/common.sh
. "$stack_root/lib/common.sh"
# shellcheck source=../../catalog/models.conf
. "$stack_root/catalog/models.conf"
# Runtime sanity check: catalog_validate prints details to stderr and returns
# 1 on corruption; propagate via die so the launcher fails fast.
catalog_validate || die "каталог моделей пошкоджено: див. деталі вище"
# shellcheck source=../../lib/splash.sh
. "$stack_root/lib/splash.sh"
# shellcheck source=../../lib/lifecycle.sh
. "$stack_root/lib/lifecycle.sh"

CLAUDE_IMAGE="${PIC_IMAGE:-claude-agent}"

# --- CLI parsing ----------------------------------------------------------------
slug="${PIC_DEFAULT_MODEL:-qwen4}"

if [ $# -gt 0 ]; then
  case "$1" in
    -h|--help)
      usage
      exit 0
      ;;
    gc)
      shift
      splash_gc
      exit $?
      ;;
    --model)
      [ $# -ge 2 ] || die "--model вимагає значення (slug)"
      slug="$2"
      shift 2
      ;;
  esac
fi
# bash 3.2 + set -u: "$@" with zero args is an unbound-variable error.
if [ $# -gt 0 ]; then
  claude_args=("$@")
else
  claude_args=()
fi

# Validate slug against the catalog (die with the list of known slugs).
if ! model_id="$(catalog_get "$slug" 2)"; then
  die "Модель '$slug' не знайдена у каталозі. Доступні: $(catalog_slugs | tr '\n' ' ')"
fi

# --- Env/secrets ----------------------------------------------------------------
# .env in CWD (project dir) wins over the stack-root .env. Parsed into a
# temp file passed to docker via --env-file (secret values stay out of ps).
secrets_tmp=""
env_src=""
if [ -f "$PWD/.env" ]; then
  env_src="$PWD/.env"
elif [ -f "$stack_root/.env" ]; then
  env_src="$stack_root/.env"
fi

# All container env (project .env + ANTHROPIC_* overrides) goes into ONE temp
# file passed via --env-file: nothing secret appears in host `ps`, and docker's
# -e override trap is avoided (a -e flag would silently clobber --env-file).
secrets_tmp="$(mktemp)"
chmod 600 "$secrets_tmp"
mcp_tmp=""
# Extend (not replace) cleanup: guard against the empty value under set -u.
trap '[ -n "${secrets_tmp:-}" ] && rm -f "$secrets_tmp"; [ -n "${mcp_tmp:-}" ] && rm -f "$mcp_tmp"; true' EXIT
if [ -n "$env_src" ]; then
  parse_env_file "$env_src" "$secrets_tmp"
fi

# --- Ensure splash is up for this model ------------------------------------------
ensure_splash "$slug"
port="$(catalog_get "$slug" 3)"
model_id="$(catalog_get "$slug" 2)"

# ANTHROPIC_* overrides are appended AFTER .env entries: in an --env-file the
# LAST line for a key wins, so explicit launcher vars > project .env.
{
  printf 'ANTHROPIC_BASE_URL=%s\n' "http://127.0.0.1:$port"
  printf 'ANTHROPIC_AUTH_TOKEN=%s\n' "${ANTHROPIC_AUTH_TOKEN:-dummy}"
  printf 'ANTHROPIC_MODEL=%s\n' "$model_id"
  printf 'ANTHROPIC_SMALL_FAST_MODEL=%s\n' "$model_id"
} >> "$secrets_tmp"
ENV_FLAG="$(env_file_flag "$secrets_tmp")"

# --- Context7 MCP ----------------------------------------------------------------------
# Every session gets the hosted Context7 MCP server (streamable HTTP) via a temp
# --mcp-config file mounted read-only. Auth: if CONTEXT7_API_KEY is present in
# the resolved .env, send it as a Bearer header (higher rate limits); otherwise
# run anonymously (low rate limits). The key lives ONLY in that temp file
# (removed by the EXIT trap) — never in the docker command line, never in the
# project directory. 0644 so the container's `node` user can read it (host/
# container uid may differ).
mcp_tmp="$(mktemp)"
chmod 644 "$mcp_tmp"
if grep -Eq '^CONTEXT7_API_KEY=.+' "$secrets_tmp" 2>/dev/null; then
  # Last occurrence wins — same semantics as docker --env-file.
  c7_line="$(grep -E '^CONTEXT7_API_KEY=' "$secrets_tmp" | tail -n 1)"
  c7_key="${c7_line#CONTEXT7_API_KEY=}"
  # Minimal JSON escaping for the Bearer token (backslash, double quote).
  c7_key_esc="$(printf '%s' "$c7_key" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g')"
  printf '{"mcpServers":{"context7":{"type":"http","url":"https://mcp.context7.com/mcp","headers":{"Authorization":"Bearer %s"}}}}\n' \
    "$c7_key_esc" > "$mcp_tmp"
  info "Context7 MCP увімкнено (автентифіковано через CONTEXT7_API_KEY)"
else
  printf '{"mcpServers":{"context7":{"type":"http","url":"https://mcp.context7.com/mcp"}}}\n' > "$mcp_tmp"
  info "Context7 MCP увімкнено (анонімно; додайте CONTEXT7_API_KEY у .env для вищих лімітів)"
fi
mcp_run_args=(-v "$mcp_tmp:/mcp-context7.json:ro")
mcp_claude_args=(--mcp-config /mcp-context7.json)

# --- Run the agent container ------------------------------------------------------
rc=0
# --settings: safety-налаштування стеку (permissions.ask для БД + PreToolUse
# hooks git-ask/sql-ask) — файл, засіяний у том при встановленні
# (seed-claude-state.sh, copy-if-absent). --settings — session-рівень ПОверх
# user/project settings, тож власні налаштування контейнера не чіпаються.
# Якщо файл відсутній (сідинг не виконувався) — claude впаде fail-fast;
# лікування: перезапустити install.sh.
SAFETY_SETTINGS="/home/node/.claude/agent-stack-settings.json"
# $ENV_FLAG is intentionally UNQUOTED: it is `--env-file <path>` produced by
# env_file_flag and must be word-split into two docker arguments.
# shellcheck disable=SC2086
docker run -it --rm --net=host \
  -v "$PWD:$PWD" -w "$PWD" \
  -v claude-agent-state:/home/node/.claude \
  ${mcp_run_args[@]+"${mcp_run_args[@]}"} \
  --label agent-session=true \
  --label "agent-model=$slug" \
  --label "agent-project=$(basename "$PWD")" \
  $ENV_FLAG \
  "$CLAUDE_IMAGE" --settings "$SAFETY_SETTINGS" ${mcp_claude_args[@]+"${mcp_claude_args[@]}"} ${claude_args[@]+"${claude_args[@]}"} || rc=$?

# --- Post-run: schedule the grace-period idle check ------------------------------
# Runs only after the container exited; may stop splash if no sessions remain.
spawn_idle_timer "$slug"

exit "$rc"
