#!/bin/sh
set -eu

url=${1:?model URL}
digest=${2:?model SHA-256}
destination=${3:?model destination}
partial=$destination.partial

# The model CDN can close a stream after writing part of the file. Keep those
# bytes so the next request starts at the saved offset.
attempt=1
until curl --http1.1 -fsSL --connect-timeout 20 --speed-limit 16384 --speed-time 30 \
  --continue-at - -o "$partial" "$url"; do
  if printf '%s  %s\n' "$digest" "$partial" | sha256sum --status -c -; then
    break
  fi
  [ "$attempt" -lt 5 ] || exit 1
  sleep "$attempt"
  attempt=$((attempt + 1))
done

printf '%s  %s\n' "$digest" "$partial" | sha256sum -c -
mv "$partial" "$destination"
