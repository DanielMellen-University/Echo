#!/usr/bin/env python3
"""Regenerate docs/demo.png from a real Echo run.

Build Echo first (`zig build`), then run:

    python3 docs/make-demo.py

The script records the default demo trace and a copy with one scheduler
decision flipped at tick 6, compares the two, and renders the captured
terminal text to a PNG. The words in the image are the program's own
output, captured in a temporary directory; nothing is typed by hand.
Requires Pillow (`pip install pillow`) and a monospace font.
"""

import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
ECHO = ROOT / "zig-out" / "bin" / ("echo.exe" if sys.platform == "win32" else "echo")
OUT = ROOT / "docs" / "demo.png"

COMMANDS = [
    ["record", "--out", "clean.echo"],
    ["record", "--out", "diverged.echo", "--reverse-tie-at", "6"],
    ["compare", "clean.echo", "diverged.echo"],
]


def capture() -> list[tuple[bool, str]]:
    """Run the demo commands and return (is_prompt, line) pairs."""
    if not ECHO.exists():
        raise SystemExit(f"{ECHO} not found; run `zig build` first")
    lines: list[tuple[bool, str]] = []
    with tempfile.TemporaryDirectory() as tmp:
        for args in COMMANDS:
            lines.append((True, "$ ./zig-out/bin/echo " + " ".join(args)))
            proc = subprocess.run(
                [str(ECHO), *args], cwd=tmp, capture_output=True, text=True
            )
            for line in proc.stdout.splitlines():
                lines.append((False, line))
            if proc.returncode not in (0, 1):  # 1 is the expected mismatch
                raise SystemExit(f"echo {' '.join(args)} exited {proc.returncode}")
    return lines


def font(size: int):
    from PIL import ImageFont

    for candidate in (
        "/usr/share/fonts/truetype/dejavu/DejaVuSansMono.ttf",
        "/usr/share/fonts/truetype/liberation/LiberationMono-Regular.ttf",
        "DejaVuSansMono.ttf",
        "Consolas.ttf",
    ):
        try:
            return ImageFont.truetype(candidate, size)
        except OSError:
            continue
    raise SystemExit("no monospace font found; install DejaVu Sans Mono")


def render(lines: list[tuple[bool, str]]) -> None:
    from PIL import Image, ImageDraw

    size, pad, leading = 15, 22, 21
    fnt = font(size)
    probe = ImageDraw.Draw(Image.new("RGB", (1, 1)))
    width = max(probe.textlength(text, font=fnt) for _, text in lines)
    img = Image.new(
        "RGB", (int(width) + 2 * pad, leading * len(lines) + 2 * pad), (13, 17, 23)
    )
    draw = ImageDraw.Draw(img)
    for i, (is_prompt, text) in enumerate(lines):
        color = (121, 192, 255) if is_prompt else (230, 237, 243)
        if text.startswith(("result: mismatch", "first_mismatch_tick:")):
            color = (255, 166, 87)
        draw.text((pad, pad + i * leading), text, font=fnt, fill=color)
    img.save(OUT)
    print(f"wrote {OUT} ({img.width}x{img.height})")


if __name__ == "__main__":
    render(capture())
