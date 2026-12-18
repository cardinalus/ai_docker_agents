#!/usr/bin/env bash
# lib/lifecycle.sh — lifecycle management for Splash model servers.
#
# Sourced, never executed directly. Safe to source multiple times
# (double-source guard via LIFECYCLE_SOURCED).
#
# Provides:
#   session_count <slug>   — number of live agent sessions for a model
#   timer_check <slug>     — fire-time idle check (self-healing)
#   spawn_idle_timer <slug>— detached idle-shutdown timer
#   splash_gc              — manual cleanup of orphaned servers
#
# bash 3.2 compatible (macOS): no declare -A, no ${var,,}, no mapfile.

# --- Double-source guard ----------------------------------------------------
if [ -n "${LIFECYCLE_SOURCED:-}" ]; then
  return 0
fi

# Resolve this file's directory so siblings are found regardless of cwd.
LIFECYCLE_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# --- Dependencies ------------------------------------------------------------
# die() is not available yet (common.sh not sourced), so fail inline.
if [ ! -f "$LIFECYCLE_LIB_DIR/common.sh" ]; then
  printf '❌ Не знайдено lib/common.sh поруч із lifecycle.sh: %s\n' \
    "$LIFECYCLE_LIB_DIR/common.sh" >&2
  exit 1
fi
# shellcheck source=lib/common.sh
. "$LIFECYCLE_LIB_DIR/common.sh"

[ -f "$LIFECYCLE_LIB_DIR/../catalog/models.conf" ] \
  || die "Не знайдено каталог моделей: $LIFECYCLE_LIB_DIR/../catalog/models.conf"
# shellcheck source=catalog/models.conf
. "$LIFECYCLE_LIB_DIR/../catalog/models.conf"

[ -f "$LIFECYCLE_LIB_DIR/splash.sh" ] \
  || die "Не знайдено lib/splash.sh поруч із lifecycle.sh: $LIFECYCLE_LIB_DIR/splash.sh"
# shellcheck source=lib/splash.sh
. "$LIFECYCLE_LIB_DIR/splash.sh"

LIFECYCLE_SOURCED=1

# --- session_count ------------------------------------------------------------
# session_count <slug>
# Prints the number of live docker containers belonging to agent sessions
# of the given model slug, or -1 (sentinel) when the docker query itself
# fails — callers MUST NOT treat -1 as 0. Always exits 0.
session_count() {
  local slug="$1" out rc
  out="$(docker ps -q --filter "label=$LABEL_SESSION" --filter "label=$LABEL_MODEL=$slug" 2>/dev/null)"
  rc=$?
  if [ "$rc" -ne 0 ]; then
    printf -- '-1\n'   # sentinel: query failed — callers must NOT treat as 0
    return 0
  fi
  if [ -n "$out" ]; then printf '%s\n' "$out" | grep -c .; else printf '0\n'; fi
}

# --- timer_check --------------------------------------------------------------
# timer_check <slug>
# FIRE-TIME logic, called after the grace period has slept. Re-checks live
# state instead of trusting the spawn moment (self-healing):
#   - live sessions exist -> do not shut down;
#   - no marker          -> server is external, leave it alone;
#   - otherwise          -> stop_splash (re-verifies pid + PID-reuse guard).
timer_check() {
  local slug="$1" n port pid

  local slug_port
  if ! slug_port="$(catalog_get "$slug" 3)"; then
    warn "timer_check: модель не знайдена в каталозі: $slug"
    return 1
  fi

  n="$(session_count "$slug")"
  if [ "$n" -eq -1 ]; then
    warn "не вдалося перевірити живі сесії (демон Docker недоступний?) — вимкнення splash скасовано"
    return 1
  fi
  if [ "$n" -gt 0 ]; then
    info "живих сесій для $slug: $n — модель не вимикаємо"
    return 0
  fi

  port="$slug_port"
  pid="$(marker_get_field "$port" pid)"
  if [ -z "$pid" ]; then
    info "маркера немає — сервер зовнішній, не чіпаємо"
    return 0
  fi

  # stop_splash re-verifies marker, pid-alive and PID-reuse guard itself.
  stop_splash "$slug"
}

# --- spawn_idle_timer ----------------------------------------------------------
# spawn_idle_timer <slug>
# Schedules a detached timer: after IDLE_SHUTDOWN_SEC seconds it runs
# timer_check <slug>. Detachment works as follows:
#   - `( ... ) &` runs the sleep+check in a subshell; the subshell inherits
#     all sourced functions (session_count, timer_check, ...) so it needs no
#     re-sourcing of libraries;
#   - output of the whole subshell is redirected to /dev/null so it never
#     writes into the parent's stdout/stderr after the parent may be gone;
#   - `disown` removes the job from the shell's job table so no SIGHUP is
#     delivered to the timer when the parent shell exits; `|| true` covers
#     shells/contexts where disown is unavailable.
# NOTE: spawning multiple timers for the same slug is safe and idempotent:
# each fire re-checks live state (sessions, marker, pid), the first stopper
# wins, and the others see no marker and no-op.
spawn_idle_timer() {
  local slug="$1"

  # Validate the slug exists in the catalog before scheduling anything.
  if ! catalog_get "$slug" 3 >/dev/null 2>&1; then
    die "spawn_idle_timer: модель не знайдена в каталозі: $slug"
  fi

  ( trap '' HUP; sleep "$IDLE_SHUTDOWN_SEC"; timer_check "$slug" ) >/dev/null 2>&1 &
  disown 2>/dev/null || true

  info "таймер бездіяльності заплановано для $slug (перевантаження через ${IDLE_SHUTDOWN_SEC} с)"
}

# --- splash_gc ----------------------------------------------------------------
# splash_gc
# Manual cleanup: for every cataloged model, if an ownership marker exists,
# its recorded pid is alive, and there are zero live sessions — stop that
# server. Prints a Ukrainian summary; always exits 0.
splash_gc() {
  local slug port pid n stopped=""

  while IFS= read -r slug; do
    [ -n "$slug" ] || continue

    port="$(catalog_get "$slug" 3)" || continue
    pid="$(marker_get_field "$port" pid)"
    [ -n "$pid" ] || continue
    kill -0 "$pid" 2>/dev/null || continue
    n="$(session_count "$slug")"
    if [ "$n" -eq -1 ]; then
      warn "не вдалося перевірити живі сесії (демон Docker недоступний?) — вимкнення splash скасовано"
      continue
    fi
    [ "$n" -eq 0 ] || continue

    if stop_splash "$slug"; then
      stopped="${stopped:+$stopped }$slug"
    fi
  done < <(catalog_slugs)

  if [ -n "$stopped" ]; then
    info "очищення виконано, зупинено: $stopped"
  else
    info "жоден сервер не потребує очищення"
  fi
  return 0
}
