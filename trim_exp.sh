#!/usr/bin/env bash
set -Eeuo pipefail

MODE=${1:?usage: trim_exp.sh <nodiscard|online_discard|fstrim> [full|fb_only|work_only]}
EXP_KIND=${2:-full}
BASE_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)

DEVICE=${DEVICE:-/dev/nvme1n1}
MNT=${MNT:-/media/nvme}
FB_DIR=${FB_DIR:-$MNT/filebench}
WK_DIR=${WK_DIR:-$MNT/work}
LOG_ROOT=${LOG_ROOT:-$BASE_DIR/logs}

RUNTIME_SEC=${FILEBENCH_RUNTIME_SEC:-${FB_RUNTIME_SEC:-900}}
DELETE_TICK_SEC=${DELETE_TICK_SEC:-1}
DELETE_RATE_GIB_PER_MIN=${DELETE_RATE_GIB_PER_MIN:-1}
FSTRIM_INTERVAL_SEC=${FSTRIM_INTERVAL_SEC:-60}
WAIT_RUNNING_TIMEOUT_SEC=${WAIT_RUNNING_TIMEOUT_SEC:-7200}
RUNNING_POLL_LOG_SEC=${RUNNING_POLL_LOG_SEC:-15}

FB_LOGICAL_GIB=${FB_LOGICAL_GIB:-14}
FB_SET_COUNT=${FB_SET_COUNT:-1}
FB_PREALLOC=${FB_PREALLOC:-90}
FB_MEANFILE_KIB=${FB_MEANFILE_KIB:-128}
FB_FILESIZE_MODE=${FB_FILESIZE_MODE:-fixed}
FB_THREADS=${FB_THREADS:-50}
FB_DIRWIDTH=${FB_DIRWIDTH:-20}
FB_IOSIZE=${FB_IOSIZE:-1m}
FB_APPEND=${FB_APPEND:-16k}
FB_SET_ENTRIES=${FB_SET_ENTRIES:-auto}

WK_TARGET_GIB=${WK_TARGET_GIB:-12}
WK_MIN_GIB=${WK_MIN_GIB:-6}
WK_DIRS=${WK_DIRS:-16}
# 128k,512k,1m
#WK_SIZES=${WK_SIZES:-128k,512k,1m}
#WK_WEIGHTS=${WK_WEIGHTS:-6,3,1}
#WK_SIZES=${WK_SIZES:-4m,64m,1024m}
#WK_WEIGHTS=${WK_WEIGHTS:-10}
WK_SIZES=${WK_SIZES:-128k,256k,512k,1m,2m}
WK_WEIGHTS=${WK_WEIGHTS:-2,2,2,2,2}
WK_SEED=${WK_SEED:-20260326}
DEL_SEED=${DEL_SEED:-20260327}
WK_PROGRESS_SEC=${WK_PROGRESS_SEC:-5}
# 새로 추가된 변수: work 데이터셋과 filebench 데이터셋이 섞이는 비율 (0~100)
WK_MIX_PERCENT=${WK_MIX_PERCENT:-100}

DO_BLKDISCARD=${DO_BLKDISCARD:-1}
SETUP_NODELALLOC=${SETUP_NODELALLOC:-1}

TS=$(date +%Y%m%d_%H%M%S)
LOG_DIR="$LOG_ROOT/${TS}_${MODE}_${EXP_KIND}"
WML_DIR="$LOG_DIR/wml"
META_LOG="$LOG_DIR/meta.log"
SETUP_LOG="$LOG_DIR/setup.log"
RUN_LOG="$LOG_DIR/run.log"
WK_CREATE_LOG="$LOG_DIR/work_create.log"
DEL_LOG="$LOG_DIR/del.log"
TRIM_LOG="$LOG_DIR/trim.log"
CHECK_LOG="$LOG_DIR/check.log"
RESULT_LOG="$LOG_DIR/result.log"
WK_MANIFEST="$LOG_DIR/work.tsv"
WK_SUMMARY="$LOG_DIR/work.json"
WK_STOP_FILE="$LOG_DIR/work.stop"

FILEBENCH_PID=""
WORK_CREATE_PID=""
DELETE_PID=""
FSTRIM_PID=""
WATCH_PID=""
WK_TARGET_BYTES=0
WK_MIN_BYTES=0
FB_EXPECTED_PREALLOC_BYTES=0

