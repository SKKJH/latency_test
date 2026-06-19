#!/usr/bin/env python3
import argparse
import os
import random
import time
from pathlib import Path

GiB = 1024 * 1024 * 1024


def load_manifest(path: Path) -> list[tuple[str, int, int]]:
    rows: list[tuple[str, int, int]] = []
    if not path.exists():
        return rows
    with open(path, "r", encoding="utf-8") as f:
        for line in f:
            line = line.rstrip("\n")
            if not line or line.startswith("#"):
                continue
            parts = line.split("\t")
            if len(parts) < 2:
                continue
            p = parts[0]
            size_s = parts[1]
            chunk_s = parts[2] if len(parts) >= 3 else "0"
            rows.append((p, int(size_s), int(chunk_s)))
    return rows


def pid_alive(pid: int) -> bool:
    try:
        os.kill(pid, 0)
        return True
    except OSError:
        return False


def pop_random(pool: list[tuple[str, int, int]], rng: random.Random) -> tuple[str, int, int]:
    i = rng.randrange(len(pool))
    pool[i], pool[-1] = pool[-1], pool[i]
    return pool.pop()


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("--manifest", required=True)
    ap.add_argument("--tick-sec", type=int, default=1)
    ap.add_argument("--runtime-sec", type=int, default=900)
    ap.add_argument("--rate-bytes-per-min", type=int, default=GiB)
    ap.add_argument("--seed", type=int, default=20260327)
    ap.add_argument("--watch-pid", type=int)
    ap.add_argument("--filebench-pid", type=int)
    ap.add_argument("--base-dir")
    ap.add_argument("--log", required=True)
    args = ap.parse_args()

    watch_pid = args.watch_pid if args.watch_pid is not None else args.filebench_pid
    if watch_pid is None:
        raise SystemExit("need --watch-pid or --filebench-pid")

    pool = load_manifest(Path(args.manifest))
    if args.base_dir:
        base = Path(args.base_dir).resolve()
        filtered = []
        for p, size_b, chunk_id in pool:
            try:
                rp = Path(p).resolve()
                rp.relative_to(base)
                filtered.append((str(rp), size_b, chunk_id))
            except Exception:
                continue
        pool = filtered

    total_bytes = sum(size for _, size, _ in pool)
    rng = random.Random(args.seed)
    deleted_files = 0
    deleted_bytes = 0
    start = time.monotonic()
    ticks = max(1, (args.runtime_sec + args.tick_sec - 1) // args.tick_sec)

    with open(args.log, "w", encoding="utf-8") as log:
        log.write(
            f"start total_files={len(pool)} total_bytes={total_bytes} runtime_sec={args.runtime_sec} "
            f"rate_bytes_per_min={args.rate_bytes_per_min} base_dir={args.base_dir or ''}\n"
        )
        log.flush()
        for tick in range(1, ticks + 1):
            target_time = start + tick * args.tick_sec
            while True:
                now = time.monotonic()
                if now >= target_time:
                    break
                if not pid_alive(watch_pid):
                    log.write(
                        f"watch_exit tick={tick} deleted_files={deleted_files} deleted_bytes={deleted_bytes}\n"
                    )
                    return
                time.sleep(min(0.2, target_time - now))

            if not pid_alive(watch_pid):
                log.write(
                    f"watch_exit tick={tick} deleted_files={deleted_files} deleted_bytes={deleted_bytes}\n"
                )
                return

            elapsed = min(args.runtime_sec, tick * args.tick_sec)
            target_bytes = min(total_bytes, (elapsed * args.rate_bytes_per_min) // 60)
            tick_files = 0
            tick_bytes = 0
            while pool and deleted_bytes < target_bytes:
                p, size_b, _ = pop_random(pool, rng)
                try:
                    Path(p).unlink()
                    deleted_files += 1
                    deleted_bytes += size_b
                    tick_files += 1
                    tick_bytes += size_b
                except (FileNotFoundError, IsADirectoryError):
                    pass
            log.write(
                f"tick={tick} target={target_bytes} deleted_tick_files={tick_files} deleted_tick_bytes={tick_bytes} "
                f"deleted_total_files={deleted_files} deleted_total_bytes={deleted_bytes} remain_files={len(pool)}\n"
            )
            log.flush()
        log.write(f"done deleted_files={deleted_files} deleted_bytes={deleted_bytes}\n")


if __name__ == "__main__":
    main()

