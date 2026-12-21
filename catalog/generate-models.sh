#!/usr/bin/env bash
# ==========================================
# catalog/generate-models.sh — генерує catalog/models.conf з upstream-списку
# моделей Splash (https://github.com/incoai/splash).
#
# Викликається install.sh (крок 2/10) під час встановлення/оновлення;
# можна запускати й вручну (напр. щоб переглянути майбутні зміни).
#
# Логіка:
#   1. Upstream-список (назва \t GGUF-id \t MLX-id) береться з
#      list-models.sh (--refresh --format tsv) або з готового TSV
#      (--tsv FILE — офлайн/тести).
#   2. Merge з попередньою копією каталогу (--prev FILE):
#      - запис із тим самим model_id ЗБЕРІГАЄТЬСЯ (slug, порт, flags, note —
#        ручна curation недоторканна); виключення: якщо flags ЗАЛИШИЛИСЬ
#        ПОРОЖНІМИ (= не курсовані) і родина моделі має відомий 4-bit KV —
#        flags засіваються (міграція; явні значення, включно з --kv-format,
#        завжди перемагають);
#      - нова модель: slug похідний від назви (див. slug_from_name),
#        порт = max(використані)+1 (старт від 8000), flags — family-specific
#        4-bit KV (див. family_kv_flags; інші родини — порожньо = дефолтний
#        int8 Splash), note = upstream-назва.
#   3. Записів, яких немає в upstream, у новому каталозі НЕМАЄ
#      (каталог дзеркалить upstream); генератор згадує їх у summary.
#   4. --pi-conf FILE: pi-models.conf доповнюється tuning-записами
#      (дефолти: контекст 128K) для slug, яких там ще немає; існуючі
#      записи (уключині curated-значення) не чіпаються.
#   5. Запис models.conf — атомарний (temp-файл у тому самому каталозі
#      + mv) і лише після валідації: bash -n + source + catalog_validate
#      у підпроцесі. Невалідний результат → цільовий файл не торкається, rc 1.
#
# Код повернення: 0 — успіх; 1 — помилка (цільові файли не змінено).
# bash 3.2 compatible (macOS): no declare -A, no ${var,,}, no mapfile.
# ==========================================
set -euo pipefail

GEN_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TMPL_FILE="$GEN_LIB_DIR/models.conf.tmpl"
LIST_MODELS="$GEN_LIB_DIR/list-models.sh"

OUT=""
PI_CONF=""
PREV=""
TSV_FILE=""

usage() {
  cat << USAGE
Використання: $(basename "$0") [опції]

Генерує catalog/models.conf з upstream-списку моделей Splash
(отримання списку — через catalog/list-models.sh).

Опції:
  --out FILE         куди записати згенерований models.conf
                     (без опції — каталог друкується у stdout)
  --pi-conf FILE     pi-models.conf: доповнити tuning-записами для
                     нових slug (існуючі записи не чіпаються)
  --prev FILE        попередня копія models.conf (merge-база: записи
                     існуючих моделей зберігаються як є)
  --tsv FILE         готовий TSV (назва<TAB>GGUF<TAB>MLX) замість
                     запитів до list-models.sh (офлайн/тести)
  -h, --help         ця довідка

Приклади:
  # так це робить install.sh:
  $(basename "$0") --out models.conf --pi-conf ../agents/pi/pi-models.conf --prev /tmp/prev.conf
  # офлайн/тести:
  $(basename "$0") --tsv models.tsv --out /tmp/models.conf
USAGE
}

while [ $# -gt 0 ]; do
  case "$1" in
    --out)       OUT="${2:?--out вимагає значення}"; shift 2 ;;
    --out=*)     OUT="${1#*=}"; shift ;;
    --pi-conf)   PI_CONF="${2:?--pi-conf вимагає значення}"; shift 2 ;;
    --pi-conf=*) PI_CONF="${1#*=}"; shift ;;
    --prev)      PREV="${2:?--prev вимагає значення}"; shift 2 ;;
    --prev=*)    PREV="${1#*=}"; shift ;;
    --tsv)       TSV_FILE="${2:?--tsv вимагає значення}"; shift 2 ;;
    --tsv=*)     TSV_FILE="${1#*=}"; shift ;;
    -h|--help)   usage; exit 0 ;;
    *) echo "❌ Невідома опція: $1" >&2; usage >&2; exit 1 ;;
  esac
