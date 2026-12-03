#!/usr/bin/env python3
"""Feed a growing yt-dlp download to mpv without copying audio through Emacs.

Emacs owns all three processes independently.  This helper launches no children;
its only output is the FIFO.  The downloader owns audio.part and atomically renames
it to audio at completion.  A separate session status file distinguishes temporary
EOF from real EOF, including when a partial download is being resumed.
"""

import argparse
import json
import os
from pathlib import Path
import sys
import time


def relay(directory: Path, fifo: Path, status_file: Path) -> None:
    source = None
    try:
        with fifo.open("wb", buffering=0) as output:
            while True:
                try:
                    status = json.loads(status_file.read_text())
                except FileNotFoundError:
                    return  # The owning session was cleaned up.
                if status not in ("running", "complete"):
                    raise RuntimeError("download failed")
                if source is None:
                    for candidate in (directory / "audio.part", directory / "audio"):
                        try:
                            source = candidate.open("rb", buffering=0)
                            break
                        except FileNotFoundError:
                            continue
                if source is not None:
                    # Reject an in-place restart rather than output corrupt audio.
                    if os.fstat(source.fileno()).st_size < source.tell():
                        raise RuntimeError("download was truncated while streaming")
                    data = source.read(64 * 1024)
                    if data:
                        remaining = memoryview(data)
                        while remaining:
                            remaining = remaining[output.write(remaining):]
                        continue
                if status == "complete":
                    if source is None:
                        raise RuntimeError("completed download has no audio file")
                    return
                time.sleep(0.05)
    finally:
        if source is not None:
            source.close()


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("directory", type=Path)
    parser.add_argument("fifo", type=Path)
    parser.add_argument("status", type=Path)
    args = parser.parse_args()
    try:
        relay(args.directory, args.fifo, args.status)
    except BrokenPipeError:
        return 0  # Player was replaced or closed.
    except (OSError, RuntimeError) as error:
        print(f"Vinyl stream: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
