#!/usr/bin/env python3
"""Drive build.sh with adversarial answers and check the docker build it runs.

build.sh only builds images now (job yaml comes from the eidf-job skill), so
what can go wrong is the image reference and the build args: a malformed
reference builds fine and fails much later as ImagePullBackOff, and a wrong
uid bakes in a user that cannot write to the NFS share.

    python3 tests/test_wizard_edge_cases.py

Shims a fake `docker` that records its arguments, so no image is ever built.
"""
import os
import shutil
import subprocess
import sys
import tempfile

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))


def run(stdin=None, args=(), env_extra=None, personal=True):
    """Run build.sh in a throwaway copy; return (rc, output, docker argv or None).

    personal: give CUDA/ a personal Dockerfile (gitignored, so a fresh clone
    has none) — the wizard only offers personal mode when it exists.
    """
    workdir = tempfile.mkdtemp(prefix="wiz_")
    shutil.rmtree(workdir)
    shutil.copytree(REPO, workdir, ignore=shutil.ignore_patterns(".git"))
    os.makedirs(f"{workdir}/fakebin")
    dockerfile = f"{workdir}/CUDA/Dockerfile"
    if personal and not os.path.exists(dockerfile):
        open(dockerfile, "w").write("FROM scratch\n")
    elif not personal and os.path.exists(dockerfile):
        os.remove(dockerfile)
    log = f"{workdir}/docker.args"
    with open(f"{workdir}/fakebin/docker", "w") as f:
        f.write(f'#!/bin/bash\nprintf "%s\\n" "$@" > {log}\n')
    os.chmod(f"{workdir}/fakebin/docker", 0o755)
    env = dict(os.environ, PATH=f"{workdir}/fakebin:" + os.environ["PATH"])
    for k in ("USERNAME", "USER_ID", "GROUP_ID", "REGISTRY", "PROJECT", "IMAGE"):
        env.pop(k, None)
    env.update(env_extra or {})
    try:
        p = subprocess.run(["./build.sh", *args], cwd=workdir, input=stdin,
                           capture_output=True, text=True, env=env, timeout=60)
    except subprocess.TimeoutExpired:
        shutil.rmtree(workdir, ignore_errors=True)
        return None, "wizard hung (likely stuck re-prompting)", None
    argv = open(log).read().splitlines() if os.path.exists(log) else None
    shutil.rmtree(workdir, ignore_errors=True)
    return p.returncode, p.stdout + p.stderr, argv


def answers(*fields):
    """Fields may be lists to model a re-asked answer: [bad, good]."""
    out = []
    for f in fields:
        out.extend(f if isinstance(f, list) else [f])
    return "\n".join(out) + "\n"


# Interactive answer order. cuda offers personal(1)/template(2)/base(3):
#   target, mode, [username, uid, gid,] registry, project, proceed
def A(mode="1", user="rasin", uid="5001", gid="5001",
      reg="registry.eidf.ac.uk", proj="eidf105", proceed="y"):
    return answers("1", mode, user, uid, gid, reg, proj, proceed)


def expect_build(tag, build_args=None, dockerfile=None):
    def check(rc, out, argv):
        if argv is None:
            return [f"docker was never called (rc={rc}): {out[-300:]}"]
        problems = []
        if argv[argv.index("-t") + 1] != tag:
            problems.append(f"tagged {argv[argv.index('-t') + 1]!r}, expected {tag!r}")
        for a in build_args or []:
            if a not in argv:
                problems.append(f"missing --build-arg {a}")
        if dockerfile and argv[argv.index("-f") + 1] != dockerfile:
            problems.append(f"built from {argv[argv.index('-f') + 1]!r}, expected {dockerfile!r}")
        if rc != 0:
            problems.append(f"exit code {rc}")
        return problems
    return check


def expect_refused(rc, out, argv):
    problems = []
    if argv is not None:
        problems.append("built an image from input it should have refused")
    if rc == 0:
        problems.append("refused but still exited 0")
    return problems


def expect_no_build(rc, out, argv):
    return ["built an image after the user declined"] if argv is not None else []


