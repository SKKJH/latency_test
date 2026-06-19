#!/usr/bin/env python3
import argparse
from pathlib import Path


def split_threads(total: int, parts: int) -> list[int]:
    base = total // parts
    extra = total % parts
    return [base + (1 if i < extra else 0) for i in range(parts)]


def size_expr(mode: str, mean_kib: int) -> str:
    if mode == "fixed":
        return f"{mean_kib}k"
    if mode == "gamma":
        mean_bytes = mean_kib * 1024
        return f"cvar(type=cvar-gamma,parameters=mean:{mean_bytes};gamma:1.5)"
    raise ValueError(mode)


def proc_block(sid: int, threads: int) -> str:
    return f'''define process name=fileserverproc{sid},instances=1
{{
  thread name=fileserverthread{sid},memsize=10m,instances={threads}
  {{
    flowop createfile      name=createfile{sid},filesetname=bigfileset{sid},fd=1
    flowop writewholefile  name=wrtfile{sid},srcfd=1,fd=1,iosize=$iosize
    flowop closefile       name=closefile1_{sid},fd=1

    flowop openfile        name=openfile1_{sid},filesetname=bigfileset{sid},fd=1
    flowop appendfilerand  name=appendfilerand{sid},iosize=$meanappendsize,fd=1
    flowop closefile       name=closefile2_{sid},fd=1

    flowop openfile        name=openfile2_{sid},filesetname=bigfileset{sid},fd=1
    flowop readwholefile   name=readfile{sid},fd=1,iosize=$iosize
    flowop closefile       name=closefile3_{sid},fd=1

    flowop deletefile      name=deletefile{sid},filesetname=bigfileset{sid}
    flowop statfile        name=statfile{sid},filesetname=bigfileset{sid}
  }}
}}'''


def write_run(
    path: Path,
    set_count: int,
    fb_dir: Path,
    entries: int,
    prealloc: int,
    dirwidth: int,
    mode: str,
    mean_kib: int,
    runtime_sec: int,
    iosize: str,
    append_size: str,
    threads_total: int,
) -> None:
    fsize = size_expr(mode, mean_kib)
    threads = split_threads(threads_total, set_count)
    lines = [
        f"set $filesize={fsize}",
        f"set $iosize={iosize}",
        f"set $meanappendsize={append_size}",
        f"set $runtime={runtime_sec}",
    ]
    for sid in range(set_count):
        p = fb_dir / f"set{sid:02d}"
        lines.append(
            f"define fileset name=bigfileset{sid},path={p},size=$filesize,entries={entries},dirwidth={dirwidth},prealloc={prealloc}"
        )
    for sid, thr in enumerate(threads):
        if thr > 0:
            lines.append(proc_block(sid, thr))
    lines += ['echo "Custom multi-fileset fileserver personality loaded\\n"', 'run $runtime']
    path.write_text("\n".join(lines) + "\n", encoding="utf-8")


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("--out-dir", required=True)
    ap.add_argument("--fb-dir", required=True)
    ap.add_argument("--set-count", type=int, default=1)
    ap.add_argument("--entries-per-set", type=int, default=114688)
    ap.add_argument("--prealloc", type=int, default=80)
    ap.add_argument("--dirwidth", type=int, default=20)
    ap.add_argument("--filesize-mode", choices=["fixed", "gamma"], default="fixed")
    ap.add_argument("--mean-file-kib", type=int, default=128)
    ap.add_argument("--runtime-sec", type=int, default=900)
    ap.add_argument("--iosize", default="1m")
    ap.add_argument("--append-size", default="16k")
    ap.add_argument("--threads-total", type=int, default=50)
    args = ap.parse_args()

    out_dir = Path(args.out_dir)
    fb_dir = Path(args.fb_dir)
    out_dir.mkdir(parents=True, exist_ok=True)
    write_run(
        out_dir / "run.f",
        args.set_count,
        fb_dir,
        args.entries_per_set,
        args.prealloc,
        args.dirwidth,
        args.filesize_mode,
        args.mean_file_kib,
        args.runtime_sec,
        args.iosize,
        args.append_size,
        args.threads_total,
    )


if __name__ == "__main__":
    main()

