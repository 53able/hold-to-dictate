"""Build an ad-hoc signed HoldToDictate.app stamped with the given version and package it as a DMG into dist/.

Usage:
    env -u VIRTUAL_ENV -u CONDA_PREFIX uv run --no-project python -I \
        Scripts/package_release.py <version>
With UPDATE_PUBLIC_KEY (and UPDATE_PRIVATE_KEY) set, also writes a signed dist/update.json.
"""
import argparse
import hashlib
import os
import plistlib
import re
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

HERE = Path(__file__).resolve().parent
REPO = HERE.parent
APP = Path("build/HoldToDictate.app")
DIST = Path("dist")
VERSION_RE = re.compile(r"[0-9]+\.[0-9]+\.[0-9]+")


def run(*cmd, env=None):
    subprocess.run(cmd, check=True, env=env)


def sha256(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1024 * 1024), b""):
            h.update(chunk)
    return h.hexdigest()


def main(argv):
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("version", help="release version (e.g. 1.2.3)")
    version = ap.parse_args(argv).version
    if not VERSION_RE.fullmatch(version):
        print("invalid version: %s" % version, file=sys.stderr)
        return 1
    os.chdir(REPO)

    # The private key is only needed for sign-update.swift; keep it out of the build.
    build_env = {k: v for k, v in os.environ.items() if k != "UPDATE_PRIVATE_KEY"}
    build_env.update(APP_VERSION=version, SIGN_IDENTITY="-")
    run(sys.executable, "-I", str(HERE / "build_app.py"), env=build_env)

    if not DIST.is_symlink() and DIST.is_dir():
        shutil.rmtree(DIST)
    else:
        DIST.unlink(missing_ok=True)
    DIST.mkdir()
    dmg = DIST / ("HoldToDictate-%s-macos.dmg" % version)
    with tempfile.TemporaryDirectory() as stage:
        # ditto keeps the code signature and extended attributes intact; the symlink lets users drag the app into /Applications.
        run("ditto", str(APP), os.path.join(stage, "HoldToDictate.app"))
        os.symlink("/Applications", os.path.join(stage, "Applications"))
        run("hdiutil", "create", "-volname", "HoldToDictate", "-srcfolder", stage,
            "-fs", "HFS+", "-format", "UDZO", "-ov", str(dmg))
    # Same format as `shasum -a 256`, so users can verify with `shasum -a 256 -c`.
    Path("%s.sha256" % dmg).write_text("%s  %s\n" % (sha256(dmg), dmg.name), encoding="utf-8")

    if os.environ.get("UPDATE_PUBLIC_KEY"):
        with open(APP / "Contents" / "Info.plist", "rb") as f:
            bundle_id = plistlib.load(f)["CFBundleIdentifier"]
        run("swift", str(HERE.relative_to(REPO) / "sign-update.swift"),
            str(dmg), version, bundle_id, str(DIST / "update.json"))
    print("Packaged %s" % dmg)
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main(sys.argv[1:]))
    except subprocess.CalledProcessError as e:
        print("command failed (exit %d): %s" % (e.returncode, " ".join(e.cmd)), file=sys.stderr)
        sys.exit(e.returncode if e.returncode > 0 else 1)
