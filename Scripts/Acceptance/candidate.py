"""Freeze the exact Git inputs and tested binaries, keeping QA output external."""

import argparse
import hashlib
import json
import os
from pathlib import Path
import shutil
import stat
import subprocess


ROOT = Path(__file__).resolve().parents[2]


def git(repo, *args):
    return subprocess.check_output(["git", "-C", repo, *args])


def sha(data):
    return hashlib.sha256(data).hexdigest()


def digest(record):
    return sha(json.dumps(record, separators=(",", ":"), ensure_ascii=True, sort_keys=True).encode())


def file_hash(path):
    hasher = hashlib.sha256()
    with path.open("rb") as stream:
        for data in iter(lambda: stream.read(1024 * 1024), b""):
            hasher.update(data)
    return hasher.hexdigest()


def describe(base, names):
    files = []
    for name in sorted(set(names)):
        path = base / name
        if not path.is_relative_to(base) or ".." in Path(name).parts:
            raise ValueError("Path outside source tree")
        info = path.lstat()
        if not stat.S_ISREG(info.st_mode) or path.resolve() != path:
            raise ValueError(f"Unexpected link or non-regular build input {name}")
        files.append(dict(path=name, mode=stat.S_IMODE(info.st_mode), size=info.st_size, sha256=file_hash(path)))
    if not files:
        raise ValueError("Nothing to freeze")
    return files


def source(repo=ROOT):
    repo = repo.resolve()
    names = git(repo, "ls-files", "-co", "--exclude-standard", "-z").split(b"\0")
    files = describe(repo, [os.fsdecode(name) for name in names if name])
    record = dict(revision=git(repo, "rev-parse", "--verify", "HEAD").decode().strip(), files=files)
    return dict(record, source_digest=digest(record))


def binary(app):
    app = app.resolve(strict=True)
    files = describe(app, [p.relative_to(app).as_posix() for p in app.rglob("*") if not p.is_dir() or p.is_symlink()])
    hashes = {f["path"]: f["sha256"] for f in files}
    return dict(app_sha256=hashes["Contents/MacOS/ShadowNotes"],
                helper_sha256=hashes["Contents/Helpers/shadownotes-agent"],
                bundle_digest=digest(files), bundle_files=files)


def freeze(inputs, app):
    snapshot = dict(inputs, **binary(app))
    return dict(snapshot, candidate_digest=digest(snapshot))


def external(path, repo=ROOT):
    path = path.resolve()
    if path.is_relative_to(repo.resolve()):
        raise ValueError("Keep result files outside the candidate tree")
    return path


def write(path, record):
    with path.open("x", encoding="utf-8") as stream:
        json.dump(record, stream, sort_keys=True, indent=2)
        stream.write("\n")


def copy_source(target, repo=ROOT):
    """Copy source inputs only. Reject races or secret-like files before packaging."""
    repo = repo.resolve()
    target = external(target, repo)
    before = source(repo)
    target.mkdir(mode=0o700, parents=True, exist_ok=False)
    for entry in before["files"]:
        name = entry["path"]
        src, dest = repo / name, target / name
        if src.suffix.lower() in (".p8", ".p12", ".pem", ".key", ".sqlite", ".sqlite-wal", ".sqlite-shm",
                                  ".keychain-db", ".shadownotes") or src.name == ".env":
            raise ValueError(f"Private-looking candidate input {name}")
        dest.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(src, dest)
    names = [entry["path"] for entry in before["files"]]
    if describe(target, names) != before["files"] or source(repo) != before:
        raise ValueError("Build inputs changed during capture")
    return before


def check(repo, app, path):
    frozen = json.loads(path.read_text())
    if frozen != freeze(source(repo), app):
        raise ValueError("Candidate changed. All votes are invalid.")
    return frozen


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("mode", choices=["source", "copy", "freeze", "check"])
    parser.add_argument("--app", type=Path, help="Exact tested ShadowNotes.app after extraction")
    parser.add_argument("--inputs", type=Path, help="Source manifest created at build start")
    parser.add_argument("--out", type=Path, required=True, help="External manifest (read in check mode)")
    parser.add_argument("--destination", type=Path, help="New directory for copy mode")
    args = parser.parse_args()
    path = external(args.out)
    if args.mode == "source":
        record = source()
    elif args.mode == "copy":
        if not args.destination:
            parser.error("copy requires --destination")
        record = copy_source(args.destination)
    elif args.mode == "freeze":
        if not args.app or not args.inputs:
            parser.error("freeze requires --app and --inputs")
        inputs = json.loads(args.inputs.read_text())
        if inputs != source():
            raise ValueError("Current source differs from build inputs")
        record = freeze(inputs, args.app)
    else:
        if not args.app:
            parser.error("check requires --app")
        record = check(ROOT, args.app, path)
    if args.mode != "check":
        write(path, record)
    print(record.get("candidate_digest", record["source_digest"]))


if __name__ == "__main__":
    main()
