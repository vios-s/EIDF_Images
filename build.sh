#!/usr/bin/env bash
###############################################################################
# Unified entrypoint for every image in this repo (CUDA, PyTorch_Docker,
# vllm, ...).
#
# Usage:
#   ./build.sh                       # interactive wizard (asks everything,
#                                     # builds locally, prints the push command)
#   ./build.sh <target>               # non-interactive: just build the personal image
#   ./build.sh <target> --template    # non-interactive: build Dockerfile.template
#   ./build.sh <target> --base        # non-interactive: (shared-base targets) rebuild Dockerfile.base
#   ./build.sh --list                 # list available targets
#
# This script never runs `docker push` for you — it only ever builds locally
# and then prints the exact push command, so pushing to the shared registry
# is always something you explicitly run yourself.
#
# It does not write Kubernetes Job yaml any more: that is the eidf-job skill's
# job (vios-s/Vios-Research-Skills), which carries the group's job templates.
#
# Env vars (all optional, used as defaults you can still override
# interactively): USERNAME, USER_ID, GROUP_ID, REGISTRY, PROJECT,
# IMAGE (non-interactive mode only). PROJECT is the registry project (ECIR
# namespace) the image is pushed to.
#
# Adding a new target: create a new top-level folder with a Dockerfile and an
# `image.conf` (copy an existing one) — nothing in this script needs editing.
# See CONTRIBUTING.md.
###############################################################################
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")"

ask() {  # ask PROMPT DEFAULT -> prints the chosen value
  local prompt="$1" default="$2" reply
  read -r -p "${prompt} [${default}]: " reply || true
  echo "${reply:-$default}"
}

ask_valid() {  # ask_valid VAR PROMPT REGEX HINT -> re-asks until the answer matches
  # A re-ask loop must not be infinite: `ask` returns the (possibly empty)
  # default at EOF, so piping answers in — or closing stdin — would otherwise
  # spin forever instead of failing. Give up after a few tries.
  local var="$1" prompt="$2" pattern="$3" hint="$4" tries=0
  until [[ "${!var}" =~ $pattern ]]; do
    if [ "$tries" -ge 3 ]; then
      echo "error: '${!var}' is not a valid ${prompt,,}. ${hint}" >&2
      exit 1
    fi
    [ "$tries" -gt 0 ] || [ -n "${!var}" ] && echo "  ${hint}"
    printf -v "$var" '%s' "$(ask "$prompt" "")"
    tries=$((tries + 1))
  done
}

detect_group() {  # best-effort EIDF group code (eidfXXX) for this machine
  # Hardcoding eidf105 makes the registry-project default wrong for any other
  # EIDF group, even though EIDF naming is regular enough to read off the box.
  local code=""
  # Login VMs are named <group>-<team>.vms.os.eidf.epcc.ed.ac.uk
  code=$(hostname 2>/dev/null | grep -oE '^eidf[0-9]+' || true)
  # Otherwise the group's shared home directory.
  [ -n "$code" ] || code=$(ls -d /home/eidf[0-9]* 2>/dev/null | head -1 |
                           grep -oE 'eidf[0-9]+' || true)
  printf '%s' "$code"
}

confirm() {  # confirm PROMPT DEFAULT(y/n) -> exit status 0 = yes
  local prompt="$1" default="${2:-y}" reply
  read -r -p "${prompt} [${default}]: " reply || true
  reply="${reply:-$default}"
  [[ "$reply" =~ ^[Yy] ]]
}

ask_registry() {  # sets REGISTRY and PROJECT, validated
  echo "(ECIR full/out of quota? Enter docker.io as the registry host and your"
  echo " Docker Hub username as the project to push there instead — see"
  echo " CONTRIBUTING.md's \"Alternative: pushing to Docker Hub\" section.)"
  REGISTRY=$(ask "Registry host" "${REGISTRY:-registry.eidf.ac.uk}")
  # These only ever reach the image reference, and a malformed reference
  # builds fine and then fails much later as ImagePullBackOff on the
  # cluster. Catch it while we can still re-ask.
  ask_valid REGISTRY "Registry host" \
    '^[a-zA-Z0-9]([a-zA-Z0-9.-]*[a-zA-Z0-9])?(:[0-9]+)?$' \
    "A registry host is a hostname, optionally with :port."
  PROJECT=$(ask "Registry project" "${PROJECT:-$GROUP}")
  ask_valid PROJECT "Registry project" \
    '^[a-z0-9]+([._-][a-z0-9]+)*$' \
    "Registry paths are lowercase alphanumeric with '.', '_' or '-'."
}

