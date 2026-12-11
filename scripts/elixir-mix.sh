#!/bin/bash
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)

# The toolchain is pinned in .tool-versions. A newer Homebrew Elixir ahead of
# the asdf shims on PATH once produced twenty-two false type warnings under
# --warnings-as-errors and invalidated _build for a full rebuild, so the shims
# are preferred when present and any mismatch is refused before mix runs.
if [[ -d "$HOME/.config/asdf/shims" ]]; then
  export PATH="$HOME/.config/asdf/shims:$PATH"
fi

pinned_elixir=$(awk '$1 == "elixir" { print $2 }' "$root/.tool-versions")
running_elixir=$(elixir --short-version 2>/dev/null || true)

if [[ -z $running_elixir || $pinned_elixir != "$running_elixir"* ]]; then
  echo "elixir '$running_elixir' on PATH does not match .tool-versions ($pinned_elixir)" >&2
  exit 1
fi

# Keep the host and Docker build on the same tested Hex release.
hex_version=2.8.0
# shellcheck source=scripts/install-rebar.sh
. "$root/scripts/install-rebar.sh"

# Share the download cache across gates. Keep archives apart by Elixir version:
# a Hex archive installed by Elixir 1.20 can call functions absent in 1.19.
elixir_home=${RYKER_ELIXIR_HOME:-$root/.elixir}
export HEX_HOME=$elixir_home/hex
export MIX_HOME=$elixir_home/mix-$pinned_elixir-hex-$hex_version-rebar-$rebar_version

if [[ ! -d "$MIX_HOME/archives/hex-$hex_version" ]]; then
  mix local.hex "$hex_version" --force >/dev/null
fi

install_rebar >/dev/null

cd "$root"

required_dependencies=(bandit ecto_sql finch jason postgrex phoenix phoenix_html phoenix_live_view)
if [[ ${MIX_ENV:-dev} != prod ]]; then
  required_dependencies+=(credo)
fi
if [[ ${MIX_ENV:-dev} == test ]]; then
  required_dependencies+=(jsv lazy_html)
fi

for dependency in "${required_dependencies[@]}"; do
  if [[ ! -d "${MIX_DEPS_PATH:-$root/deps}/$dependency" ]]; then
    mix deps.get --only "${MIX_ENV:-dev}" --check-locked >/dev/null
    break
  fi
done

exec mix "$@"
