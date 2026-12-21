#!/usr/bin/env bash
# ==========================================
# Виводить список моделей, які підтримує Splash (https://github.com/incoai/splash)
# Джерело: README репозиторію, секція "## Models" (таблиця Model | GGUF | MLX)
#
# Ланцюжок джерел: свіжий кеш (24 год) → мережа → старий кеш →
# vendor-снапшот splash-models-snapshot.tsv (комітиться у репо; TSV без
# парсингу — стійкий до зміни формату таблиці upstream).
# ==========================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
RAW_URL="https://raw.githubusercontent.com/incoai/splash/main/README.md"
CACHE_FILE="${TMPDIR:-/tmp}/splash-models-cache.txt"
CACHE_TTL_SEC=86400  # 24 години
# Vendor-снапшот upstream-списку (комітиться у репо): готовий TSV
# (назва<TAB>GGUF<TAB>MLX) БЕЗ awk-парсингу — стійкий до зміни формату таблиці
# upstream і до повної відсутності мережі/кешу. Останній фолбек ланцюжка.
SNAPSHOT_FILE="$SCRIPT_DIR/splash-models-snapshot.tsv"

FORMAT="table"   # table | ids | tsv | json
FORCE=0

usage() {
  cat << USAGE
Використання: $(basename "$0") [опції]

Опції:
  --format table|ids|tsv|json  Формат виводу (за замовчуванням: table)
  --refresh                    Ігнорувати кеш і оновити з GitHub
  -h, --help                   Ця довідка

Приклади:
  $(basename "$0")                 # таблиця: модель | GGUF ID | MLX ID
  $(basename "$0") --format ids    # лише GGUF ID (зручно для --model)
  $(basename "$0") --format tsv    # TSV: назва\tGGUF\tMLX (для парсингу)
  $(basename "$0") --format json   # JSON-масив об'єктів
USAGE
}

while [ $# -gt 0 ]; do
  case "$1" in
    --format) FORMAT="${2:?--format вимагає значення: table|ids|tsv|json}"; shift 2 ;;
    --format=*) FORMAT="${1#*=}"; shift ;;
    --refresh) FORCE=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "❌ Невідома опція: $1" >&2; usage; exit 1 ;;
  esac
done

case "$FORMAT" in table|ids|tsv|json) ;; *) echo "❌ Невідомий формат: $FORMAT (table|ids|tsv|json)" >&2; exit 1 ;; esac

# Портативний helper для mtime файлу (GNU stat -c, BSD stat -f, або 0 як fallback).
file_mtime() {
  stat -c %Y "$1" 2>/dev/null || stat -f %m "$1" 2>/dev/null || echo 0
}

# --- Парсинг таблиці моделей з секції "## Models" ---
# Рядок таблиці має вигляд: | Name | [`OWNER/REPO:VARIANT`](url) | [`OWNER/REPO`](url) |
parse_table() {
  printf '%s\n' "$readme" | awk '
    /^## Models/            { in_sec = 1; next }
    /^## /                  { in_sec = 0 }
    in_sec && /^\|/ {
      line = $0
      # пропускаємо заголовок та роздільник
      if (line ~ /^\|[ :-]*\|/ || line ~ /\| *-+ *\|/) next
      if (line ~ /^\| *Model *\|/) next
      # розділяємо клітинки
      n = split(line, cells, "|")
      # cells[1] порожній, cells[2]=name, cells[3]=gguf, cells[4]=mlx
      if (n < 4) next
      name = cells[2]; gguf = cells[3]; mlx = cells[4]
      gsub(/^ +| +$/, "", name)
      gsub(/^ +| +$/, "", gguf)
      gsub(/^ +| +$/, "", mlx)
      if (name == "" || name == "Model") next
      # витягуємо текст посилання з [`text`](url) -> text
      gsub(/^[^`]*`/, "", gguf); gsub(/`\].*$/, "", gguf)
      gsub(/^[^`]*`/, "", mlx);  gsub(/`\].*$/, "", mlx)
      print name "\t" gguf "\t" mlx
    }
  '
}