done

die()  { printf '❌ %s\n' "$1" >&2; exit 1; }
warn() { printf '⚠️  %s\n' "$1" >&2; }
# Summary: у stdout, коли пишемо у --out (зручно для логів install.sh);
# у stderr, коли каталог іде у stdout (щоб не псувати pipe).
if [ -n "$OUT" ]; then
  log() { printf 'ℹ️  %s\n' "$1"; }
else
  log() { printf 'ℹ️  %s\n' "$1" >&2; }
fi

GEN_TMP="$(mktemp -d)"
trap 'rm -rf "$GEN_TMP"' EXIT

# --- Helpers ----------------------------------------------------------------------

# slug_from_name <name> — slug із назви моделі:
#   - прибираються групи " (...)" (напр. "(including Ornith-1.5-122B)");
#   - lower-case, крапки прибираються ('Qwen3.6' -> 'qwen36');
#   - усе крім [a-z0-9] -> '-', подвійні дефіси скорочуються, краї обрізаються.
# Результат відповідає [a-z0-9-]+ (порожній -> 'model' у викликача).
slug_from_name() {
  printf '%s' "$1" \
    | tr '[:upper:]' '[:lower:]' \
    | tr -d '.' \
    | sed 's/ *([^)]*)//g; s/[^a-z0-9]/-/g; s/--*/-/g; s/^-//; s/-$//'
}

# sanitize_field <text> — видаляє символи, які ламають conf-запис або
# виконали б код під час source: " ` $ | \
sanitize_field() {
  printf '%s' "$1" | sed 's/["`$|\\]//g'
}

# field_count <record> — кількість полів, розділених '|'.
field_count() {
  printf '%s' "$1" | awk -F'|' '{print NF}'
}

# family_kv_flags <model_id> — 4-bit KV-формат за родиною моделі (бо splash
# відхиляє 4-bit для всіх родин, крім тих, де він є рідним для тренування):
#   Qwen4-35B-A3B  → --kv-format nvfp4          (~1.7× контексту в тій самій KV-пам'яті)
#   Muse-Glimmer   → --kv-format q4_gs32_zpf16
#   інші родини    → (порожньо; splash сам візьме дефолтний int8)
# Мапа живе ТУТ (генератор), щоб пер-модельні flags були видимі та керовані
# у catalog/models.conf (поле 4): splash_start лише дописує flags запису після
# глобальних дефолтів — жодного коду-мапи в lib/.
family_kv_flags() {
  case "$1" in
    *Qwen4-35B-A3B*) printf -- '--kv-format nvfp4' ;;
    *Muse-Glimmer*)  printf -- '--kv-format q4_gs32_zpf16' ;;
  esac
}

# --- 1. Upstream-список (назва \t GGUF \t MLX) -------------------------------------
upstream_tsv=""
if [ -n "$TSV_FILE" ]; then
  [ -f "$TSV_FILE" ] || die "TSV-файл не знайдено: $TSV_FILE"
  upstream_tsv="$(cat "$TSV_FILE")"
else
  [ -f "$LIST_MODELS" ] \
    || die "не знайдено $LIST_MODELS поряд із генератором"
  if ! upstream_tsv="$("$LIST_MODELS" --refresh --format tsv)"; then
    die "не вдалося отримати upstream-список (list-models.sh) — перевірте мережу або кеш"
  fi
fi
upstream_tsv="$(printf '%s\n' "$upstream_tsv" | grep -v '^[[:space:]]*$' || true)"
[ -n "$upstream_tsv" ] || die "upstream-список порожній — каталог не згенеровано"

