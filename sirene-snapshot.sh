#!/usr/bin/env bash
# sirene-snapshot - download a dated snapshot of the French Sirene business register
# (legal units + establishments, Parquet) from data.gouv.fr, with retries and integrity checks.
#
# Usage: sirene-snapshot.sh [options]
#   --date YYYY-MM-DD   stock month to archive (default: 1st day of the current month).
#                       The files must have been published that month or later.
#   --dest DIR          root output directory (default: $SIRENE_DEST or ~/data/sirene)
#   --only NAME         only one file: StockUniteLegale or StockEtablissement (repeatable)
#   --dry-run           check the API, URLs (headers + Parquet magic bytes) and disk space;
#                       download nothing, send nothing
#   --final             last attempt: a failure is reported as final (auto on day FINAL_DAY)
#   --notify-env FILE   Telegram settings file (default: $SIRENE_NOTIFY_ENV or
#                       ~/.config/sirene-snapshot/notify.env)
#   -h, --help          show this help
#
# Output: <dest>/<date>/StockUniteLegale_<date>.parquet, StockEtablissement_<date>.parquet,
#         manifest.json (source, sizes, publication info), SHA256SUMS, OK
#
# Exit codes: 0 done / already complete, 1 API unreachable, 2 bad usage,
#             3 not published yet, 4 not enough disk space, 5 download/integrity failure
#
# Copyright (c) 2026 APPE-CORE - MIT License
set -uo pipefail

TARGET="$(date +%Y-%m)-01"
DEST="${SIRENE_DEST:-$HOME/data/sirene}"
NOTIFY_ENV="${SIRENE_NOTIFY_ENV:-$HOME/.config/sirene-snapshot/notify.env}"
FINAL_DAY="${SIRENE_FINAL_DAY:-03}"           # day of month treated as the last scheduled attempt
MIN_FREE_MARGIN=$(( ${SIRENE_MIN_FREE_GB:-2} * 1024 * 1024 * 1024 ))
MIN_FILE_SIZE=$(( 100 * 1024 * 1024 ))        # sanity floor per file
DRY=0; FINAL=0; ONLY=()

usage() { sed -n '2,24p' "$0" | sed 's/^# \{0,1\}//'; }

while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run)    DRY=1 ;;
    --final)      FINAL=1 ;;
    --date)       TARGET="${2:-}"; shift ;;
    --dest)       DEST="${2:-}"; shift ;;
    --only)       ONLY+=("${2:-}"); shift ;;
    --notify-env) NOTIFY_ENV="${2:-}"; shift ;;
    -h|--help)    usage; exit 0 ;;
    *) echo "unknown option: $1" >&2; usage >&2; exit 2 ;;
  esac
  shift
done

[[ "$TARGET" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]] || { echo "invalid --date: $TARGET" >&2; exit 2; }
for b in curl jq sha256sum flock; do
  command -v "$b" >/dev/null 2>&1 || { echo "missing dependency: $b" >&2; exit 2; }
done

FILES=(StockUniteLegale StockEtablissement)
if [ ${#ONLY[@]} -gt 0 ]; then
  for f in "${ONLY[@]}"; do
    case "$f" in StockUniteLegale|StockEtablissement) ;; *) echo "invalid --only: $f" >&2; exit 2 ;; esac
  done
  FILES=("${ONLY[@]}")
fi

[ "$(date +%d)" = "$FINAL_DAY" ] && FINAL=1
YM=$(echo "$TARGET" | tr -d - | cut -c1-6)                  # e.g. 202701
# data.gouv.fr resource titles use French month names ("... - janvier 2027 (format parquet)")
MONTHS_FR=(janvier février mars avril mai juin juillet août septembre octobre novembre décembre)
LABEL="${MONTHS_FR[$((10#${TARGET:5:2} - 1))]} ${TARGET:0:4}"
DIR="$DEST/$TARGET"
DATASET_ID="5b7ffc618b4c4169d30727e0"                        # "Base Sirene des entreprises et de leurs établissements"
API="https://www.data.gouv.fr/api/1/datasets/$DATASET_ID/"

