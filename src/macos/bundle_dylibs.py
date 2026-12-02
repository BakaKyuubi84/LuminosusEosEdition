#!/usr/bin/env python3
"""Copy non-system dylibs that macdeployqt missed into an app bundle.

macdeployqt does not follow @rpath / @loader_path references of third-party
libraries (e.g. Homebrew's libbrotlidec -> @rpath/libbrotlicommon), which
leaves the bundle unable to load the cocoa platform plugin on machines
without Homebrew. This script walks every Mach-O file in the bundle, copies
each missing non-system dependency into Contents/Frameworks and rewrites the
references to @executable_path/../Frameworks/<name>.

Usage: bundle_dylibs.py path/to/App.app [extra/lib/dir ...]
       bundle_dylibs.py --check path/to/App.app
           (only verify that every non-system dependency resolves inside
           the bundle; exits non-zero otherwise)
"""
import os
import shutil
import subprocess
import sys

SYSTEM_PREFIXES = ("/System/", "/usr/lib/")


def run(*args):
    return subprocess.run(args, check=True, capture_output=True, text=True).stdout


def is_macho(path):
    try:
        with open(path, "rb") as f:
            magic = f.read(4)
    except OSError:
        return False
    return magic in (b"\xcf\xfa\xed\xfe", b"\xce\xfa\xed\xfe", b"\xca\xfe\xba\xbe", b"\xbe\xba\xfe\xca")


def deps(path):
    lines = run("otool", "-L", path).splitlines()[1:]
    own_id = run("otool", "-D", path).splitlines()[1:]
    own_id = own_id[0].strip() if own_id else None
    result = []
    for line in lines:
        name = line.strip().split(" (compatibility")[0]
        if name and name != own_id:
            result.append(name)
    return result


def rpaths(path):
    out = run("otool", "-l", path).splitlines()
    found = []
    for i, line in enumerate(out):
        if "cmd LC_RPATH" in line:
            for follow in out[i + 1:i + 4]:
                follow = follow.strip()
                if follow.startswith("path "):
                    found.append(follow.split(" ", 1)[1].split(" (offset")[0])
    return found


def resolve(ref, binary, app):
    macos_dir = os.path.join(app, "Contents", "MacOS")
    if ref.startswith("@executable_path/"):
        return [os.path.join(macos_dir, ref[len("@executable_path/"):])]
    if ref.startswith("@loader_path/"):
        return [os.path.join(os.path.dirname(binary), ref[len("@loader_path/"):])]
    if ref.startswith("@rpath/"):
        result = []
        for r in rpaths(binary) + rpaths(os.path.join(macos_dir, os.listdir(macos_dir)[0])):
            r = r.replace("@executable_path", macos_dir).replace("@loader_path", os.path.dirname(binary))
            result.append(os.path.join(r, ref[len("@rpath/"):]))
        return result
    return [ref]


def check(app):
    problems = []
    for root, _, files in os.walk(app):
        for f in files:
            p = os.path.join(root, f)
            if os.path.islink(p) or not is_macho(p):
                continue
            for dep in deps(p):
                if dep.startswith(SYSTEM_PREFIXES):
                    continue
                candidates = [os.path.normpath(c) for c in resolve(dep, p, app)]
                ok = any(c.startswith(app + os.sep) and os.path.exists(c) for c in candidates)
                if not ok:
                    problems.append(f"{os.path.relpath(p, app)} -> {dep}")
    for problem in sorted(set(problems)):
        print("unresolved:", problem)
    print(f"{len(set(problems))} unresolved dependencies")
    return 1 if problems else 0


def main():
    if sys.argv[1] == "--check":
        sys.exit(check(os.path.abspath(sys.argv[2])))
    app = os.path.abspath(sys.argv[1])
    frameworks = os.path.join(app, "Contents", "Frameworks")
    os.makedirs(frameworks, exist_ok=True)

    search_dirs = list(sys.argv[2:])
    try:
        brew = run("brew", "--prefix").strip()
        search_dirs += [os.path.join(brew, "lib")]
        opt = os.path.join(brew, "opt")
        if os.path.isdir(opt):
            search_dirs += [os.path.join(opt, d, "lib") for d in sorted(os.listdir(opt))]
    except (OSError, subprocess.CalledProcessError):
        pass
    search_dirs += ["/opt/homebrew/lib", "/usr/local/lib"]

    queue = []
    for root, _, files in os.walk(app):
        for f in files:
            p = os.path.join(root, f)
            if not os.path.islink(p) and is_macho(p):
                queue.append(p)

    done = set()
    while queue:
        binary = queue.pop()
        if binary in done:
            continue
        done.add(binary)
        binary_rpaths = rpaths(binary)
        for dep in deps(binary):
            if dep.startswith(SYSTEM_PREFIXES) or ".framework/" in dep:
                continue
            base = os.path.basename(dep)
            target = os.path.join(frameworks, base)
            new_ref = "@executable_path/../Frameworks/" + base
            if not os.path.exists(target):
                source = None
                if dep.startswith("/"):
                    source = dep
                else:
                    candidates = [os.path.join(d, base) for d in search_dirs]
                    candidates += [os.path.join(r, base) for r in binary_rpaths if r.startswith("/")]
                    source = next((c for c in candidates if os.path.exists(c)), None)
                if source is None or not os.path.exists(source):
                    sys.exit(f"error: cannot find {dep} (needed by {binary})")
                print(f"bundling {base} (from {os.path.realpath(source)})")
                shutil.copy2(os.path.realpath(source), target)
                os.chmod(target, 0o755)
                run("install_name_tool", "-id", new_ref, target)
                queue.append(target)
            if dep != new_ref:
                os.chmod(binary, os.stat(binary).st_mode | 0o200)
                run("install_name_tool", "-change", dep, new_ref, binary)


if __name__ == "__main__":
    main()
