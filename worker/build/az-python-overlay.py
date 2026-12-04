"""Raise Python packages in the Azure CLI's private interpreter to hash-pinned floors.

Usage: /opt/az/bin/python3 az-python-overlay.py <requirements-file>

The requirements file holds exact pins (``name==version``) each followed by
one or more ``--hash=sha256:...`` options; backslash continuations are joined.
For every pin, the installed version is read with importlib.metadata:

* not installed          -> skipped (the CLI stopped shipping it)
* installed >= the pin   -> skipped (never a downgrade; a newer CLI wins)
* installed <  the pin   -> installed from PyPI with pip --require-hashes

Afterwards ``pip check`` must pass and every pinned package that is installed
must be at or above its pin, or the script exits non-zero and fails the build.
"""

import importlib
import importlib.metadata as metadata
import os
import subprocess
import sys
import tempfile

try:
    from packaging.version import Version
except ImportError:  # pragma: no cover - the CLI ships packaging, pip always vendors it
    from pip._vendor.packaging.version import Version

PREFIX = "az-python-overlay:"


def fail(message):
    print(f"{PREFIX} FATAL: {message}", file=sys.stderr)
    sys.exit(1)


def read_pins(path):
    logical, pending = [], ""
    with open(path, encoding="utf-8") as handle:
        for raw in handle:
            line = raw.strip()
            if not pending and (not line or line.startswith("#")):
                continue
            if line.endswith("\\"):
                pending += line[:-1].strip() + " "
                continue
            logical.append(pending + line)
            pending = ""
    if pending:
        fail(f"{path}: the last requirement ends in a continuation backslash")

    pins = []
    for requirement in logical:
        spec = requirement.split()[0]
        name, sep, version = spec.partition("==")
        if not sep or not name or not version:
            fail(f"{spec!r} is not an exact name==version pin")
        if "--hash=sha256:" not in requirement:
            fail(f"{name}: no --hash=sha256: option; every pin must be hash-locked")
        pins.append((name, Version(version), requirement))
    if not pins:
        fail(f"{path}: no requirements found")
    return pins


def installed_version(name):
    try:
        return Version(metadata.version(name))
    except metadata.PackageNotFoundError:
        return None


def pip(*args):
    command = [sys.executable, "-m", "pip", *args, "--disable-pip-version-check"]
    print(f"{PREFIX} running: {' '.join(command)}", flush=True)
    result = subprocess.run(command, check=False)
    if result.returncode != 0:
        fail(f"pip {args[0]} exited {result.returncode}")


def main(argv):
    if len(argv) != 2:
        print(f"usage: {argv[0]} <requirements-file>", file=sys.stderr)
        return 64

    pins = read_pins(argv[1])
    needed = []
    for name, floor, requirement in pins:
        have = installed_version(name)
        if have is None:
            print(f"{PREFIX} {name} is not installed; skipping", flush=True)
        elif have >= floor:
            print(f"{PREFIX} {name} {have} already >= {floor}; leaving it", flush=True)
        else:
            print(f"{PREFIX} {name} {have} -> {floor}", flush=True)
            needed.append(requirement)

    if needed:
        with tempfile.NamedTemporaryFile("w", suffix=".txt", delete=False, encoding="utf-8") as handle:
            handle.write("\n".join(needed) + "\n")
            filtered = handle.name
        try:
            pip(
                "install",
                "--no-deps",
                "--require-hashes",
                "--only-binary",
                ":all:",
                "--no-cache-dir",
                "--root-user-action=ignore",
                "-r",
                filtered,
            )
        finally:
            os.unlink(filtered)

    pip("check")

    importlib.invalidate_caches()
    short = [
        f"{name} {have} < {floor}"
        for name, floor, _ in pins
        if (have := installed_version(name)) is not None and have < floor
    ]
    if short:
        fail("still below the pinned floor after install: " + ", ".join(short))
    print(f"{PREFIX} ok", flush=True)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
