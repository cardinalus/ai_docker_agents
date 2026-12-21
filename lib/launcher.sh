#!/usr/bin/env bash
# lib/launcher.sh — спільний фронт-енд лончерів pic/pid.
#
# Sourced, never executed directly. Safe to source multiple times
# (double-source guard via LAUNCHER_SOURCED).
#
# Залежності (self-source-яться з guard-ами, тож ordering не критичний):
#   lib/common.sh        (die/info/warn, model_picker)
#   catalog/models.conf  (catalog_get/catalog_slugs/catalog_validate)
#   lib/lifecycle.sh     (splash_gc для дії `gc`)
#
# Стек-root-bootstrap (пошук stack_root) лишається у власних лончерах —
# ця бібліотека отримує stack_root ЯК АРГУМЕНТ.
#
# bash 3.2 compatible (macOS): no declare -A, no ${var,,}, no mapfile.

# --- Double-source guard -------------------------------------------------------
if [ -n "${LAUNCHER_SOURCED:-}" ]; then
  return 0
fi

LAUNCHER_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# --- Dependencies ( кожна бібліотека має double-source guard) -------------------
if [ ! -f "$LAUNCHER_LIB_DIR/common.sh" ]; then
  printf '❌ Не знайдено lib/common.sh поряд із launcher.sh: %s\n' \
    "$LAUNCHER_LIB_DIR/common.sh" >&2
  exit 1
fi
# shellcheck source=./common.sh
. "$LAUNCHER_LIB_DIR/common.sh"

if [ ! -f "$LAUNCHER_LIB_DIR/../catalog/models.conf" ]; then
  die "Не знайдено catalog/models.conf: $LAUNCHER_LIB_DIR/../catalog/models.conf"
fi
# shellcheck source=../catalog/models.conf
. "$LAUNCHER_LIB_DIR/../catalog/models.conf"

if [ ! -f "$LAUNCHER_LIB_DIR/lifecycle.sh" ]; then
  die "Не знайдено lib/lifecycle.sh поряд із launcher.sh: $LAUNCHER_LIB_DIR/lifecycle.sh"
fi
# shellcheck source=./lifecycle.sh
. "$LAUNCHER_LIB_DIR/lifecycle.sh"

LAUNCHER_SOURCED=1

# --- Stack config (agent-stack.conf) — ЯК ДАНІ -----------------------------------
# launcher_read_stack_conf <stack_root>
# Друкує DEFAULT_MODEL з <stack_root>/agent-stack.conf (останній випадок),
# розбираючи файл ЯК ДАНІ через sed — ніколи не source/eval (конфіг пише
# install.sh, але data-парсинг робить лончер стійким до пошкодженого/чужого
# вмісту). Відсутній файл або ключ → порожній вивід. Завжди rc 0.
launcher_read_stack_conf() {
  local conf="$1/agent-stack.conf"
  [ -f "$conf" ] || return 0
  sed -n 's/^DEFAULT_MODEL=//p' "$conf" | tail -n 1
}

# --- Спільний фронт-енд ----------------------------------------------------------
# launcher_init <usage_fn> <env_default_model> <stack_root> [args...]
#
#   <usage_fn>           ім'я функції довідника лончера (викликається для -h)
#   <env_default_model>  значення PIC_DEFAULT_MODEL / PID_DEFAULT_MODEL ("" якщо не задано)
#   <stack_root>         корінь стеку (для agent-stack.conf)
#   [args...]            решта командного рядка
#
# Покроково (ідентично для pic і pid):
#   1. Читає agent-stack.conf ЯК ДАНІ (лише коли env-дефолт порожній — env
#      лишається вищим за пріоритетом).
#   2. Парсить перший аргумент: -h|--help → usage + exit 0;
#      gc → splash_gc + exit з його rc; --model <slug> → явний slug;
#      --model (без значення) → інтрактивний вибір (model_picker), явний.
#   3. Дефолтний slug: явний (--model) > env > conf > 'qwen4'.
#   4. Фолбек: НЕявний slug, якого немає в каталозі (каталог генерується з
#      upstream і може змінитися) → перший запис каталогу + warn.
#   5. Валідація в каталозі; die зі списком відомих slug.
#
# Встановлює globals:
#   LAUNCHER_SLUG       розв'язаний і валідний slug
#   LAUNCHER_MODEL_ID   model_id запису каталогу для slug
#   LAUNCHER_PORT       порт запису каталогу для slug
#   LAUNCHER_ARGS       решта аргументів (масив; розкривати через
#                       ${LAUNCHER_ARGS[@]+"${LAUNCHER_ARGS[@]}"})
launcher_init() {
  local usage_fn="$1" env_default="$2" stack_root="$3"
  shift 3

  local conf_default="" slug="" explicit=0 picked first_slug

  # 1. Конфіг стеку ЯК ДАНІ (env вищий за пріоритет — тому лише коли env порожній).
  if [ -z "$env_default" ]; then
    conf_default="$(launcher_read_stack_conf "$stack_root")"
  fi

  # 3. Дефолтний slug (явність визначається нижче, за фактичним джерелом).
  if [ -n "$env_default" ]; then
    slug="$env_default"
    explicit=1
  elif [ -n "$conf_default" ]; then
    slug="$conf_default"
  else
    slug="qwen4"
  fi

  # 2. CLI-парсинг: дивиться ЛИШЕ на перший аргумент (усі інші — аргументи агента).
  if [ $# -gt 0 ]; then
    case "$1" in
      -h|--help)
        "$usage_fn"
        exit 0
        ;;
      gc)
        shift
        splash_gc
        exit $?
        ;;
      --model)
        # --model <slug> — пряме значення (наступний аргумент не починається
        # з '-'); --model без значення (кінець аргументів або далі прапорець) —
        # інтрактивний вибір моделі зі списку каталогу.
        if [ $# -ge 2 ] && [ "${2#-}" = "$2" ]; then
          slug="$2"
          explicit=1
          shift 2
        else
          shift
          if picked="$(model_picker)"; then
            slug="$picked"
            explicit=1
          else
            die "модель не вибрано"
          fi
        fi
        ;;
    esac
  fi

  # Решта аргументів — для агента. bash 3.2 + set -u: "$@" з нулем аргументів
  # — unbound-variable error, тож присвоюємо лише за наявності аргументів.
  if [ $# -gt 0 ]; then
    LAUNCHER_ARGS=("$@")
  else
    LAUNCHER_ARGS=()
  fi

  # 4. Фолбек для неявних slug, яких немає в каталозі.
  # Без пайпа на head: pipefail + SIGPIPE у head убив би скрипт (rc 141).
  if [ "$explicit" -eq 0 ] && ! catalog_get "$slug" 3 >/dev/null 2>&1; then
    first_slug="$(catalog_slugs)"
    first_slug="${first_slug%%$'\n'*}"
    if [ -n "$first_slug" ] && [ "$first_slug" != "$slug" ]; then
      warn "дефолтна модель '$slug' відсутня в каталозі — беремо першу доступну: $first_slug"
      slug="$first_slug"
    fi
  fi

  # 5. Валідація в каталозі (die зі списком відомих slug).
  if ! LAUNCHER_MODEL_ID="$(catalog_get "$slug" 2)"; then
    die "Модель '$slug' не знайдена у каталозі. Доступні: $(catalog_slugs | tr '\n' ' ')"
  fi
  LAUNCHER_PORT="$(catalog_get "$slug" 3)"
  LAUNCHER_SLUG="$slug"
}