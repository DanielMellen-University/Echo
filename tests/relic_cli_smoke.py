"""Exercise the built Echo CLI against the explicitly supplied pinned Relic."""

import argparse
from pathlib import Path
import subprocess
import sys
import tempfile


def invoke(echo, cwd, *args, expected=0, message=None):
    result = subprocess.run(
        [echo, *args], cwd=cwd, capture_output=True, timeout=25, check=False
    )
    assert result.returncode == expected, (
        args, result.returncode, result.stdout, result.stderr
    )
    if message:
        assert message in result.stdout + result.stderr, (
            args, result.stdout, result.stderr
        )
    return result


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("echo", type=Path)
    parser.add_argument("relic", type=Path)
    opts = parser.parse_args()
    echo, relic = (str(p.resolve(strict=True)) for p in (opts.echo, opts.relic))

    with tempfile.TemporaryDirectory(prefix="echo relic ") as tmp:
        cwd = Path(tmp)
        (cwd / "app.relic").write_bytes(
            b'use std/os\nlet words = os.args()\n'
            b'print(words[0], words[1], len(words[2]))\n'
            b'print(os.read_line())\nprint(os.read_line())\n'
            b'os.exit(7)\n'
        )
        (cwd / "other.relic").write_bytes(b'print("different source")\n')
        (cwd / "input.txt").write_bytes(b"alpha\r\nbeta\n")
        (cwd / "other.txt").write_bytes(b"alpha\n")
        command = ("--relic", relic, "--program", "app.relic", "--stdin", "input.txt")
        args = ("--", "--literal", "two words", "")
        for major in ("1", "2"):
            invoke(echo, cwd, "record", "--out", f"capture-{major}.echo", "--format",
                   major, "--transcript", f"trace-{major}.txt", "--demo", "relic",
                   *command, *args, message=b"program_exit: 7")
            result = invoke(echo, cwd, "replay", f"capture-{major}.echo",
                            "--transcript", "-", *command, *args)
            streamed = invoke(echo, cwd, "replay", f"capture-{major}.echo",
                              "--stream", "--transcript", "-", *command, *args)
            assert streamed.stdout == result.stdout, (streamed.stdout, result.stdout)
            assert streamed.stderr == result.stderr, (streamed.stderr, result.stderr)
            # The canonical transcript hex encodes the observation bytes.
            expected_output = b"--literal two words 0\nalpha\nbeta\n"
            assert expected_output.hex().encode() in result.stdout, result.stdout
            assert result.stdout.replace(b"\r\n", b"\n") == (
                cwd / f"trace-{major}.txt"
            ).read_bytes()
            invoke(echo, cwd, "inspect", f"capture-{major}.echo")
        invoke(echo, cwd, "compare", "capture-1.echo", "capture-2.echo",
               message=b"result: match")

        # Source and invocation mismatches must be rejected before even probing
        # the missing executable. Trace payloads are never adopted as argv/stdin.
        missing = str(cwd / "missing.exe")
        invoke(echo, cwd, "replay", "capture-1.echo", "--relic", missing,
               "--program", "other.relic", "--stdin", "input.txt", *args,
               expected=1, message=b"source does not match")
        invoke(echo, cwd, "replay", "capture-1.echo", "--relic", missing,
               "--program", "app.relic", "--stdin", "other.txt", *args,
               expected=1, message=b"stdin do not match")
        invoke(echo, cwd, "replay", "capture-1.echo", *command,
               "--", "--literal", "two words", "different",
               expected=1, message=b"arguments or stdin do not match")
        invoke(echo, cwd, "replay", "capture-1.echo", expected=2,
               message=b"provide --relic")
        invoke(echo, cwd, "replay", "capture-1.echo", "--stream", "--relic", missing,
               "--program", "other.relic", "--stdin", "input.txt", *args,
               expected=1, message=b"source does not match")
        invoke(echo, cwd, "replay", "capture-2.echo", "--stream", "--relic", missing,
               "--program", "app.relic", "--stdin", "other.txt", *args,
               expected=1, message=b"stdin do not match")
        invoke(echo, cwd, "record", "--out", "missing.echo", "--demo", "relic",
               "--relic", missing, "--program", "app.relic",
               expected=5, message=b"cannot run the Relic executable")
        invoke(echo, cwd, "record", "--out", "wrong.echo", "--demo", "relic",
               "--relic", sys.executable, "--program", "app.relic",
               expected=5, message=b"wrong Relic version")
        assert not (cwd / "missing.echo").exists()
        assert not (cwd / "wrong.echo").exists()
        assert not any(cwd.glob(".echo-relic-*"))

        invoke(echo, cwd, "record", "--out", "app.relic", "--demo", "relic",
               *command, *args, expected=2, message=b"aliases a Relic input file")

    print("Relic record/replay/compare smoke checks passed")


if __name__ == "__main__":
    main()
