#!/usr/bin/env python3
"""Verify the SwiftPM playback resources in a packaged iPhone application."""
import argparse
import hashlib
import json
from pathlib import Path
import stat
import zipfile


SOURCE = Path(__file__).resolve().parents[1] / "Sources/HongguoCore/NativeRuntime/PlaybackAssets"
IPA_ROOT = "Payload/Hongguo.app/HongguoCore_HongguoCore.bundle/PlaybackAssets/"


def unique_manifest(pairs):
    result = {}
    for name, digest in pairs:
        if name in result:
            raise ValueError(f"Duplicate entry in source-sha256.json: {name}")
        result[name] = digest
    return result


def verify(ipa):
    files = {path.relative_to(SOURCE).as_posix(): path for path in SOURCE.rglob("*") if path.is_file()}
    expected = {name: hashlib.sha256(path.read_bytes()).hexdigest() for name, path in files.items()}
    manifest = json.loads((SOURCE / "source-sha256.json").read_text(encoding="utf-8"),
                          object_pairs_hook=unique_manifest)
    scripts = {name: digest for name, digest in expected.items() if name.endswith(".js")}
    if not scripts or manifest != scripts:
        raise ValueError("Repository playback scripts do not match source-sha256.json")

    seen = set()
    with zipfile.ZipFile(ipa) as archive:
        for member in archive.infolist():
            path = member.filename
            if "playbackassets" not in path.lower().split("/"):
                continue
            if not path.startswith(IPA_ROOT):
                raise ValueError(f"Unexpected playback resource location: {path}")
            name = path[len(IPA_ROOT):]
            if member.is_dir():
                continue
            if name in seen:
                raise ValueError(f"Duplicate packaged resource: {name}")
            if name not in expected:
                raise ValueError(f"Unexpected packaged resource: {name}")
            kind = stat.S_IFMT(member.external_attr >> 16)
            if kind not in (0, stat.S_IFREG) or member.file_size != files[name].stat().st_size:
                raise ValueError(f"Packaged resource type or size mismatch: {name}")
            if hashlib.sha256(archive.read(member)).hexdigest() != expected[name]:
                raise ValueError(f"Packaged resource SHA-256 mismatch: {name}")
            seen.add(name)
    missing = expected.keys() - seen
    if missing:
        raise ValueError(f"Missing packaged resources: {', '.join(sorted(missing))}")
    print(f"Verified {len(seen)} IPA playback resources, including {len(scripts)} manifest-listed scripts.")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("ipa", type=Path)
    try:
        verify(parser.parse_args().ipa)
    except (OSError, ValueError, zipfile.BadZipFile) as error:
        parser.exit(1, f"IPA resource verification failed: {error}\n")