BLKTRACE_PID=""
BLKTRACE_DIR="$LOG_DIR/blktrace_raw"
BLKTRACE_OUT="$LOG_DIR/blktrace_write_latency.csv"

mkdir -p "$LOG_DIR" "$WML_DIR"
: > "$META_LOG"
: > "$SETUP_LOG"
: > "$RUN_LOG"
: > "$WK_CREATE_LOG"
: > "$DEL_LOG"
: > "$TRIM_LOG"
: > "$CHECK_LOG"

log() {
  printf '[%s] %s\n' "$(date '+%F %T')" "$*" | tee -a "$META_LOG"
}

need_cmd() {
  local cmd="${1:-}"
  [[ -n "$cmd" ]] || { echo "need_cmd missing argument" >&2; exit 1; }
  command -v "$cmd" >/dev/null 2>&1 || { echo "missing command: $cmd" >&2; exit 1; }
}

require_root() {
  [[ ${EUID:-$(id -u)} -eq 0 ]] || { echo "run as root" >&2; exit 1; }
}

cleanup_bg() {
  local pid
  for pid in "$BLKTRACE_PID" "$FSTRIM_PID" "$DELETE_PID" "$WORK_CREATE_PID" "$WATCH_PID" "$FILEBENCH_PID"; do
    if [[ -n "$pid" ]] && kill -0 "$pid" 2>/dev/null; then
      kill "$pid" 2>/dev/null || true
      wait "$pid" 2>/dev/null || true
    fi
  done
}

trap cleanup_bg EXIT

count_files() {
  local dir="${1:-}"
  [[ -n "$dir" && -d "$dir" ]] || { echo 0; return; }
  find "$dir" -type f 2>/dev/null | wc -l
}

count_bytes() {
  local dir="${1:-}"
  [[ -n "$dir" && -d "$dir" ]] || { echo 0; return; }
  du -sb "$dir" 2>/dev/null | awk '{print $1+0}'
}

append_check() {
  printf '[%s] %s\n' "$(date '+%F %T')" "$*" | tee -a "$CHECK_LOG"
}

log_tree_state() {
  local tag="${1:-state}"
  append_check "$tag fb_files=$(count_files "$FB_DIR") fb_bytes=$(count_bytes "$FB_DIR") work_files=$(count_files "$WK_DIR") work_bytes=$(count_bytes "$WK_DIR")"
}