log() { echo "$(date '+%F %T') $*"; }
notify() {
  [ "$DRY" = 1 ] && { log "(dry-run) notification skipped: $1"; return 0; }
  [ -f "$NOTIFY_ENV" ] || return 0
  # shellcheck source=/dev/null
  . "$NOTIFY_ENV"
  [ -n "${TELEGRAM_BOT_TOKEN:-}" ] && [ -n "${TELEGRAM_CHAT_ID:-}" ] || return 0
  curl -s -m 15 -o /dev/null "https://api.telegram.org/bot${TELEGRAM_BOT_TOKEN}/sendMessage" \
    --data-urlencode "chat_id=${TELEGRAM_CHAT_ID}" --data-urlencode "text=$1" || log "Telegram notification failed"
}
human() { numfmt --to=iec --suffix=B "$1" 2>/dev/null || echo "$1 B"; }

mkdir -p "$DEST"
exec 9>"$DEST/.sirene-snapshot.lock"
flock -n 9 || { log "another run is in progress, exiting"; exit 0; }

if [ -f "$DIR/OK" ]; then log "snapshot $TARGET already complete ($DIR), nothing to do"; exit 0; fi

log "start (stock: $TARGET, files: ${FILES[*]}, dry-run=$DRY, final=$FINAL)"
JSON=$(curl -sfL --retry 3 --retry-delay 20 -m 60 "$API") || {
  log "data.gouv.fr API unreachable"
  [ "$FINAL" = 1 ] && notify "Sirene snapshot $TARGET: data.gouv.fr unreachable on the last attempt. Run sirene-snapshot.sh manually."
  exit 1
}

declare -A URL SIZE TITLE MOD
MISSING=()
for f in "${FILES[@]}"; do
  # Resource "Sirene : Fichier <Stock...> - <month year> (format parquet)"; its URL starts with the publication timestamp YYYYMMDD-HHMMSS
  row=$(echo "$JSON" | jq -c --arg f "$f" '[.resources[] | select(.title | test("Fichier " + $f + " - .*format parquet"; "i"))] | sort_by(.last_modified) | last // empty')
  [ -z "$row" ] && { MISSING+=("$f (resource not found)"); continue; }
  URL[$f]=$(echo "$row" | jq -r .url)
  SIZE[$f]=$(echo "$row" | jq -r '.filesize // 0')
  TITLE[$f]=$(echo "$row" | jq -r .title)
  MOD[$f]=$(echo "$row" | jq -r .last_modified)
  pub=$(echo "${URL[$f]}" | grep -oE '/[0-9]{8}-[0-9]{6}/' | tr -dc 0-9 | cut -c1-6)
  log "$f: ${TITLE[$f]} | $(human "${SIZE[$f]}") | published ${pub:-?} | ${URL[$f]}"
  if { [ -z "$pub" ] || [ "$pub" -lt "$YM" ]; } && ! echo "${TITLE[$f]}" | grep -qi "$LABEL"; then
    MISSING+=("$f (latest published: ${TITLE[$f]#*- })")
  fi
done

