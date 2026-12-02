#!/usr/bin/env bash
# Keep Docker and the disk preflight on the host. Only the model recipes and
# image labels cross stdin to the private Elixir process in the release image.
set -euo pipefail
umask 077
env_file=${1:?compose.env required}
root=$(cd "$(dirname "$0")/.." && pwd)
cd "$root"
# shellcheck source=scripts/compose-lifecycle.sh
. "$root/scripts/compose-lifecycle.sh"
compose=(docker compose --env-file "$env_file")
if [[ $# == 2 ]]; then compose+=(--file "$2"); fi
tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT

fail() {
  echo "Model services: $1" >&2
  exit 1
}
compose_read() {
  within_deadline 20 "${compose[@]}" "$@" 2>/dev/null
}
image_label() {
  within_deadline 20 docker image inspect "$1" --format '{{ index .Config.Labels "dev.emisar.ryker.model-build" }}' 2>/dev/null
}

# Compose leaves removed services running. Retire only Ryker's old Qwen
# container on this project, leaving unrelated orphans and images alone.
retire_bundled_routing() {
  local project old container old_image
  project=$(compose_read ps --format '{{.Project}}' ryker) || return 1
  [[ -n $project ]] || return 0
  old=$(within_deadline 20 docker ps --all --quiet --filter "label=com.docker.compose.project=$project" \
    --filter label=com.docker.compose.service=routing-model --filter label=com.docker.compose.oneoff=False) || return 1
  while IFS= read -r container; do
    [[ -n $container ]] || continue
    old_image=$(within_deadline 20 docker inspect --format '{{.Config.Image}}' "$container") || return 1
    [[ $old_image == ryker-routing-model:local ]] || continue
    within_deadline 45 docker stop "$container" >/dev/null || return 1
    within_deadline 20 docker rm "$container" >/dev/null || return 1
    echo "Retired the bundled routing model."
  done <<<"$old"
  return 0
}

status=0
if ! retire_bundled_routing; then
  echo "Could not retire the former bundled routing container. Check the installation's Docker service." >&2
  status=1
fi

enabled=$(compose_read config --services) || fail "could not read the Compose services"
models=()
images=()
for name in whisper whisper-detect embeddings; do
  if grep -Fxq "$name" <<<"$enabled"; then
    image=$(compose_read config --images "$name") || fail "could not read the $name image"
    [[ $image =~ ^[a-zA-Z0-9_.:/@-]+$ ]] || fail "unexpected image for $name"
    models+=("$name")
    images+=("$image")
    printf '%s\t%s\n' "$image" "$(image_label "$image" || true)" >>"$tmp/images"
  fi
done
((${#models[@]})) || exit "$status"
printf '%s\n' "${models[@]}" >"$tmp/enabled"
mkdir -p "$tmp/deploy/compose"
cp -R "$root/deploy/compose/models" "$tmp/deploy/compose/"
cp "$root/scripts/model-builds.exs" "$tmp/"
if [[ -f $root/.dockerignore ]]; then cp "$root/.dockerignore" "$tmp/"; fi
compose_read config --format json --no-path-resolution "${models[@]}" >"$tmp/compose.json" || fail "could not read the model recipes"
release_image=${RYKER_IMAGE:-$(compose_env_value RYKER_IMAGE "$env_file")}
# Tar to stdin also works with remote Docker contexts and unshared host temp directories.
inputs=(enabled images compose.json model-builds.exs deploy)
if [[ -f $tmp/.dockerignore ]]; then inputs+=(.dockerignore); fi
# shellcheck disable=SC2016 # The release image resolves its own Elixir executable and library paths.
if ! tar -C "$tmp" -cf - "${inputs[@]}" | within_deadline 45 docker run --rm -i --pull=never --network none \
  --read-only --tmpfs /tmp --entrypoint sh "${release_image:-ryker:local}" -ec '
    mkdir /tmp/plan
    tar -xf - -C /tmp/plan
    set -- /opt/ryker/releases/*/elixir
    tool=$1
    PATH="$(echo /opt/ryker/erts-*/bin):$PATH"
    export PATH
    exec "$tool" --boot "${tool%/*}/start_clean" --boot-var RELEASE_LIB /opt/ryker/lib \
      -pa "/opt/ryker/lib/*/ebin" -r /tmp/plan/model-builds.exs -e "Ryker.ModelBuilds.print_plan!(\"/tmp/plan\")"
  ' 2>/dev/null >"$tmp/plan"; then
  fail "could not read the model build plan"
fi

# Validate the entire plan before issuing any Docker build or service change.
index=0
while IFS=$'\t' read -r action name digest extra; do
  [[ $index -lt ${#models[@]} && $name == "${models[$index]}" && -z $extra ]] || fail "unexpected model in the plan"
  case $action in
    build|reuse) [[ $digest =~ ^[0-9a-f]{64}$ ]] || fail "invalid model build label" ;;
    error) [[ -z $digest ]] || fail "invalid model error" ;;
    *) fail "invalid model action" ;;
  esac
  index=$((index + 1))
done <"$tmp/plan"
[[ $index -eq ${#models[@]} ]] || fail "incomplete model build plan"

start_model() {
  local action=$1 name=$2 image=$3 expected=$4
  case $action in
    build)
      within_deadline 60 python3 "$root/scripts/storage_maintenance.py" --prepare-build --env-file "$env_file" || return 1
      RYKER_MODEL_BUILD_ID="$expected" within_deadline 1800 "${compose[@]}" build "$name" >/dev/null 2>&1 || return 1
      [[ $(image_label "$image") == "$expected" ]] || return 1
      echo "Built $name for its current model inputs."
      ;;
    reuse) echo "Reusing $name; its model inputs are unchanged." ;;
    *) return 1 ;;
  esac
  within_deadline 240 "${compose[@]}" up --detach --no-build --no-deps --wait --wait-timeout 180 "$name" >/dev/null 2>&1
}

index=0
while IFS=$'\t' read -r action name expected; do
  if ! start_model "$action" "$name" "${images[$index]}" "$expected"; then
    echo "$name could not be qualified or started. Inspect its logs and storage before retrying." >&2
    status=1
  fi
  index=$((index + 1))
done <"$tmp/plan"
exit "$status"