# --- 2. Попередня копія (merge-база) ------------------------------------------------
# prev_records: лише валідні записи (рівно 5 полів, slug [a-z0-9-]+,
# model_id із безпечних символів, порт 1-65535). Невалідні — warn + пропуск.
prev_records=""
if [ -n "$PREV" ]; then
  if [ ! -f "$PREV" ]; then
    warn "--prev: файл не знайдено ($PREV) — генерую без merge"
  else
    prev_raw=""
    if ! prev_raw="$(bash -c '
        set -e
        . "$1"
        for _e in "${MODELS_CATALOG[@]}"; do printf "%s\n" "$_e"; done
      ' _ "$PREV" 2>/dev/null)"; then
      warn "--prev: не вдалося прочитати $PREV — генерую без merge"
      prev_raw=""
    fi
    if [ -n "$prev_raw" ]; then
      while IFS= read -r _rec; do
        [ -n "$_rec" ] || continue
        _slug="$(printf '%s' "$_rec" | cut -d'|' -f1)"
        _mid="$(printf '%s' "$_rec" | cut -d'|' -f2)"
        _port="$(printf '%s' "$_rec" | cut -d'|' -f3)"
        _nf="$(field_count "$_rec")"
        _ok=1
        [ "$_nf" -eq 5 ] || _ok=0
        [ -n "$_mid" ] || _ok=0
        case "$_slug" in ''|*[!a-z0-9-]*) _ok=0 ;; esac
        case "$_mid" in ''|*[!A-Za-z0-9._:/+-]*) _ok=0 ;; esac
        case "$_port" in ''|*[!0-9]*) _ok=0 ;; esac
        if [ "$_ok" -eq 1 ]; then
          if [ "$_port" -lt 1 ] || [ "$_port" -gt 65535 ]; then _ok=0; fi
        fi
        if [ "$_ok" -ne 1 ]; then
          warn "--prev: невалідний запис пропущено: $_rec"
          continue
        fi
        if [ -n "$prev_records" ]; then
          prev_records="$prev_records
$_rec"
        else
          prev_records="$_rec"
        fi
      done <<EOF_PREV_FILTER
$prev_raw
EOF_PREV_FILTER
    fi
  fi
fi

# --- 3. Прохід 1: id з upstream (для зіставлення з prev) ------------------------------
# Додаємо лише валідні id — невалідні (патологічні) upstream-рядки відкидаються
# і в основному циклі, щоб не псувати подальше case-зіставлення.
upstream_ids="|"
while IFS=$'\t' read -r _u_name _u_gguf _u_mlx; do
  [ -n "$_u_name" ] || continue
  case "$_u_gguf" in ''|*[!A-Za-z0-9._:/+-]*) continue ;; esac
  upstream_ids="$upstream_ids$_u_gguf|"
done <<EOF_UPSTREAM_IDS
$upstream_tsv
EOF_UPSTREAM_IDS

# --- 4. Прохід 2: резервуємо slug/порт записів prev, що є в upstream --------------------
# Резервування ДО основного циклу гарантує, що похідний slug нової моделі
# не перетнеться зі slug збереженого запису (і навпаки).
used_slugs="|"
used_ports="|"
max_used_port=7999
if [ -n "$prev_records" ]; then
  while IFS= read -r _rec; do
    [ -n "$_rec" ] || continue
    _slug="$(printf '%s' "$_rec" | cut -d'|' -f1)"
    _mid="$(printf '%s' "$_rec" | cut -d'|' -f2)"
    _port="$(printf '%s' "$_rec" | cut -d'|' -f3)"
    case "$upstream_ids" in
      *"|$_mid|"*)
        used_slugs="$used_slugs$_slug|"
        used_ports="$used_ports$_port|"
        if [ "$_port" -gt "$max_used_port" ]; then
          max_used_port="$_port"
        fi
        ;;
    esac
  done <<EOF_PREV_RESERVE
$prev_records
EOF_PREV_RESERVE
fi

# --- 5. Основний прохід: формування записів ---------------------------------------------
records_file="$GEN_TMP/records.txt"
: > "$records_file"
kept_ids="|"
seen_ids="|"
kept=0
added=0

while IFS=$'\t' read -r m_name m_gguf _m_mlx; do
  [ -n "$m_name" ] || continue

  # model_id: лише символи валідного HF-ідентифікатора (інакше — injection
  # у conf-запис). Такі рядки upstream вважаємо бракованими і пропускаємо.
  case "$m_gguf" in
    ''|*[!A-Za-z0-9._:/+-]*)
      warn "upstream: невалідний model_id — пропускаю: '$m_gguf' ($m_name)"
      continue
      ;;
  esac

  # Дедуплікація upstream по model_id.
  case "$seen_ids" in
    *"|$m_gguf|"*)
      warn "upstream: дубль model_id — пропускаю: $m_gguf"
      continue
      ;;
  esac
  seen_ids="$seen_ids$m_gguf|"

  # Запис prev із тим самим model_id → зберігаємо ЯК Є (рівно 5 полів).
  matched=""
  if [ -n "$prev_records" ]; then
    while IFS= read -r _rec; do
      [ -n "$_rec" ] || continue
      if [ "$(printf '%s' "$_rec" | cut -d'|' -f2)" = "$m_gguf" ]; then
        matched="$_rec"
        break
      fi
    done <<EOF_MATCH_PREV
