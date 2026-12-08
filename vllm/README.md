# vLLM on the EIDF GPU Service — group template (eidf105)

Serve any OpenAI-compatible LLM from a GPU pod and reach it from your local VM
via `kubectl port-forward`.

## Files

| File                   | Purpose                                                             |
| ---------------------- | ------------------------------------------------------------------- |
| `Dockerfile`           | Lean image on top of `vllm/vllm-openai`; bakes in your uid/gid.     |
| `image.conf`           | Descriptor read by the repo-root `build.sh` — see below.            |

The group image is `registry.eidf.ac.uk/eidf105/vllm-eidf`.

## 1. One-time registry setup

Images are hosted on the **EIDF Container Image Registry (ECIR)**, not Docker
Hub — project `eidf105`'s images live under `registry.eidf.ac.uk/eidf105/`.

**Pulling (in the cluster):** nothing to do. EIDF already provisioned a
read-only robot account for this project as a Secret in `eidf105ns`, named
`eidf105-ecir-read-robot`, and the job templates already reference it
via `imagePullSecrets`. Don't recreate this Secret — it's shared, not
per-user.

**Pushing (building & uploading your image):** this needs your own personal
credentials, since the shared robot is read-only.
1. Grab your CLI Secret from your SAFE profile (dropdown under your username
   on `registry.eidf.ac.uk`).
2. Log in once per machine you build/push from:
   ```bash
   docker login registry.eidf.ac.uk    # username = SAFE username, password = CLI Secret
   ```
   Your CLI Secret has a limited validity period — if `docker push` starts
   failing with an auth error, just `docker login` again.

## 2. Build the image

New to this folder, on a different EIDF project, or just want the guided
path? All three folders share **one** entrypoint, `build.sh`, at the repo
root (not one per folder):

```bash
cd ..
./build.sh
```

With no arguments it's an interactive wizard: pick `vllm`, answer
a handful of questions (each with a sensible default — press Enter to accept
one), confirm, and it builds the image **locally**, then prints the exact
`docker push` command. It never pushes anything for you. Safe to re-run any
time.

For scripting, `build.sh` also takes the target directly and skips all the
prompts (still local-build-only, same as above). Bake in **your** uid/gid so
files written to the shared NFS are owned correctly — find them with `id`:

```bash
./build.sh vllm                 # auto-detects USERNAME / USER_ID / GROUP_ID via `id`
# or explicitly:
USERNAME=yyx USER_ID=47259 GROUP_ID=4542 ./build.sh vllm
```

`PROJECT` defaults to `eidf105`; override it (`PROJECT=... ./build.sh vllm`)
if you ever need to push to a different ECIR project. The default tag is
`:latest` (the shared image); to build your own with your uid/gid baked in
without overwriting it, set `IMAGE=...`, e.g.
`IMAGE=registry.eidf.ac.uk/eidf105/vllm-eidf:yyx ./build.sh vllm`
(non-interactive mode only).

### Running the image locally

The base image sets `ENTRYPOINT ["vllm", "serve"]`, so this does **not** give you
a shell:

```bash
docker run --rm -it registry.eidf.ac.uk/eidf105/vllm-eidf:latest bash
```

It appends `bash` as an argument to `vllm serve` and fails with a misleading
`RuntimeError: Failed to infer device type`. Override the entrypoint instead:

```bash
docker run --rm -it --entrypoint /bin/bash registry.eidf.ac.uk/eidf105/vllm-eidf:latest
```

Kubernetes is unaffected — a pod spec's `command:` replaces `ENTRYPOINT`
outright, and the eidf-job skill's vllm templates set it explicitly.

## 3. Push it

`build.sh` deliberately never runs `docker push` itself — it prints the exact
command at the end, for you to run once you're happy with what got built:

```bash
docker login registry.eidf.ac.uk    # if not already
docker push registry.eidf.ac.uk/eidf105/vllm-eidf:latest
```

## Building your own image on top of this one

Need extra Python packages in the serving container (a custom vLLM plugin, a
tokenizer dependency, etc.)? Don't edit this `Dockerfile` — write a new one
`FROM` the already-built-and-pushed shared image instead, so you're not
redoing the (slow) vLLM install:

```dockerfile
FROM registry.eidf.ac.uk/eidf105/vllm-eidf:latest
USER root
RUN pip install --no-cache-dir my-package
USER vllm
```

Build & push that under your own tag (e.g. `vllm-eidf-custom:<you>`) and
point your job's `image:` at it.

## Running it on the cluster

Job yaml for this image comes from the `eidf-job` skill in
[vios-s/Vios-Research-Skills](https://github.com/vios-s/Vios-Research-Skills/tree/main/skills/eidf-job):
ask your assistant for a job using your image tag.
