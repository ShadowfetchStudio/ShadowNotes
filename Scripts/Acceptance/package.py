"""Package and inspect a local, unsigned-by-identity Release. Never use distribution credentials."""

import argparse
import json
from pathlib import Path
import plistlib
import re
import subprocess

import candidate

MIN_OS = "14.0"
APP_ID = "studio.shadowfetch.ShadowNotes"
SLICES = {"arm64", "x86_64"}
APP_RIGHTS = {"com.apple.security.device.audio-input": True}
# Xcode packages a tool with PRODUCT_BUNDLE_IDENTIFIER into the host with
# precisely this local identifier. Other identities and rights must fail.
HELPER_RIGHTS = {"com.apple.application-identifier": APP_ID + ".agent-helper"}


def output(*command, merged=True):
    result = subprocess.run([str(x) for x in command], stdout=subprocess.PIPE,
                            stderr=subprocess.STDOUT if merged else subprocess.PIPE, check=True)
    return result.stdout.decode()


def inspect_binary(path, rights):
    problems, slices = [], {}
    if set(output("lipo", "-archs", path).split()) != SLICES:
        raise ValueError(f"Incorrect slices for {path}")
    for arch in sorted(SLICES):
        version = output("xcrun", "vtool", "-arch", arch, "-show-build", path)
        details = output("codesign", "-dvv", "--arch", arch, path)
        payload = output("codesign", "-d", "--arch", arch, "--entitlements", "-", "--xml", path, merged=False)
        entitlements = plistlib.loads(payload.encode()) if payload else {}
        libraries = [line.strip().split(" (compatibility")[0] for line in
                     output("otool", "-arch", arch, "-L", path).splitlines()[1:] if line.strip()]
        if not re.search(r"^\s*minos\s+14\.0(?:\.0)?\s*$", version, re.M) or "platform MACOS" not in version:
            problems.append(f"{path.name} {arch} deployment target")
        if "Signature=adhoc" not in details or "runtime)" not in details or "TeamIdentifier=not set" not in details:
            problems.append(f"{path.name} {arch} local signature or hardened runtime")
        if entitlements != rights:
            problems.append(f"{path.name} {arch} entitlements {entitlements!r}")
        if not libraries or any(not p.startswith(("/usr/lib/", "/System/Library/")) for p in libraries):
            problems.append(f"{path.name} {arch} external or missing dependencies")
        slices[arch] = dict(version=version, signature=details, entitlements=entitlements, dependencies=libraries)
    return slices, problems


def inspect(app, out):
    manifest = candidate.binary(app)
    contents = app / "Contents"
    info = plistlib.loads((contents / "Info.plist").read_bytes())
    keys = {"CFBundleExecutable": "ShadowNotes", "CFBundleIdentifier": APP_ID, "LSMinimumSystemVersion": MIN_OS,
            "CFBundlePackageType": "APPL"}
    if any(info.get(k) != v for k, v in keys.items()) or not info.get("NSMicrophoneUsageDescription"):
        raise ValueError("Release app identity or microphone declaration is incomplete")
    if not info.get("CFBundleShortVersionString") or not info["CFBundleVersion"].isdigit():
        raise ValueError("Version or build missing")
    for name in ("AppIcon.icns", "Assets.car"):
        if not (contents / "Resources" / name).stat().st_size:
            raise ValueError(f"Missing resource {name}")
    records, problems = {}, []
    for name, rights in [("MacOS/ShadowNotes", APP_RIGHTS), ("Helpers/shadownotes-agent", HELPER_RIGHTS)]:
        path = contents / name
        verification = output("codesign", "--verify", "--all-architectures", "--strict", "--verbose=2", path)
        slices, issues = inspect_binary(path, rights)
        records[name] = dict(verification=verification, slices=slices)
        problems.extend(issues)
    verified = output("codesign", "--verify", "--all-architectures", "--deep", "--strict", "--verbose=2", app)
    record = dict(manifest=manifest, plist={k: info[k] for k in [*keys, "CFBundleShortVersionString", "CFBundleVersion"]},
                  application_verification=verified, checks=records, problems=problems)
    candidate.write(out, record)
    if problems:
        raise ValueError("\n".join(problems))
    return record


def package(app, directory):
    directory.mkdir(mode=0o700)
    initial = candidate.binary(app)
    archive = directory / "ShadowNotes-local.zip"
    output("ditto", "-c", "-k", "--keepParent", app, archive)
    checksum = candidate.file_hash(archive)
    (directory / "SHA256SUMS").write_text(f"{checksum}  {archive.name}\n")
    clean = directory / "Extracted"
    clean.mkdir(mode=0o700)
    output("ditto", "-x", "-k", archive, clean)
    extracted = clean / "ShadowNotes.app"
    result = inspect(extracted, directory / "inspection.json")
    if result["manifest"] != initial or candidate.binary(app) != initial:
        raise ValueError("Archive extraction changed the tested application")
    if candidate.file_hash(archive) != checksum:
        raise ValueError("Archive changed")
    print("Verified local app, both slices and embedded helper", extracted, checksum, flush=True)
    return extracted


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--app", type=Path, required=True)
    parser.add_argument("--out", type=Path, required=True)
    args = parser.parse_args()
    package(args.app.resolve(strict=True), candidate.external(args.out))