python_calc() {
  python3 - "$@" <<'PY'
import sys
kind = sys.argv[1]
if kind == 'fb_entries':
    logical_gib = float(sys.argv[2])
    mean_kib = int(sys.argv[3])
    set_count = int(sys.argv[4])
    logical_bytes = int(logical_gib * (1024**3))
    mean_bytes = mean_kib * 1024
    entries_total = logical_bytes / mean_bytes
    print(max(1, round(entries_total / set_count)))
elif kind == 'bytes_from_gib':
    gib = float(sys.argv[2])
    unit = int(sys.argv[3])
    raw = int(gib * (1024**3))
    print(raw // unit * unit)
elif kind == 'percent_bytes':
    total = int(sys.argv[2])
    pct = int(sys.argv[3])
    print((total * pct) // 100)
elif kind == 'smallest_size':
    sizes = sys.argv[2].split(',')
    vals=[]
    for s in sizes:
        s=s.strip().lower()
        if s.endswith('k'):
            vals.append(int(s[:-1])*1024)
        elif s.endswith('m'):
            vals.append(int(s[:-1])*(1024**2))
        elif s.endswith('g'):
            vals.append(int(s[:-1])*(1024**3))
        else:
            vals.append(int(s))
    print(min(vals))
elif kind == 'human':
    n = int(sys.argv[2])
    GiB = 1024**3
    MiB = 1024**2
    KiB = 1024
    if n >= GiB:
        print(f"{n/GiB:.2f}GiB")
    elif n >= MiB:
        print(f"{n/MiB:.2f}MiB")
    elif n >= KiB:
        print(f"{n/KiB:.2f}KiB")
    else:
        print(str(n))
elif kind == 'rate_bytes':
    gib_per_min = float(sys.argv[2])
    print(int(gib_per_min * (1024**3)))
elif kind == 'expected_prealloc':
    logical_gib = float(sys.argv[2])
    prealloc = int(sys.argv[3])
    logical = int(logical_gib * (1024**3))
    print((logical * prealloc) // 100)
elif kind == 'coverage_sec':
    bytes_v = int(sys.argv[2])
    rate_bytes = int(sys.argv[3])
    if rate_bytes <= 0:
        print(0)
    else:
        print((bytes_v * 60) // rate_bytes)
else:
    raise SystemExit(f'unknown calc kind: {kind}')
PY
}

smallest_wk_size() {
  python_calc smallest_size "$WK_SIZES"
}

runtime_mount_opts() {
  local m="${1:-$MODE}"
  local opts="noatime,nodiratime"
  case "$m" in
    nodiscard|fstrim) opts+=",nodiscard" ;;
    online_discard) opts+=",discard" ;;
    *) echo "bad mode: $m" >&2; return 1 ;;
  esac
  echo "$opts"
}

setup_mount_opts() {
  local opts
  opts=$(runtime_mount_opts "$MODE")
  [[ "$SETUP_NODELALLOC" == "1" ]] && opts+=",nodelalloc"
  echo "$opts"
}

run_nvme_read() {
  local stage="${1:-generic}"
  local logf="${2:-$SETUP_LOG}"
  log "nvme read ($stage) on $DEVICE"
  nvme read "$DEVICE" -c 77 -s 77 -z 4096 >> "$logf" 2>&1 || true
}

prepare_host() {
  log "disable ASLR"
  printf '0\n' | tee /proc/sys/kernel/randomize_va_space > /dev/null
}

running_read() {
  run_nvme_read "runtime detected" "$SETUP_LOG"
}

final_read() {
  run_nvme_read "final" "$SETUP_LOG"
  sync
}

check_discard_support() {
  local devbase path max=0
  devbase=$(basename "$(readlink -f "$DEVICE")")
  path="/sys/class/block/$devbase/queue/discard_max_bytes"
  [[ -r "$path" ]] && max=$(cat "$path")
  [[ "$max" != "0" ]] || { echo "discard unsupported: $DEVICE" >&2; exit 1; }
}

umount_if_needed() {
  if mountpoint -q "$MNT"; then
    log "umount $MNT"
    umount "$MNT"
  fi
}

mkfs_mount() {
  mkdir -p "$MNT"
  umount_if_needed
  if [[ "$DO_BLKDISCARD" == "1" ]]; then
    log "blkdiscard $DEVICE"
    blkdiscard -f "$DEVICE" >> "$SETUP_LOG" 2>&1 || true
  fi
  log "mkfs.ext4 $DEVICE"
  mkfs.ext4 -F -m 0 -E lazy_itable_init=0,lazy_journal_init=0 "$DEVICE" >> "$SETUP_LOG" 2>&1
  run_nvme_read "before mount" "$SETUP_LOG"
  local opts
  opts=$(setup_mount_opts)
  log "mount -t ext4 -o $opts $DEVICE $MNT"
  mount -t ext4 -o "$opts" "$DEVICE" "$MNT"
  mkdir -p "$FB_DIR" "$WK_DIR"
}

validate_paths() {
  [[ "$FB_DIR" != "$WK_DIR" ]] || { echo "FB_DIR and WK_DIR must differ" >&2; exit 1; }
  [[ "$FB_SET_COUNT" -ge 1 ]] || { echo "FB_SET_COUNT must be >= 1" >&2; exit 1; }
}

record_meta() {
  {
    echo "mode=$MODE"
    echo "exp_kind=$EXP_KIND"
    echo "device=$DEVICE"
    echo "mount=$MNT"
    echo "runtime_sec=$RUNTIME_SEC"
    echo "delete_rate_gib_per_min=$DELETE_RATE_GIB_PER_MIN"
    echo "fb_logical_gib=$FB_LOGICAL_GIB"
    echo "fb_expected_prealloc_bytes=$FB_EXPECTED_PREALLOC_BYTES"
    echo "fb_set_count=$FB_SET_COUNT"
    echo "fb_set_entries=$FB_SET_ENTRIES"
    echo "fb_prealloc=$FB_PREALLOC"
    echo "fb_meanfile_kib=$FB_MEANFILE_KIB"
    echo "fb_threads=$FB_THREADS"
    echo "wk_target_gib=$WK_TARGET_GIB"
    echo "wk_target_bytes=$WK_TARGET_BYTES"
    echo "wk_min_gib=$WK_MIN_GIB"
    echo "wk_min_bytes=$WK_MIN_BYTES"
    echo "wk_dirs=$WK_DIRS"
    echo "wk_sizes=$WK_SIZES"
    echo "wk_weights=$WK_WEIGHTS"
    echo "wk_mix_percent=$WK_MIX_PERCENT"
  } >> "$META_LOG"
}

gen_wml() {
  python3 "$BASE_DIR/mk_wml.py" \
    --out-dir "$WML_DIR" \
    --fb-dir "$FB_DIR" \
    --set-count "$FB_SET_COUNT" \
    --entries-per-set "$FB_SET_ENTRIES" \
    --prealloc "$FB_PREALLOC" \
    --dirwidth "$FB_DIRWIDTH" \
    --filesize-mode "$FB_FILESIZE_MODE" \
    --mean-file-kib "$FB_MEANFILE_KIB" \
    --runtime-sec "$RUNTIME_SEC" \
    --iosize "$FB_IOSIZE" \
    --append-size "$FB_APPEND" \
    --threads-total "$FB_THREADS"
}

make_all_work() {
  log "make all work"
  rm -f "$WK_STOP_FILE"
  python3 "$BASE_DIR/mk_work.py" \
    --base-dir "$WK_DIR" \
    --manifest "$WK_MANIFEST" \
    --summary "$WK_SUMMARY" \
    --dir-count "$WK_DIRS" \
    --seed "$WK_SEED" \
    --target-bytes "$WK_TARGET_BYTES" \
    --sizes "$WK_SIZES" \
    --weights "$WK_WEIGHTS" \
    --log "$WK_CREATE_LOG" \
    --progress-sec "$WK_PROGRESS_SEC"
}

wait_for_pid_exit() {
  local pid="${1:-}"
  local timeout="${2:-30}"
  local waited=0
  [[ -n "$pid" ]] || return 0
  while kill -0 "$pid" 2>/dev/null; do
    sleep 1
    waited=$((waited + 1))
    if (( waited >= timeout )); then
      return 1
    fi
  done
  return 0
}

stop_work_creator() {
  if [[ -n "$WORK_CREATE_PID" ]] && kill -0 "$WORK_CREATE_PID" 2>/dev/null; then
    log "stop work creator"
    : > "$WK_STOP_FILE"
    if ! wait_for_pid_exit "$WORK_CREATE_PID" 30; then
      kill -TERM "$WORK_CREATE_PID" 2>/dev/null || true
      if ! wait_for_pid_exit "$WORK_CREATE_PID" 10; then
        kill -KILL "$WORK_CREATE_PID" 2>/dev/null || true
        wait "$WORK_CREATE_PID" 2>/dev/null || true
      fi
    fi
  fi
  WORK_CREATE_PID=""
}

report_work_ready() {
  local work_bytes work_files coverage_sec rate_bytes
  work_bytes=$(count_bytes "$WK_DIR")
  work_files=$(count_files "$WK_DIR")
  rate_bytes=$(python_calc rate_bytes "$DELETE_RATE_GIB_PER_MIN")
  coverage_sec=$(python_calc coverage_sec "$work_bytes" "$rate_bytes")
  log "work ready files=$work_files bytes=$work_bytes ($(python_calc human "$work_bytes")) delete_coverage_sec=$coverage_sec"
  if (( work_bytes < WK_MIN_BYTES )); then
    log "warning: work bytes below minimum threshold ($work_bytes < $WK_MIN_BYTES)"
  fi
}

wait_for_running() {
  local logf="${1:-}"
  local pid="${2:-}"
  local timeout="${3:-180}"
  local waited=0
  local next_notice="$RUNNING_POLL_LOG_SEC"
  [[ -n "$logf" && -n "$pid" ]] || return 1
  while kill -0 "$pid" 2>/dev/null; do
    if grep -Fq 'Running...' "$logf" 2>/dev/null; then
      return 0
    fi
    sleep 1
    waited=$((waited + 1))
    if (( waited >= next_notice )); then
      log "waiting for filebench Running... (${waited}s elapsed)"
      next_notice=$((next_notice + RUNNING_POLL_LOG_SEC))
    fi
    if (( waited >= timeout )); then
      return 1
    fi
  done
  return 1
}

start_filebench() {
  log "start filebench (single invocation: prealloc+run)"
  : > "$RUN_LOG"
  stdbuf -oL -eL filebench -f "$WML_DIR/run.f" > "$RUN_LOG" 2>&1 &
  FILEBENCH_PID=$!
}

start_delete() {
  local watch_pid="${1:-}"
  [[ -n "$watch_pid" ]] || { echo "start_delete needs watch pid" >&2; exit 1; }
  local rate_bytes
  rate_bytes=$(python_calc rate_bytes "$DELETE_RATE_GIB_PER_MIN")
  log "start delete worker"
  python3 "$BASE_DIR/del_work.py" \
    --manifest "$WK_MANIFEST" \
    --base-dir "$WK_DIR" \
    --tick-sec "$DELETE_TICK_SEC" \
    --runtime-sec "$RUNTIME_SEC" \
    --rate-bytes-per-min "$rate_bytes" \
    --seed "$DEL_SEED" \
    --watch-pid "$watch_pid" \
    --log "$DEL_LOG" &
  DELETE_PID=$!
}

start_sleep_watch() {
  log "start work-only watch process"
  sleep "$RUNTIME_SEC" &
  WATCH_PID=$!
}

fstrim_loop() {
  local pid="${1:-}"
  : > "$TRIM_LOG"
  while kill -0 "$pid" 2>/dev/null; do
    sleep "$FSTRIM_INTERVAL_SEC"
    if ! kill -0 "$pid" 2>/dev/null; then
      break
    fi
    printf '[%s] fstrim -v %s\n' "$(date '+%F %T')" "$MNT" >> "$TRIM_LOG"
    fstrim -v "$MNT" >> "$TRIM_LOG" 2>&1 || true
  done
}

start_fstrim() {
  [[ "$MODE" == "fstrim" ]] || return 0
  local pid="${1:-}"
  [[ -n "$pid" ]] || return 0
  log "start fstrim worker"
  fstrim_loop "$pid" &
  FSTRIM_PID=$!
}

start_blktrace() {
  log "start blktrace on $DEVICE"
  mkdir -p "$BLKTRACE_DIR"
  blktrace -d "$DEVICE" -D "$BLKTRACE_DIR" &
  BLKTRACE_PID=$!
}

stop_blktrace() {
  if [[ -n "$BLKTRACE_PID" ]] && kill -0 "$BLKTRACE_PID" 2>/dev/null; then
    log "stop blktrace"
    kill "$BLKTRACE_PID" 2>/dev/null || true
    wait "$BLKTRACE_PID" 2>/dev/null || true
  fi
  BLKTRACE_PID=""
}

parse_blktrace_write_latency() {
  local devbase
  devbase=$(basename "$(readlink -f "$DEVICE")")
  log "parse blktrace for write latency"

  blkparse -i "$BLKTRACE_DIR/$devbase" \
    -f "%T.%9t %a %d %S %N\n" \
    -o "$LOG_DIR/blkparse_all.txt" \
    -d "$LOG_DIR/blkparse_merged.bin" -q 2>/dev/null || true

  python3 - "$LOG_DIR/blkparse_all.txt" "$BLKTRACE_OUT" <<'PYEOF'
import sys

infile, outfile = sys.argv[1], sys.argv[2]
issued = {}
latencies = []

with open(infile, 'r') as f:
    for line in f:
        parts = line.strip().split()
        if len(parts) < 5:
            continue
        ts_str, action, rwbs, sector, nbytes = parts[0], parts[1], parts[2], parts[3], parts[4]
        if 'W' not in rwbs:
            continue
        try:
            ts = float(ts_str)
            sector = int(sector)
            nbytes = int(nbytes)
        except ValueError:
            continue
        key = (sector, nbytes)
        if action == 'D':
            issued[key] = ts
        elif action == 'C' and key in issued:
            latency = ts - issued.pop(key)
            latencies.append((ts, sector, nbytes, latency))

with open(outfile, 'w') as f:
    f.write("timestamp_sec,sector,bytes,latency_sec\n")
    for ts, sec, nb, lat in latencies:
        f.write(f"{ts:.9f},{sec},{nb},{lat:.9f}\n")

print(f"Total write completions: {len(latencies)}")
if latencies:
    lats = [l[3] for l in latencies]
    print(f"Min: {min(lats)*1000:.3f} ms  Max: {max(lats)*1000:.3f} ms  Avg: {(sum(lats)/len(lats))*1000:.3f} ms")
PYEOF

  log "write latency CSV: $BLKTRACE_OUT"
}

write_result() {
  local verdict="${1:-FAIL}"
  shift || true
  {
    echo "result=$verdict"
    printf 'message=%s\n' "$*"
  } > "$RESULT_LOG"
}

main() {
  require_root
  need_cmd filebench
  need_cmd python3
  need_cmd nvme
  need_cmd mkfs.ext4
  need_cmd mount
  need_cmd umount
  need_cmd mountpoint
  need_cmd blkdiscard
  need_cmd sync
  need_cmd blktrace
  need_cmd blkparse

  [[ "$MODE" != "fstrim" ]] || need_cmd fstrim
  [[ "$MODE" == "nodiscard" ]] || check_discard_support

  validate_paths
  if [[ "$FB_SET_ENTRIES" == "auto" ]]; then
    FB_SET_ENTRIES=$(python_calc fb_entries "$FB_LOGICAL_GIB" "$FB_MEANFILE_KIB" "$FB_SET_COUNT")
  fi
  local unit
  unit=$(smallest_wk_size)
  WK_TARGET_BYTES=$(python_calc bytes_from_gib "$WK_TARGET_GIB" "$unit")
  WK_MIN_BYTES=$(python_calc bytes_from_gib "$WK_MIN_GIB" "$unit")
  FB_EXPECTED_PREALLOC_BYTES=$(python_calc expected_prealloc "$FB_LOGICAL_GIB" "$FB_PREALLOC")

  record_meta
  prepare_host
  mkfs_mount
  log_tree_state before_setup
  start_blktrace
  case "$EXP_KIND" in
    fb_only)
      # (생략) 기존과 동일
      gen_wml
      start_filebench
      if ! wait_for_running "$RUN_LOG" "$FILEBENCH_PID" "$WAIT_RUNNING_TIMEOUT_SEC"; then
        tail -n 120 "$RUN_LOG" >&2 || true
        write_result FAIL "filebench did not reach Running state"
        exit 1
      fi
      log "runtime detected"
      running_read
      wait "$FILEBENCH_PID"
      rc=$?
      log "filebench exit rc=$rc"
      final_read
      log_tree_state after_run
      if [[ $rc -eq 0 ]]; then
        write_result PASS "fb_only completed"
      else
        write_result FAIL "fb_only rc=$rc"
        exit $rc
      fi
      ;;
    work_only)
      # (생략) 기존과 동일
      make_all_work
      report_work_ready
      log_tree_state after_work_create
      start_sleep_watch
      start_delete "$WATCH_PID"
      [[ -z "$DELETE_PID" ]] || wait "$DELETE_PID" || true
      [[ -z "$WATCH_PID" ]] || wait "$WATCH_PID" || true
      log_tree_state after_run
      final_read
      local before after
      before=$(grep 'after_work_create ' "$CHECK_LOG" | tail -n1 | sed -E 's/.*work_files=([0-9]+).*/\1/')
      after=$(grep 'after_run ' "$CHECK_LOG" | tail -n1 | sed -E 's/.*work_files=([0-9]+).*/\1/')
      if [[ -n "$before" && -n "$after" && "$after" -lt "$before" ]]; then
        write_result PASS "work_only deleted files"
      else
        write_result FAIL "work_only did not reduce work files"
        exit 1
      fi
      ;;
    full)
      # 새로 추가된 로직: 격리할 워크로드와 혼합할 워크로드의 바이트 계산
      WK_MIXED_BYTES=$(python_calc percent_bytes "$WK_TARGET_BYTES" "$WK_MIX_PERCENT")
      WK_ISOLATED_BYTES=$(( WK_TARGET_BYTES - WK_MIXED_BYTES ))

      if (( WK_ISOLATED_BYTES > 0 )); then
        log "Phase 1: Creating isolated work files ($WK_ISOLATED_BYTES bytes) before filebench starts..."
        rm -f "$WK_STOP_FILE"
        python3 "$BASE_DIR/mk_work.py" \
          --base-dir "$WK_DIR" \
          --manifest "$LOG_DIR/work_iso.tsv" \
          --summary "$LOG_DIR/work_iso.json" \
          --dir-count "$WK_DIRS" \
          --seed "${WK_SEED}" \
          --target-bytes "$WK_ISOLATED_BYTES" \
          --sizes "$WK_SIZES" \
          --weights "$WK_WEIGHTS" \
          --log "$LOG_DIR/work_create_iso.log" \
          --progress-sec "$WK_PROGRESS_SEC"
        sync
      fi

      gen_wml
      start_filebench

      if (( WK_MIXED_BYTES > 0 )); then
        log "Phase 2: Creating mixed work files ($WK_MIXED_BYTES bytes) concurrently with filebench..."
        rm -f "$WK_STOP_FILE"
        python3 "$BASE_DIR/mk_work.py" \
          --base-dir "$WK_DIR" \
          --manifest "$LOG_DIR/work_mix.tsv" \
          --summary "$LOG_DIR/work_mix.json" \
          --dir-count "$WK_DIRS" \
	  --seed "$((WK_SEED + 1))" \
          --target-bytes "$WK_MIXED_BYTES" \
          --sizes "$WK_SIZES" \
          --weights "$WK_WEIGHTS" \
          --stop-file "$WK_STOP_FILE" \
          --log "$LOG_DIR/work_create_mix.log" \
          --progress-sec "$WK_PROGRESS_SEC" &
        WORK_CREATE_PID=$!
      fi

      if ! wait_for_running "$RUN_LOG" "$FILEBENCH_PID" "$WAIT_RUNNING_TIMEOUT_SEC"; then
        stop_work_creator
        tail -n 120 "$RUN_LOG" >&2 || true
        write_result FAIL "filebench did not reach Running state"
        exit 1
      fi

      log "runtime detected; stop work creation"
      stop_work_creator

      # 두 Phase의 Manifest 병합 (삭제 스크립트용)
      echo -e "#path\tsize_bytes\tchunk_id" > "$WK_MANIFEST"
      [[ -f "$LOG_DIR/work_iso.tsv" ]] && grep -v '^#' "$LOG_DIR/work_iso.tsv" >> "$WK_MANIFEST" || true
      [[ -f "$LOG_DIR/work_mix.tsv" ]] && grep -v '^#' "$LOG_DIR/work_mix.tsv" >> "$WK_MANIFEST" || true

      report_work_ready
      log_tree_state after_work_create
      running_read
      #start_blktrace
      start_delete "$FILEBENCH_PID"
      start_fstrim "$FILEBENCH_PID"
      wait "$FILEBENCH_PID"
      rc=$?
      log "filebench exit rc=$rc"
      [[ -z "$DELETE_PID" ]] || wait "$DELETE_PID" || true
      [[ -z "$FSTRIM_PID" ]] || wait "$FSTRIM_PID" || true
      log_tree_state after_run
      stop_blktrace
      final_read
      parse_blktrace_write_latency
      local before after
      before=$(grep 'after_work_create ' "$CHECK_LOG" | tail -n1 | sed -E 's/.*work_files=([0-9]+).*/\1/')
      after=$(grep 'after_run ' "$CHECK_LOG" | tail -n1 | sed -E 's/.*work_files=([0-9]+).*/\1/')
      if [[ $rc -eq 0 && -n "$before" && -n "$after" && "$after" -lt "$before" ]]; then
        write_result PASS "full completed with concurrent work-create then delete"
      elif [[ $rc -eq 0 ]]; then
        write_result PASS "full completed but work file count unchanged"
      else
        write_result FAIL "full rc=$rc"
        exit $rc
      fi
      ;;
    *)
      echo "bad exp kind: $EXP_KIND" >&2
      exit 1
      ;;
  esac

  log "done: $LOG_DIR"
}

main "$@"