# --- Vendor-снапшот (останній фолбек ланцюжка) ---
# use_snapshot — встановлює MODELS з закоміченого TSV (назва\tGGUF\tMLX) БЕЗ
# парсингу: стійкий до зміни формату таблиці upstream та до відсутності
# мережі/кешу. rc 1, якщо снапшот відсутній або порожній.
use_snapshot() {
  local snap
  [ -f "$SNAPSHOT_FILE" ] || return 1
  snap="$(grep -v '^[[:space:]]*$' "$SNAPSHOT_FILE" || true)"
  [ -n "$snap" ] || return 1
  echo "⚠️ Мережа/кеш недоступні або формат таблиці upstream змінено — використовую vendor-снапшот: $SNAPSHOT_FILE" >&2
  MODELS="$snap"
  return 0
}

# --- Отримання README (спочатку валідний кеш, потім мережа, потім старий кеш) ---
readme=""
if [ "$FORCE" -eq 0 ] && [ -f "$CACHE_FILE" ]; then
  age=$(( $(date +%s) - $(file_mtime "$CACHE_FILE") ))
  if [ "$age" -lt "$CACHE_TTL_SEC" ]; then
    readme=$(cat "$CACHE_FILE")
  fi
fi

if [ -z "$readme" ]; then
  fetched=$(curl -fsSL --max-time 15 "$RAW_URL" 2>/dev/null || true)
  if [ -n "$fetched" ]; then
    readme="$fetched"
    printf '%s\n' "$readme" > "$CACHE_FILE" || true
  elif [ -f "$CACHE_FILE" ]; then
    readme=$(cat "$CACHE_FILE")
    echo "⚠️ Мережа недоступна — використовую застарілий кеш ($CACHE_FILE)" >&2
  fi
fi

# --- Джерело даних: розпарсений README або vendor-снапшот ---
# Ланцюжок: свіжий кеш → мережа → старий кеш → снапшот (TSV без парсингу).
MODELS=""
if [ -n "$readme" ]; then
  MODELS="$(parse_table)"
fi
if [ -z "$MODELS" ]; then
  if ! use_snapshot; then
    if [ -n "$readme" ]; then
      echo "❌ Не вдалося розпарсити таблицю моделей — структура README Splash могла змінитися." >&2
      echo "   Очікувалась секція '## Models' з таблицею | Model | GGUF example | MLX example |" >&2
    else
      echo "❌ Не вдалося отримати README зі Splash, кеш відсутній." >&2
      echo "   Перевір інтернет і запусти: $(basename "$0") --refresh" >&2
    fi
    echo "   Vendor-снапшот недоступний: $SNAPSHOT_FILE" >&2
    exit 1
  fi
fi

# --- Виведення у вибраному форматі ---
case "$FORMAT" in
  table)
    printf "%-45s %-58s %s\n" "MODEL" "GGUF ID (--model)" "MLX ID"
    printf '%.0s-' {1..140}; echo
    printf '%s\n' "$MODELS" | awk -F'\t' '{ printf "%-45s %-58s %s\n", $1, $2, $3 }'
    COUNT=$(printf '%s\n' "$MODELS" | wc -l | tr -d ' ')
    echo
    echo "Знайдено моделей: $COUNT"
    ;;
  ids)
    printf '%s\n' "$MODELS" | awk -F'\t' '{ print $2 }'
    ;;
  tsv)
    printf '%s\n' "$MODELS"
    ;;
  json)
    printf '%s\n' "$MODELS" | awk -F'\t' '
      BEGIN { printf "[\n" }
      {
        gsub(/"/, "\\\"", $1); gsub(/"/, "\\\"", $2); gsub(/"/, "\\\"", $3)
        printf "%s  {\"model\": \"%s\", \"gguf\": \"%s\", \"mlx\": \"%s\"}\n", (NR > 1 ? "," : ""), $1, $2, $3
      }
      END { print "]" }
    '
    ;;
esac