$prev_records
EOF_MATCH_PREV
  fi

  if [ -n "$matched" ]; then
    # Міграція family kv-format: у ЗБЕРЕЖЕНОГО запису flags ПОРОЖНІ (= не
    # курсовані) і родина моделі має відомий 4-bit токен — сіємо його.
    # Явні flags (включно з будь-яким --kv-format) недоторканні: курсуція
    # завжди перемагає сідинг.
    _m_flags="$(printf '%s' "$matched" | cut -d'|' -f4)"
    if [ -z "$_m_flags" ]; then
      _m_seed="$(family_kv_flags "$m_gguf")"
      if [ -n "$_m_seed" ]; then
        matched="$(printf '%s' "$matched" | cut -d'|' -f1-3)|${_m_seed}|$(printf '%s' "$matched" | cut -d'|' -f5)"
      fi
    fi
    printf '%s\n' "$matched" >> "$records_file"
    kept_ids="$kept_ids$m_gguf|"
    kept=$((kept + 1))
    continue
  fi

  # Нова модель: унікальний slug + наступний вільний порт.
  base_slug="$(slug_from_name "$m_name")"
  if [ -z "$base_slug" ]; then base_slug="model"; fi
  cand="$base_slug"
  suffix=2
  while :; do
    clash=0
    case "$used_slugs" in *"|$cand|"*) clash=1 ;; esac
    if [ "$clash" -eq 0 ]; then break; fi
    cand="$base_slug-$suffix"
    suffix=$((suffix + 1))
  done

  new_port=$((max_used_port + 1))
  if [ "$new_port" -gt 65535 ]; then
    warn "порти вичерпано (>65535) — пропускаю модель: $m_name"
    continue
  fi
  max_used_port="$new_port"
  used_slugs="$used_slugs$cand|"
  used_ports="$used_ports$new_port|"

  note="$(sanitize_field "$m_name")"
  printf '%s\n' "$cand|$m_gguf|$new_port|$(family_kv_flags "$m_gguf")|$note" >> "$records_file"
  added=$((added + 1))
done <<EOF_UPSTREAM_MAIN
$upstream_tsv
EOF_UPSTREAM_MAIN

# Каталог не може бути порожнім: порожній масив ламав би source+set -u
# у лончерах (bash 3.2: "${ARR[@]}" на порожньому масиві — unbound variable).
if [ ! -s "$records_file" ]; then
  die "не вдалося згенерувати жодного запису — цільовий файл не створено"
fi

# --- 6. Збірка models.conf (шаблон + записи) ---------------------------------------------
[ -f "$TMPL_FILE" ] || die "не знайдено шаблон $TMPL_FILE"
entries_file="$GEN_TMP/entries.txt"
sed 's/.*/  "&"/' "$records_file" > "$entries_file"

# Temp — у тому самому каталозі, що й ціль (для атомарного mv на тій самій ФС).
if [ -n "$OUT" ]; then
  out_dir="$(dirname "$OUT")"
  mkdir -p "$out_dir"
  tmp_out="$out_dir/.models.conf.gen.$$"
else
  tmp_out="$(mktemp)"
fi

ENTRIES_FILE="$entries_file" awk '
  $0 == "__MODELS_ENTRIES__" {
    while ((getline _ln < ENVIRON["ENTRIES_FILE"]) > 0) print _ln
    next
  }
  { print }
' "$TMPL_FILE" > "$tmp_out"
chmod 644 "$tmp_out" 2>/dev/null || true

# --- 7. Валідація результату (до атомарної заміни) ------------------------------------------
if ! bash -n "$tmp_out"; then
  warn "згенерований файл не минув bash -n — цільовий файл не змінено"
  rm -f "$tmp_out"
  exit 1
