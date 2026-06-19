#!/usr/bin/env python3
import argparse
import json
import os
import random
import signal
import time
from pathlib import Path
from typing import TextIO

MiB = 1024 * 1024
GiB = 1024 * 1024 * 1024
STOP_REQUESTED = False


def on_signal(signum, frame):
    global STOP_REQUESTED
    STOP_REQUESTED = True


signal.signal(signal.SIGTERM, on_signal)
signal.signal(signal.SIGINT, on_signal)


def parse_size(text: str) -> int:
    s = text.strip().lower()
    if s.endswith("k"):
        return int(s[:-1]) * 1024
    if s.endswith("m"):
        return int(s[:-1]) * MiB
    if s.endswith("g"):
        return int(s[:-1]) * GiB
    return int(s)


def human_size(n: int) -> str:
    if n >= GiB:
        return f"{n / GiB:.2f}GiB"
    if n >= MiB:
        return f"{n / MiB:.2f}MiB"
    if n >= 1024:
        return f"{n / 1024:.2f}KiB"
    return str(n)


def choose_sizes(target: int, sizes: list[int], weights: list[int], rng: random.Random) -> list[int]:
    smallest = min(sizes)
    remain = target // smallest * smallest
    picked: list[int] = []
    while remain > 0:
        cand = [(s, w) for s, w in zip(sizes, weights) if s <= remain]
        cs = [s for s, _ in cand]
        cw = [w for _, w in cand]
        one = rng.choices(cs, weights=cw, k=1)[0]
        picked.append(one)
        remain -= one
    rng.shuffle(picked)
    return picked


def ensure_dirs(base_dir: Path, dir_count: int) -> None:
    for i in range(dir_count):
        (base_dir / f"d{i:02d}").mkdir(parents=True, exist_ok=True)


def remove_stale_parts(base_dir: Path) -> None:
    for p in base_dir.rglob("*.part"):
        try:
            p.unlink()
        except FileNotFoundError:
            pass


def write_summary(path: Path, *, files: int, bytes_written: int, target_bytes: int, stop_reason: str, complete: bool) -> None:
    data = {
        "files": files,
        "bytes": bytes_written,
        "human": human_size(bytes_written),
        "target_bytes": target_bytes,
        "target_human": human_size(target_bytes),
        "complete": complete,
        "stop_reason": stop_reason,
        "updated_at": int(time.time()),
    }
    tmp = path.with_suffix(path.suffix + ".tmp")
    tmp.write_text(json.dumps(data, indent=2) + "\n", encoding="utf-8")
    tmp.replace(path)


def should_stop(stop_file: Path | None) -> bool:
    return STOP_REQUESTED or (stop_file is not None and stop_file.exists())


def write_file(path: Path, size_bytes: int, block_size: int = MiB) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    buf = b"\0" * min(block_size, size_bytes)
    with open(path, "wb", buffering=block_size) as f:
        remain = size_bytes
        while remain > 0:
            n = min(remain, len(buf))
            f.write(buf[:n])
            remain -= n


def log_line(logf: TextIO | None, msg: str) -> None:
    if logf is not None:
        logf.write(msg + "\n")
        logf.flush()


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("--base-dir", required=True)
    ap.add_argument("--manifest", required=True)
    ap.add_argument("--summary", required=True)
    ap.add_argument("--dir-count", type=int, default=16)
    ap.add_argument("--seed", type=int, default=20260326)
    ap.add_argument("--target-bytes", type=int, required=True)
    ap.add_argument("--sizes", default="128k,512k,1m")
    ap.add_argument("--weights", default="6,3,1")
    ap.add_argument("--stop-file")
    ap.add_argument("--log")
    ap.add_argument("--progress-sec", type=int, default=5)
    # compatibility only
    ap.add_argument("--chunk-id", type=int, default=-1)
    ap.add_argument("--chunks", type=int, default=1)
    args = ap.parse_args()

    base_dir = Path(args.base_dir)
    manifest = Path(args.manifest)
    summary = Path(args.summary)
    stop_file = Path(args.stop_file) if args.stop_file else None
    sizes = [parse_size(x) for x in args.sizes.split(",") if x.strip()]
    weights = [int(x.strip()) for x in args.weights.split(",") if x.strip()]
    if len(sizes) != len(weights):
        raise SystemExit("sizes and weights length mismatch")

    rng = random.Random(args.seed)
    ensure_dirs(base_dir, args.dir_count)
    remove_stale_parts(base_dir)
    if stop_file is not None and stop_file.exists():
        stop_file.unlink()

    file_sizes = choose_sizes(args.target_bytes, sizes, weights, rng)
    logf = open(args.log, "w", encoding="utf-8") if args.log else None
    files_written = 0
    bytes_written = 0
    stop_reason = "target_reached"
    next_progress = time.monotonic() + args.progress_sec

    with open(manifest, "w", encoding="utf-8") as mf:
        mf.write("#path\tsize_bytes\tchunk_id\n")
        mf.flush()
        for idx, size_b in enumerate(file_sizes):
            if should_stop(stop_file):
                stop_reason = "stop_requested"
                break
            d = rng.randrange(args.dir_count)
            token = rng.getrandbits(32)
            name = f"w_sz{size_b}_i{idx:06d}_{token:08x}.bin"
            final_path = base_dir / f"d{d:02d}" / name
            tmp_path = final_path.with_suffix(final_path.suffix + ".part")
            try:
                write_file(tmp_path, size_b)
                tmp_path.replace(final_path)
            except BaseException:
                try:
                    tmp_path.unlink()
                except FileNotFoundError:
                    pass
                raise
            mf.write(f"{final_path}\t{size_b}\t0\n")
            mf.flush()
            files_written += 1
            bytes_written += size_b
            now = time.monotonic()
            if now >= next_progress:
                write_summary(
                    summary,
                    files=files_written,
                    bytes_written=bytes_written,
                    target_bytes=args.target_bytes,
                    stop_reason="running",
                    complete=False,
                )
                log_line(
                    logf,
                    f"progress files={files_written} bytes={bytes_written} human={human_size(bytes_written)} target={human_size(args.target_bytes)}",
                )
                next_progress = now + args.progress_sec

    complete = bytes_written >= args.target_bytes
    write_summary(
        summary,
        files=files_written,
        bytes_written=bytes_written,
        target_bytes=args.target_bytes,
        stop_reason=stop_reason,
        complete=complete,
    )
    log_line(
        logf,
        f"done files={files_written} bytes={bytes_written} human={human_size(bytes_written)} stop_reason={stop_reason} complete={complete}",
    )
    if logf is not None:
        logf.close()


if __name__ == "__main__":
    main()