# --- discover targets from */image.conf ----------------------------------------
declare -a TARGET_NAMES=()
declare -A TARGET_DIR=() TARGET_IMAGE_NAME=() TARGET_HAS_BASE=()
declare -A TARGET_BASE_IMAGE_NAME=() TARGET_HAS_TEMPLATE=() TARGET_DESCRIPTION=()

for conf in */image.conf; do
  [ -f "$conf" ] || continue
  TARGET="" IMAGE_NAME="" HAS_BASE=no BASE_IMAGE_NAME="" HAS_TEMPLATE=no DESCRIPTION=""
  # shellcheck disable=SC1090
  source "$conf"
  if [ -z "$TARGET" ]; then
    echo "warning: ${conf} has no TARGET=, skipping" >&2
    continue
  fi
  TARGET_NAMES+=("$TARGET")
  TARGET_DIR["$TARGET"]="$(dirname "$conf")"
  TARGET_IMAGE_NAME["$TARGET"]="$IMAGE_NAME"
  TARGET_HAS_BASE["$TARGET"]="$HAS_BASE"
  TARGET_BASE_IMAGE_NAME["$TARGET"]="$BASE_IMAGE_NAME"
  TARGET_HAS_TEMPLATE["$TARGET"]="$HAS_TEMPLATE"
  TARGET_DESCRIPTION["$TARGET"]="$DESCRIPTION"
done

list_targets() {
  echo "Available targets:"
  for t in "${TARGET_NAMES[@]}"; do
    printf "  %-10s %s\n" "$t" "${TARGET_DESCRIPTION[$t]}"
  done
}

if [ "${1:-}" = "--list" ] || [ "${1:-}" = "list" ] || [ "${1:-}" = "-h" ] || [ "${1:-}" = "--help" ]; then
  list_targets
  exit 0
fi

INTERACTIVE=0
if [ $# -eq 0 ]; then
  INTERACTIVE=1
  # IMAGE is a non-interactive-only override: an exported one must not
  # silently replace the target/registry/project the user picks below.
  IMAGE=""
  # --- interactive wizard -----------------------------------------------------
  echo "== EIDF image build wizard =="
  echo
  echo "Which image do you want to build?"
  select t in "${TARGET_NAMES[@]}"; do
    [ -n "$t" ] && TARGET="$t" && break
  done

  GROUP="$(detect_group)"
  if [ -n "$GROUP" ]; then
    echo
    echo "Detected EIDF group: ${GROUP} — press Enter to accept the defaults"
    echo "below, or type your own."
  else
    GROUP=eidf105
  fi

  echo
  declare -a MODE_OPTIONS=()
  # A personal Dockerfile is yours to write (CUDA/PyTorch_Docker gitignore it),
  # so a fresh clone has none — offering it would end in a docker error.
  [ -f "${TARGET_DIR[$TARGET]}/Dockerfile" ] && MODE_OPTIONS+=("personal — your own image (${TARGET_DIR[$TARGET]}/Dockerfile)")
  [ "${TARGET_HAS_TEMPLATE[$TARGET]}" = yes ] && MODE_OPTIONS+=("template — group template, tagged with your username")
  [ "${TARGET_HAS_BASE[$TARGET]}" = yes ] && MODE_OPTIONS+=("base — maintainer only: rebuild the shared base image")
  if [ "${#MODE_OPTIONS[@]}" -eq 0 ]; then
    echo "error: '${TARGET}' has nothing to build (no Dockerfile in ${TARGET_DIR[$TARGET]}/)." >&2
    exit 1
  fi
  MODE="${MODE_OPTIONS[0]%% *}"
  if [ "${#MODE_OPTIONS[@]}" -gt 1 ]; then
    echo "What do you want to build for '${TARGET}'?"
    select opt in "${MODE_OPTIONS[@]}"; do
      case "$opt" in
        personal*) MODE=personal ;;
        template*) MODE=template ;;
        base*)     MODE=base ;;
      esac
      [ -n "${opt:-}" ] && break
    done
  fi

  echo
  if [ "$MODE" = base ]; then
    # No user layer in a base image, so uid/gid never reach the build.
    USERNAME="${USERNAME:-$(id -un)}"; USER_ID="${USER_ID:-$(id -u)}"; GROUP_ID="${GROUP_ID:-$(id -g)}"
  else
    # Baked into the image as the non-root user, so files the pod writes to
    # the NFS share are owned by you.
    USERNAME=$(ask "Your username" "${USERNAME:-$(id -un)}")
    USER_ID=$(ask  "Your uid"      "${USER_ID:-$(id -u)}")
    GROUP_ID=$(ask "Your gid"      "${GROUP_ID:-$(id -g)}")
    ask_valid USER_ID  "Your uid" '^[0-9]+$' "It must be a number — find yours with \`id -u\`."
    ask_valid GROUP_ID "Your gid" '^[0-9]+$' "It must be a number — find yours with \`id -g\`."
  fi
  ask_registry
