# shellcheck shell=sh
# Shared by local Mix commands and the release builder. The checksum is for
# the upstream escript verified against the release's Sigstore bundle.
# Mix otherwise prefers a rebar3 supplied by the surrounding environment.
unset MIX_REBAR3
rebar_version=3.28.1

install_rebar() {
  mix local.rebar rebar3 \
    "https://github.com/erlang/rebar3/releases/download/$rebar_version/rebar3" \
    --sha512 bbff4c0233d6239f0fc109358b149cb1b64a0d0fb33b743eecfb8682b3918d47984e3cb7a7da79731c4910c959f831a103aa20d7bd1058c1c508f1d1f9389b73 \
    --if-missing --force
}
