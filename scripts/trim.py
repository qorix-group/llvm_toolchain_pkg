#!/usr/bin/env python3
# Copyright (c) 2026 Qorix GmbH. All rights reserved.
#
# This file is proprietary and confidential. Unauthorized copying,
# modification, distribution, or use of this file, via any medium,
# is strictly prohibited without the prior written permission of
# Qorix GmbH.
"""Builds a trimmed LLVM archive from an upstream release, as one recipe in versions/ describes it.

The archive holds the files the recipe keeps, the targets of their symlinks, the shared libraries the kept
binaries load from the distribution's lib/, LLVM's license and a MANIFEST.json.
It is packed with fixed ownership, timestamps and file order, so one recipe always gives the same uncompressed tar.

Usage: trim.py versions/19.1.1.toml --out out [--upstream-file LLVM-19.1.1-Linux-X64.tar.xz]
"""

import argparse
import glob
import hashlib
import json
import os
import shutil
import subprocess
import sys
import tempfile
import tomllib
import urllib.request
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent
LICENSE = REPO_ROOT / "licenses" / "LLVM-LICENSE.TXT"
CHUNK = 1 << 20


def sha256_of(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        while chunk := stream.read(CHUNK):
            digest.update(chunk)
    return digest.hexdigest()


def fetch_upstream(recipe: dict, cache: Path, upstream_file: Path | None) -> Path:
    """Returns a local copy of the upstream archive whose sha256 matches the recipe."""
    expected = recipe["upstream"]["sha256"]
    if upstream_file is None:
        upstream_file = cache / Path(recipe["upstream"]["url"]).name
        if not upstream_file.exists() or sha256_of(upstream_file) != expected:
            cache.mkdir(parents=True, exist_ok=True)
            print(f"Downloading {recipe['upstream']['url']}", flush=True)
            partial = upstream_file.with_suffix(upstream_file.suffix + ".part")
            with urllib.request.urlopen(recipe["upstream"]["url"]) as response, partial.open("wb") as out:
                shutil.copyfileobj(response, out, CHUNK)
            partial.rename(upstream_file)
    actual = sha256_of(upstream_file)
    if actual != expected:
        sys.exit(f"{upstream_file}: sha256 {actual} does not match the recipe's {expected}")
    return upstream_file


def extract(archive: Path, destination: Path) -> None:
    """Unpacks the upstream archive with the multithreaded xz, which tar's own -J does not use."""
    destination.mkdir(parents=True)
    decompress = subprocess.Popen(["xz", "-dc", "-T0", str(archive)], stdout=subprocess.PIPE)
    subprocess.run(["tar", "-x", "-C", str(destination)], stdin=decompress.stdout, check=True)
    decompress.stdout.close()
    if decompress.wait() != 0:
        sys.exit(f"xz failed to decompress {archive}")


def expand_patterns(root: Path, patterns: list[str]) -> set[str]:
    """Returns the root-relative paths of every file and symlink the patterns match; a pattern matching none fails."""
    selected = set()
    for pattern in patterns:
        matches = glob.glob(pattern, root_dir=root, recursive=True, include_hidden=True)
        if not matches:
            sys.exit(f"keep pattern {pattern!r} matches nothing in the upstream archive")
        for match in matches:
            path = root / match
            if path.is_dir() and not path.is_symlink():
                continue
            selected.add(match)
    return selected


def needed_libraries(path: Path) -> list[str]:
    """Returns the DT_NEEDED entries of an ELF file, or none for any other file."""
    with path.open("rb") as stream:
        if stream.read(4) != b"\x7fELF":
            return []
    output = subprocess.run(["readelf", "-d", str(path)], capture_output=True, text=True, check=True).stdout
    return [line.split("[", 1)[1].rstrip("]") for line in output.splitlines() if "(NEEDED)" in line]


def close_over(root: Path, selected: set[str]) -> tuple[set[str], set[str]]:
    """Adds symlink targets and bundled shared libraries; returns the closed set and the system libraries needed."""
    closed, system, pending = set(), set(), sorted(selected)
    while pending:
        relative = pending.pop()
        if relative in closed:
            continue
        closed.add(relative)
        path = root / relative
        if path.is_symlink():
            target = os.path.normpath(os.path.join(os.path.dirname(relative), os.readlink(path)))
            if target.startswith(".."):
                sys.exit(f"{relative} links outside the distribution: {os.readlink(path)}")
            pending.append(target)
            continue
        for library in needed_libraries(path):
            bundled = f"lib/{library}"
            if (root / bundled).exists():
                pending.append(bundled)
            else:
                system.add(library)
    return closed, system


def stage(root: Path, files: set[str], staging: Path) -> None:
    """Copies the files into the staging tree, keeping symlinks as symlinks and file modes as they are."""
    for relative in sorted(files):
        source, target = root / relative, staging / relative
        target.parent.mkdir(parents=True, exist_ok=True)
        if source.is_symlink():
            target.symlink_to(os.readlink(source))
        else:
            shutil.copy2(source, target)


def pack(staging_parent: Path, name: str, archive: Path) -> str:
    """Writes a .tar.zst with sorted names, epoch timestamps, root ownership and no extended headers.

    Returns the sha256 of the uncompressed tar, which is the same on every machine for one recipe.
    The compressed bytes can differ between zstd versions, so a rebuild is compared by this digest.
    """
    for directory, _, _ in os.walk(staging_parent / name):
        os.chmod(directory, 0o755)
    tarball = staging_parent / f"{name}.tar"
    subprocess.run(
        [
            "tar",
            "--sort=name",
            "--mtime=@0",
            "--owner=0",
            "--group=0",
            "--numeric-owner",
            "--format=gnu",
            "-C",
            str(staging_parent),
            "-cf",
            str(tarball),
            name,
        ],
        check=True,
    )
    content_sha256 = sha256_of(tarball)
    subprocess.run(["zstd", "-19", "-T0", "-q", "-f", "-o", str(archive), str(tarball)], check=True)
    tarball.unlink()
    return content_sha256


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("recipe", type=Path, help="recipe file under versions/")
    parser.add_argument("--out", type=Path, default=REPO_ROOT / "out", help="directory for the archive and its sha256")
    parser.add_argument("--cache", type=Path, default=REPO_ROOT / ".cache", help="where downloads are kept")
    parser.add_argument("--upstream-file", type=Path, help="local copy of the upstream archive, checked against the recipe")
    args = parser.parse_args()

    recipe = tomllib.loads(args.recipe.read_text())
    name = f"llvm-{recipe['llvm_version']}-trim.{recipe['revision']}"
    archive = args.out / f"{name}.tar.zst"
    args.out.mkdir(parents=True, exist_ok=True)

    upstream = fetch_upstream(recipe, args.cache, args.upstream_file)
    with tempfile.TemporaryDirectory(dir=args.out) as scratch:
        scratch = Path(scratch)
        print(f"Extracting {upstream.name}", flush=True)
        extract(upstream, scratch / "upstream")
        root = scratch / "upstream" / recipe["upstream"]["strip_prefix"]

        files, system = close_over(root, expand_patterns(root, recipe["keep"]["paths"]))
        staging = scratch / "staging"
        stage(root, files, staging / name)
        shutil.copy2(LICENSE, staging / name / "LICENSE.TXT")
        manifest = {
            "name": name,
            "llvm_version": recipe["llvm_version"],
            "revision": recipe["revision"],
            "platform": recipe["platform"],
            "upstream": recipe["upstream"],
            "system_libraries": sorted(system),
            "files": sorted(files),
        }
        (staging / name / "MANIFEST.json").write_text(json.dumps(manifest, indent=2) + "\n")
        print(f"Packing {len(files)} files into {archive.name}", flush=True)
        content_sha256 = pack(staging, name, archive)

    digest = sha256_of(archive)
    (args.out / f"{archive.name}.sha256").write_text(f"{digest}  {archive.name}\n")
    print(f"{archive}: {archive.stat().st_size / 1e6:.0f} MB, sha256 {digest}, uncompressed sha256 {content_sha256}")
    if "GITHUB_OUTPUT" in os.environ:
        with open(os.environ["GITHUB_OUTPUT"], "a") as output:
            output.write(f"name={name}\narchive={archive}\nsha256={digest}\ncontent_sha256={content_sha256}\n")


if __name__ == "__main__":
    main()
