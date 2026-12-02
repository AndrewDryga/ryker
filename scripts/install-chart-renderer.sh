#!/bin/sh
# Install the same upstream executable in the release and the native chart tests.
set -eu
destination=${1:?usage: install-chart-renderer.sh OUTPUT}
case "$(uname -s)-$(uname -m)" in
  Linux-x86_64) asset=linux-64; digest=f557637a159c7510a1486e1e41a86c3919abd71c18abc0826b499c76c712aa53 ;;
  Linux-aarch64) asset=linux-aarch64; digest=99a5f96436efbb46fa469b88c28c9c9d864c02c283f18c38fd2b730eeb0ea320 ;;
  Darwin-arm64) asset=osx-arm64; digest=794a4182f3717a4730eb0dc8c08f290880a6a56c010f7335e32ceda7a1a3178e ;;
  Darwin-x86_64) asset=osx-64; digest=16c3e64b41fa80dbab219efe1eeb88700cf1ae421c566dbf799f17ecf9ea1084 ;;
  *) echo "Unsupported chart renderer platform: $(uname -sm)" >&2; exit 1 ;;
esac
mkdir -p "$(dirname "$destination")"
work=$(mktemp -d "$(dirname "$destination")/.vl-convert.XXXXXX")
trap 'rm -rf "$work"' EXIT
curl -fsSL --retry 3 -o "$work/archive" "https://github.com/vega/vl-convert/releases/download/v1.9.0/vl-convert_$asset.zip"
(cd "$work" && if command -v sha256sum >/dev/null; then
  echo "$digest  archive" | sha256sum -c -
else
  echo "$digest  archive" | shasum -a 256 -c -
fi)
unzip -p "$work/archive" bin/vl-convert > "$work/vl-convert"
chmod 0755 "$work/vl-convert"
# Older Linux development hosts (including the Docker-less amd64 Bookworm
# worker) can run the same binary with a private loader. Keep it in the
# platform cache; neither system libraries nor the controller need it.
if [ "${2:-}" = --host ] && [ "$(uname -s)" = Linux ] &&
   ! "$work/vl-convert" --version >/dev/null 2>&1; then
  case "$asset" in
    linux-64)
      package=2814165ecd61dee3d64ca4dedfbe47fc9da5e3d1
      checksum=b59b0625cd1a791375d40dab23a4d5d3d0641e3d0a773501becdc3725b7f99cf
      library=x86_64-linux-gnu
      loader=ld-linux-x86-64.so.2 ;;
    linux-aarch64)
      package=0211eeeed5b5ca90c8c47ed06e22e557a82795d2
      checksum=0966fc3da1a26cc57647c68b5736f791b6e7eb498173a7993f63b6c89b4ed4f5
      library=aarch64-linux-gnu
      loader=ld-linux-aarch64.so.1 ;;
  esac
  compat=vl-convert-1.9.0-glibc-2.41-deb13u5
  curl -fsSL --retry 3 -o "$work/libc6.deb" "https://snapshot.debian.org/file/$package"
  (cd "$work" && echo "$checksum  libc6.deb" | sha256sum -c -)
  mkdir "$work/$compat"
  ar p "$work/libc6.deb" data.tar.xz | tar -xJf - -C "$work/$compat"
  mv "$work/vl-convert" "$work/$compat/vl-convert"
  compat_dir=$(dirname "$destination")/$compat
  mv -T "$work/$compat" "$compat_dir" 2>/dev/null || test -x "$compat_dir/vl-convert"
  cat > "$work/vl-convert" <<SH
#!/bin/sh
root=\$(dirname "\$0")/$compat
lib=\$root/usr/lib/$library
exec "\$lib/$loader" --library-path "\$lib" "\$root/vl-convert" "\$@"
SH
  chmod 0755 "$work/vl-convert"
  "$compat_dir/usr/lib/$library/$loader" \
    --library-path "$compat_dir/usr/lib/$library" "$compat_dir/vl-convert" --version >/dev/null
fi
mv "$work/vl-convert" "$destination"