fi
if ! bash -c '. "$1"; catalog_validate' _ "$tmp_out"; then
  warn "згенерований каталог не минув catalog_validate — цільовий файл не змінено"
  rm -f "$tmp_out"
  exit 1
fi

if [ -n "$OUT" ]; then
  mv "$tmp_out" "$OUT"
else
  cat "$tmp_out"
  rm -f "$tmp_out"
fi

# --- 8. pi-models.conf: доповнення tuning для нових slug --------------------------------------
if [ -n "$PI_CONF" ]; then
  if [ ! -f "$PI_CONF" ]; then
    warn "--pi-conf: файл не знайдено ($PI_CONF) — pi-tuning пропущено"
  else
    pi_raw=""
    if ! pi_raw="$(bash -c '
        set -e
        . "$1"
        for _e in "${PI_MODEL_TUNING[@]}"; do printf "%s\n" "$_e"; done
      ' _ "$PI_CONF" 2>/dev/null)"; then
      warn "--pi-conf: не вдалося прочитати $PI_CONF — pi-tuning пропущено"
      pi_raw=""
    fi
    pi_slugs="|"
    if [ -n "$pi_raw" ]; then
      while IFS= read -r _e; do
        [ -n "$_e" ] || continue
        _s="$(printf '%s' "$_e" | cut -d'|' -f1)"
        if [ -n "$_s" ]; then pi_slugs="$pi_slugs$_s|"; fi
      done <<EOF_PI_SLUGS
$pi_raw
EOF_PI_SLUGS
    fi

    pi_new_records=""
    n_pi=0
    while IFS= read -r _rec; do
      [ -n "$_rec" ] || continue
      _slug="$(printf '%s' "$_rec" | cut -d'|' -f1)"
      _note="$(printf '%s' "$_rec" | cut -d'|' -f5)"
      case "$pi_slugs" in *"|$_slug|"*) continue ;; esac
      # Дефолтний tuning — ті самі значення, що й в наявному файлі (128K).
      pi_new_records="$pi_new_records$_slug|128000|16384|25600|19200|$_note
"
      n_pi=$((n_pi + 1))
    done < "$records_file"

    if [ "$n_pi" -gt 0 ]; then
      pi_new_file="$GEN_TMP/pi-models.conf.new"
      if PI_NEW="$pi_new_records" awk '
          {
            if ($0 == ")") {
              _n = split(ENVIRON["PI_NEW"], _lines, "\n")
              for (_i = 1; _i <= _n; _i++) {
                if (_lines[_i] != "") printf "  \"%s\"\n", _lines[_i]
              }
            }
            print
          }
        ' "$PI_CONF" > "$pi_new_file" \
        && bash -n "$pi_new_file" \
        && bash -c '. "$1"' _ "$pi_new_file" 2>/dev/null; then
        mv "$pi_new_file" "$PI_CONF"
        log "pi-tuning: додано $n_pi записів у $(basename "$PI_CONF")"
      else
        warn "pi-tuning: не вдалося валідно доповнити $PI_CONF — файл не змінено"
        rm -f "$pi_new_file"
      fi
    fi
  fi
fi

# --- 9. Summary --------------------------------------------------------------------------------
removed_count=0
removed_slugs=""
if [ -n "$prev_records" ]; then
  while IFS= read -r _rec; do
    [ -n "$_rec" ] || continue
    _mid="$(printf '%s' "$_rec" | cut -d'|' -f2)"
    _slug="$(printf '%s' "$_rec" | cut -d'|' -f1)"
    case "$kept_ids" in
      *"|$_mid|"*) ;;
      *)
        removed_count=$((removed_count + 1))
        if [ -n "$removed_slugs" ]; then
          removed_slugs="$removed_slugs $_slug"
        else
          removed_slugs="$_slug"
        fi
        ;;
    esac
  done <<EOF_REMOVED
$prev_records
EOF_REMOVED
fi

if [ "$removed_count" -gt 0 ]; then
  warn "прибрано $removed_count записів, яких немає в upstream: $removed_slugs"
  log "каталог: збережено $kept, додано $added, прибрано $removed_count"
else
  log "каталог: збережено $kept, додано $added"
fi
if [ -n "$OUT" ]; then
  log "записано: $OUT"
fi