if [ ${#MISSING[@]} -gt 0 ]; then
  log "not published yet for $TARGET: ${MISSING[*]}"
  if [ "$FINAL" = 1 ]; then
    notify "Sirene snapshot $TARGET: still not published on the last attempt (${MISSING[*]}). Run it manually once data.gouv.fr publishes it."
  elif [ "$DRY" = 0 ]; then
    notify "Sirene snapshot $TARGET: not published yet (${MISSING[*]}). Will retry on the next scheduled run."
  fi
  [ "$DRY" = 1 ] || exit 3
fi

TOTAL=0; for f in "${FILES[@]}"; do TOTAL=$((TOTAL + ${SIZE[$f]:-0})); done
mkdir -p "$DIR"
FREE=$(( $(df --output=avail -B1 "$DIR" | tail -1) ))
log "expected size $(human "$TOTAL"), free $(human "$FREE")"
if [ "$FREE" -lt $((TOTAL + MIN_FREE_MARGIN)) ]; then
  log "not enough disk space"
  [ "$DRY" = 1 ] || { notify "Sirene snapshot $TARGET: not enough disk space ($(human "$FREE") free, $(human "$TOTAL") needed + margin). Nothing downloaded."; exit 4; }
fi

if [ "$DRY" = 1 ]; then
  for f in "${FILES[@]}"; do
    [ -n "${URL[$f]:-}" ] || continue
    code=$(curl -sIL -o /dev/null -w '%{http_code}' -m 30 "${URL[$f]}")
    len=$(curl -sIL -m 30 "${URL[$f]}" | tr -d '\r' | awk 'tolower($1)=="content-length:"{v=$2} END{print v+0}')
    magic=$(curl -sfL -m 30 -r 0-3 "${URL[$f]}" | head -c 4)
    log "dry-run $f: HTTP $code, Content-Length $(human "$len") (API: $(human "${SIZE[$f]}")), Parquet header '$magic' $([ "$magic" = PAR1 ] && echo OK || echo UNEXPECTED)"
  done
  rmdir "$DIR" 2>/dev/null
  log "dry-run finished, nothing downloaded"; exit 0
fi

T0=$(date +%s); ERR=()
for f in "${FILES[@]}"; do
  out="$DIR/${f}_${TARGET}.parquet"; part="$out.part"
  log "downloading $f -> $out"
  # -C - resumes a partial file left by a previous attempt; abort if slower than 50 kB/s for 5 min
  curl -fL --retry 5 --retry-delay 30 --retry-all-errors -C - --speed-limit 50000 --speed-time 300 -o "$part" "${URL[$f]}" \
    || { ERR+=("$f: download interrupted"); continue; }
  got=$(stat -c %s "$part")
  if [ "${SIZE[$f]:-0}" -gt 0 ] && [ "$got" -ne "${SIZE[$f]}" ]; then ERR+=("$f: size $got instead of ${SIZE[$f]}"); continue; fi
  if [ "$got" -lt "$MIN_FILE_SIZE" ]; then ERR+=("$f: file too small ($(human "$got"))"); continue; fi
  if [ "$(head -c 4 "$part")" != PAR1 ] || [ "$(tail -c 4 "$part")" != PAR1 ]; then ERR+=("$f: not a complete Parquet file"); continue; fi
  mv "$part" "$out"; log "$f OK ($(human "$got"))"
done

if [ ${#ERR[@]} -gt 0 ]; then
  log "failed: ${ERR[*]}"
  if [ "$FINAL" = 1 ]; then notify "Sirene snapshot $TARGET: failed on the last attempt (${ERR[*]}). Run it manually."
  else notify "Sirene snapshot $TARGET: failed (${ERR[*]}). The next run resumes the partial file."; fi
  exit 5
fi

( cd "$DIR" && sha256sum ./*.parquet > SHA256SUMS )
FILES_JSON=$(for f in "${FILES[@]}"; do
  jq -n --arg n "${f}_${TARGET}.parquet" --arg t "${TITLE[$f]}" --arg u "${URL[$f]}" --arg m "${MOD[$f]}" --argjson s "${SIZE[$f]:-0}" \
    '{name: $n, title: $t, url: $u, last_modified: $m, size: $s}'
done | jq -s .)
jq -n --arg date "$TARGET" --arg at "$(date -Is)" --argjson files "$FILES_JSON" \
  --arg src "https://www.data.gouv.fr/datasets/$DATASET_ID/" \
  '{stock: $date, downloaded_at: $at, source: $src, licence: "Licence Ouverte / Open Licence 2.0 (Insee)", files: $files}' > "$DIR/manifest.json"
touch "$DIR/OK"

TOT=$(du -sb "$DIR" | cut -f1); DUR=$(( ($(date +%s) - T0) / 60 ))
log "snapshot complete: $(human "$TOT") in ${DUR} min"
notify "Sirene snapshot $TARGET complete ✅
${FILES[*]} (Parquet), $(human "$TOT"), ${DUR} min.
Folder: $DIR (manifest.json, SHA256SUMS). Free space left: $(human "$(df --output=avail -B1 "$DIR" | tail -1)")."
exit 0
