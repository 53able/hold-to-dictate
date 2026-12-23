"""Build build/HoldToDictate.app from the SwiftPM executable and sign it.

Signing with a stable identity keeps TCC permissions (mic/accessibility/input monitoring)
across rebuilds. Set SIGN_IDENTITY to override; default is the first "Apple Development" identity,
falling back to ad-hoc ("-"), which WILL reset permissions on every rebuild.
Set APP_VERSION (e.g. 1.2.3) to stamp CFBundleShortVersionString/CFBundleVersion in the built app only.
Set UPDATE_PUBLIC_KEY (Base64 Ed25519 public key) to embed it and build the update helper.
Set CONFIG to choose the SwiftPM build configuration (default: release).
"""
import os
import re
import shutil
import subprocess
import sys
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
APP = Path("build/HoldToDictate.app")
PLIST_BUDDY = "/usr/libexec/PlistBuddy"
VERSION_RE = re.compile(r"[0-9]+\.[0-9]+\.[0-9]+")
PUBLIC_KEY_RE = re.compile(r"[A-Za-z0-9+/]{43}=")
IDENTITY_RE = re.compile(r'"(Apple Development:[^"]*)"')


def run(*cmd):
    subprocess.run(cmd, check=True)


def output(*cmd):
    return subprocess.run(cmd, check=True, stdout=subprocess.PIPE, text=True).stdout


def die(message):
    print(message, file=sys.stderr)
    sys.exit(1)


def signing_identity():
    identity = os.environ.get("SIGN_IDENTITY")
    if not identity:
        m = IDENTITY_RE.search(output("security", "find-identity", "-v", "-p", "codesigning"))
        identity = m.group(1) if m else ""
    return identity or "-"


def main():
    os.chdir(REPO)
    config = os.environ.get("CONFIG") or "release"
    app_version = os.environ.get("APP_VERSION")
    public_key = os.environ.get("UPDATE_PUBLIC_KEY")
    if app_version and not VERSION_RE.fullmatch(app_version):
        die("invalid APP_VERSION: %s" % app_version)
    if public_key and not PUBLIC_KEY_RE.fullmatch(public_key):
        die("Invalid update public key")

    run("swift", "build", "-c", config)
    bin_dir = Path(output("swift", "build", "-c", config, "--show-bin-path").strip())

    contents = APP / "Contents"
    plist = contents / "Info.plist"
    if not APP.is_symlink() and APP.is_dir():
        shutil.rmtree(APP)
    else:
        APP.unlink(missing_ok=True)
    (contents / "MacOS").mkdir(parents=True)
    (contents / "Resources").mkdir(parents=True)
    shutil.copy(bin_dir / "HoldToDictate", contents / "MacOS" / "HoldToDictate")
    shutil.copy("Resources/Info.plist", plist)
    shutil.copy("Resources/AppIcon.icns", contents / "Resources" / "AppIcon.icns")
    if app_version:
        run(PLIST_BUDDY,
            "-c", "Set :CFBundleShortVersionString %s" % app_version,
            "-c", "Set :CFBundleVersion %s" % app_version,
            str(plist))
    # Copy SwiftPM resource bundles (e.g. WhisperKit) if any.
    for bundle in sorted(bin_dir.glob("*.bundle")):
        shutil.copytree(bundle, contents / "Resources" / bundle.name, symlinks=True)

    identity = signing_identity()
    print("Signing with: %s" % identity, flush=True)
    if public_key:
        run(PLIST_BUDDY, "-c", "Add :UpdatePublicKey string %s" % public_key, str(plist))
        helper = contents / "Helpers" / "HoldToDictateUpdate"
        helper.parent.mkdir(parents=True)
        run("swiftc", "-O", "-target", "%s-apple-macosx14.0" % os.uname().machine,
            "Sources/VoiceInputCore/Adapters/UpdateManifest.swift", "Sources/UpdateHelper/main.swift",
            "-o", str(helper))
        run("codesign", "--force", "--options", "runtime", "--sign", identity, str(helper))
    run("codesign", "--force", "--options", "runtime",
        "--entitlements", "Resources/HoldToDictate.entitlements", "--sign", identity, str(APP))
    run("codesign", "--verify", "--deep", "--strict", "--verbose=2", str(APP))
    print("Built %s" % APP)


if __name__ == "__main__":
    try:
        main()
    except subprocess.CalledProcessError as e:
        print("command failed (exit %d): %s" % (e.returncode, " ".join(e.cmd)), file=sys.stderr)
        sys.exit(e.returncode if e.returncode > 0 else 1)
