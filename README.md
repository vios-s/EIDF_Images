# EIDF GPU Service images

Container images for running GPU workloads on the
[EIDF GPU Service](https://docs.eidf.ac.uk/services/gpuservice/). Images are
hosted on the group's
[EIDF Container Image Registry (ECIR)](https://docs.eidf.ac.uk/services/registry/)
project, `registry.eidf.ac.uk/eidf105/`.

**Looking for job yaml?** Kubernetes Job templates (and the PVC templates for
fast Python environments) live with the `eidf-job` skill in
[vios-s/Vios-Research-Skills](https://github.com/vios-s/Vios-Research-Skills/tree/main/skills/eidf-job).
Ask your AI assistant to "run this on the cluster" and it fills them for you;
install it in Claude Code with:

```
/plugin marketplace add vios-s/Vios-Research-Skills
/plugin install vios-research-skills@vios-research-skills
```

This repo is where the images those jobs run are built.

## Folders

| Folder                                | Image                                                               |
| -------------------------------------- | --------------------------------------------------------------------|
| [`vllm/`](vllm/README.md)              | `vllm-eidf` — OpenAI-compatible LLM serving (vLLM).                  |
| [`CUDA/`](CUDA/README.md)              | `cuda-eidf` — CUDA devel (nvcc + cuDNN) with conda, for training + custom kernels. |
| [`PyTorch_Docker/`](PyTorch_Docker/README.md) | `pytorch-eidf` — conda-based PyTorch dev image.               |

All three follow the same pattern:

- **Non-root by default**: the image bakes in a user matching *your* EIDF NFS
  uid/gid (`id` on the login VM), so `kubectl exec -it` drops you in as
  yourself, not root, with read/write access to the NFS share.
- **Layered images** (CUDA, PyTorch_Docker): `Dockerfile`/`Dockerfile.template`
  build `FROM` a shared, pre-built `*-eidf-base` image instead of reinstalling
  CUDA/PyTorch/conda every time. Only whoever maintains that base runs
  `./build.sh <target> --base`.
- **[`build.sh`](build.sh)**: the **one** entrypoint, at the repo root, for
  every image. It reads a small `image.conf` descriptor from each folder, so
  adding a new image doesn't require editing the script. It only ever builds
  **locally** — it never runs `docker push`, it prints the command so you
  review and run it yourself.
  ```bash
  ./build.sh                   # interactive wizard: target, mode, uid/gid,
                               # registry — every answer has a default
  ./build.sh cuda --template   # group template with your uid/gid, tagged :<you>
  ./build.sh cuda              # your own CUDA/Dockerfile (write it first — it's gitignored)
  ./build.sh cuda --base       # (CUDA/PyTorch_Docker only) rebuild the shared base
  ./build.sh --list            # list available targets
  ```

You don't have to build anything to run a job: any published image works,
including public Docker Hub images and the shared `vllm-eidf:latest`.

## One-time setup

1. `docker login registry.eidf.ac.uk` (SAFE username + CLI Secret from your
   SAFE profile) — needed to **push** your own images. The CLI Secret
   expires; if `docker push` starts failing with an auth error, log in again.
2. Nothing else. **Pulling** already works out of the box: EIDF provisioned a
   read-only robot account for `eidf105` as a Secret already sitting in
   `eidf105ns` (`eidf105-ecir-read-robot`), which every job template
   references. Don't create or edit that Secret yourself.

## Checking your job's logs

Anything your job writes to **stdout/stderr** is visible live, without
touching the NFS:

```bash
kubectl -n eidf105ns logs -f <pod-name>        # follow live
kubectl -n eidf105ns logs <pod-name> --tail=200
```

or interactively: run [`kubmonitor eidf105ns`](https://github.com/vios-s/kubmonitor_cli),
arrow-key onto your pod and press **Enter** for a scrollable, auto-refreshing
log view (`u` shows GPU allocation per user).

To make sure your output actually shows up there:

- **Just `print()` / `logging` normally** — stdout is the pod log. Don't
  redirect everything into a file on the NFS or you'll be blind in
  `kubectl logs`; if you want a file too, `tee` it:
  `python train.py 2>&1 | tee /data/users/<you>/run.log`.
- The job templates set `PYTHONUNBUFFERED=1`, so Python output appears
  immediately (no need for `python -u` or `flush=True`).
- `tqdm` progress bars write to stderr and show up fine — but prefer a
  sensible update interval (`miniters`/`mininterval`) so the log isn't
  99% carriage returns.
- Crashed pod? `kubectl -n eidf105ns logs <pod-name> --previous` shows
  the logs of the previous attempt.

## `/data/users/<you>/` might not be your folder

The NFS share was populated over years with a mix of conventions — some
folders are the Unix username, some are a first name. Before pointing
`HF_HOME`/`TORCH_HOME`/checkpoints at it, `ls /data/users/` from a pod and
confirm you can write there (`touch /data/users/<name>/.write-test`). Writing
to the wrong folder doesn't loudly fail.

See [CONTRIBUTING.md](CONTRIBUTING.md) for building your own image on top of
the shared bases, adding a new image, pushing to Docker Hub if ECIR runs out
of space, and how robot accounts work in this project.
