#!/bin/sh
set -eu

root=$(cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d "${TMPDIR:-/tmp}/ryker-whisper-download.XXXXXX")
trap 'rm -rf "$work"' EXIT

cat > "$work/curl" <<'SH'
#!/bin/sh
set -eu
resume=
output=
while [ "$#" -gt 0 ]; do
  case "$1" in
    --continue-at) resume=$2; shift ;;
    -o) output=$2; shift ;;
  esac
  shift
done
test "$resume" = -
test -n "$output"

if [ "${TRANSFER:-}" = corrupt ]; then
  printf 'different bytes' > "$output"
elif [ ! -f "$output" ]; then
  printf 'first ' > "$output"
  exit 18
else
  test "$(cat "$output")" = 'first '
  printf 'second' >> "$output"
fi
SH
chmod +x "$work/curl"
digest=$(printf 'first second' | sha256sum)
digest=${digest%% *}

download="$root/deploy/compose/models/download-whisper-model.sh"
PATH="$work:$PATH" sh "$download" https://example.invalid/model "$digest" "$work/model.bin"
test "$(cat "$work/model.bin")" = 'first second'
test ! -e "$work/model.bin.partial"

if TRANSFER=corrupt PATH="$work:$PATH" sh "$download" https://example.invalid/model "$digest" \
  "$work/corrupt.bin" > "$work/corrupt.log" 2>&1; then
  echo "An invalid model was installed." >&2
  exit 1
fi
test ! -e "$work/corrupt.bin"
grep -q FAILED "$work/corrupt.log"
echo "Whisper model downloads resume interrupted transfers and verify the complete file."