ECIR = "registry.eidf.ac.uk/eidf105"
CASES = [
    ("personal baseline", A(), (),
     expect_build(f"{ECIR}/cuda-eidf:latest",
                  ["USERNAME=rasin", "USER_ID=5001", "GROUP_ID=5001"], "Dockerfile")),
    ("template is tagged with the username", A(mode="2", user="ada_lovelace"), (),
     expect_build(f"{ECIR}/cuda-eidf:ada_lovelace",
                  ["USERNAME=ada_lovelace"], "Dockerfile.template")),
    ("base asks no user questions",
     answers("1", "3", "registry.eidf.ac.uk", "eidf105", "y"), (),
     expect_build(f"{ECIR}/cuda-eidf-base:latest", dockerfile="Dockerfile.base")),
    ("Docker Hub fallback", A(reg="docker.io", proj="someone"), (),
     expect_build("docker.io/someone/cuda-eidf:latest")),
    # Bad answers must be re-asked, and the CORRECTED one must reach the tag.
    ("registry with '&' then corrected",
     A(reg=["reg&istry.example.com", "registry.eidf.ac.uk"]), (),
     expect_build(f"{ECIR}/cuda-eidf:latest")),
    ("project with '#' then corrected", A(proj=["proj#1", "eidf105"]), (),
     expect_build(f"{ECIR}/cuda-eidf:latest")),
    ("uid non-numeric then corrected", A(uid=["notanumber", "5001"]), (),
     expect_build(f"{ECIR}/cuda-eidf:latest", ["USER_ID=5001"])),
    ("uid non-numeric every time", A(uid=["x", "y", "z", "w"]), (), expect_refused),
    ("declined at the confirm prompt", A(proceed="n"), (), expect_no_build),
    ("non-interactive --template",
     None, ("cuda", "--template"),
     expect_build(f"{ECIR}/cuda-eidf:rasin", ["USER_ID=5001"], "Dockerfile.template")),
    ("non-interactive --base on a target without one",
     None, ("vllm", "--base"), expect_refused),
]

NONINTERACTIVE_ENV = {"USERNAME": "rasin", "USER_ID": "5001", "GROUP_ID": "5001"}

# Cases with extra environment or no personal Dockerfile:
# (name, stdin, args, env, check[, personal])
ENV_CASES = [
    # Fresh clone: CUDA/Dockerfile is gitignored, so the wizard's first (and
    # default) option must be the template, not a personal build that fails.
    ("fresh clone: wizard starts at template",
     answers("1", "1", "rasin", "5001", "5001", "registry.eidf.ac.uk", "eidf105", "y"),
     (), None,
     expect_build(f"{ECIR}/cuda-eidf:rasin", ["USER_ID=5001"], "Dockerfile.template"), False),
    ("fresh clone: ./build.sh cuda refused with a hint",
     None, ("cuda",), NONINTERACTIVE_ENV, expect_refused, False),
    # IMAGE is documented as non-interactive only; an exported one must not
    # override the answers the user gives the wizard.
    ("exported IMAGE ignored by the wizard",
     A(reg="docker.io", proj="someone"), (), {"IMAGE": "registry.eidf.ac.uk/eidf105/other:tag"},
     expect_build("docker.io/someone/cuda-eidf:latest")),
    ("IMAGE still overrides non-interactive builds",
     None, ("cuda",), dict(NONINTERACTIVE_ENV, IMAGE="docker.io/me/custom:v1"),
     expect_build("docker.io/me/custom:v1")),
]

if __name__ == "__main__":
    failures = 0
    cases = [(n, i, a, NONINTERACTIVE_ENV if a else None, c) for n, i, a, c in CASES]
    for name, stdin, args, env, check, *personal in cases + ENV_CASES:
        rc, out, argv = run(stdin, args, env, *personal)
        problems = [out] if rc is None else check(rc, out, argv)
        if problems:
            failures += 1
            print(f"\n[FAIL] {name}")
            for p in problems:
                print(f"       - {p}")
        else:
            print(f"[ok]   {name}")
    print(f"\n{failures} of {len(CASES) + len(ENV_CASES)} cases failed")
    sys.exit(1 if failures else 0)