else
  # --- non-interactive: ./build.sh <target> [--template|--base] --------------
  TARGET="$1"; shift
  if [ -z "${TARGET_DIR[$TARGET]+x}" ]; then
    echo "Unknown target: ${TARGET}" >&2
    list_targets
    exit 1
  fi
  MODE=personal
  for arg in "$@"; do
    case "$arg" in
      --template) MODE=template ;;
      --base) MODE=base ;;
      *) echo "Unknown option: ${arg}" >&2; exit 1 ;;
    esac
  done
  if [ "$MODE" = base ] && [ "${TARGET_HAS_BASE[$TARGET]}" != yes ]; then
    echo "Target '${TARGET}' has no shared base image (no Dockerfile.base)." >&2
    exit 1
  fi
  if [ "$MODE" = template ] && [ "${TARGET_HAS_TEMPLATE[$TARGET]}" != yes ]; then
    echo "Target '${TARGET}' has no separate Dockerfile.template — its Dockerfile" >&2
    echo "already is the shared/group image. Just run: ./build.sh ${TARGET}" >&2
    exit 1
  fi
  if [ "$MODE" = personal ] && [ ! -f "${TARGET_DIR[$TARGET]}/Dockerfile" ]; then
    echo "No personal ${TARGET_DIR[$TARGET]}/Dockerfile (it is yours to write and is gitignored)." >&2
    [ "${TARGET_HAS_TEMPLATE[$TARGET]}" = yes ] && \
      echo "Build the group template instead: ./build.sh ${TARGET} --template" >&2
    exit 1
  fi
  REGISTRY="${REGISTRY:-registry.eidf.ac.uk}"
  PROJECT="${PROJECT:-eidf105}"
  USERNAME="${USERNAME:-$(id -un)}"
  USER_ID="${USER_ID:-$(id -u)}"
  GROUP_ID="${GROUP_ID:-$(id -g)}"
fi

DIR="${TARGET_DIR[$TARGET]}"
IMAGE_NAME="${TARGET_IMAGE_NAME[$TARGET]}"
case "$MODE" in
  base)     IMAGE="${IMAGE:-${REGISTRY}/${PROJECT}/${TARGET_BASE_IMAGE_NAME[$TARGET]}:latest}" ;;
  template) IMAGE="${IMAGE:-${REGISTRY}/${PROJECT}/${IMAGE_NAME}:${USERNAME}}" ;;
  personal) IMAGE="${IMAGE:-${REGISTRY}/${PROJECT}/${IMAGE_NAME}:latest}" ;;
esac

if [ "$INTERACTIVE" = 1 ]; then
  echo
  echo "About to build [${MODE}] for '${TARGET}':"
  echo "  image:  ${IMAGE}"
  [ "$MODE" != base ] && echo "  user:   ${USERNAME} (uid=${USER_ID}, gid=${GROUP_ID})"
  echo "  (this only builds locally — you push it yourself afterward)"
  echo
  if ! confirm "Proceed?" "y"; then
    echo "Aborted — nothing built."
    exit 0
  fi
fi

# --- build (never pushes) -----------------------------------------------------
cd "$DIR"
case "$MODE" in
  base)
    echo ">> [${TARGET}] Building ${IMAGE} from Dockerfile.base"
    docker build -f Dockerfile.base -t "${IMAGE}" .
    ;;
  template|personal)
    dockerfile=Dockerfile; [ "$MODE" = template ] && dockerfile=Dockerfile.template
    echo ">> [${TARGET}] Building ${IMAGE} for ${USERNAME} (uid=${USER_ID}, gid=${GROUP_ID}) from ${dockerfile}"
    docker build -f "$dockerfile" \
      --build-arg USERNAME="${USERNAME}" \
      --build-arg USER_ID="${USER_ID}" \
      --build-arg GROUP_ID="${GROUP_ID}" \
      -t "${IMAGE}" .
    ;;
esac
echo ">> Built ${IMAGE}"

# --- next steps: printed, never run automatically ------------------------------
echo
echo "== Next steps =="
echo "1. Push it (this script never does this for you):"
echo "     docker login ${REGISTRY}   # if not already logged in"
echo "     docker push ${IMAGE}"
if [ "$MODE" != base ]; then
  echo
  echo "2. Run it on the cluster: ask the eidf-job skill"
  echo "   (vios-s/Vios-Research-Skills) for a job yaml using image ${IMAGE}."
fi
