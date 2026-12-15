ARG COOP_BASE_IMAGE=coop-box
# The image the release builds with (Dockerfile ELIXIR_IMAGE), so a job or review
# of Ryker's own repository builds and tests it with the release's toolchain.
ARG ELIXIR_IMAGE=hexpm/elixir:1.20.5-erlang-29.2-debian-bookworm-20261123-slim@sha256:87f6cbd472afca79152339b366435581745b558164a8346ea36bb1b01ed4f075

FROM ${ELIXIR_IMAGE} AS elixir

FROM ${COOP_BASE_IMAGE}

USER root
COPY ryker-ca.pem /usr/local/share/ca-certificates/ryker-ca.crt
RUN chmod 0644 /usr/local/share/ca-certificates/ryker-ca.crt \
 && update-ca-certificates

# Each package download is tried again, and what a build fetched stays in BuildKit's cache for the
# next build: neither cache is part of the image. On 2026-10-17 a tenant host on weak Wi-Fi fetched
# at a few KB/s, and every rebuild of this box started its packages over and gave up, so its worker
# could not move to a new Coop.
RUN rm -f /etc/apt/apt.conf.d/docker-clean \
 && printf '%s\n' 'Acquire::Retries "10";' 'Binary::apt::APT::Keep-Downloaded-Packages "true";' \
      >/etc/apt/apt.conf.d/90ryker-box-downloads

# Jobs use this shared toolchain directly or extend it with their project's
# Dockerfile. It carries tools that repository checks commonly need. On
# 2026-09-28 emisar's review gate failed eight browser tests with "no
# Chrome/Chromium found".
# Projects can create Python environments in the box. Check Debian's separate
# venv package during the build so a review can use it without installing tools.
RUN --mount=type=cache,target=/var/cache/apt,sharing=locked \
    --mount=type=cache,target=/var/lib/apt/lists,sharing=locked \
    apt-get update \
 && apt-get install -y --no-install-recommends chromium-headless-shell imagemagick libsctp1 python3-venv \
 && python3 -m venv /tmp/ryker-venv-check \
 && /tmp/ryker-venv-check/bin/python -m pip --version \
 && rm -rf /tmp/ryker-venv-check

# The PostgreSQL server compose.test.yml pins. Retained jobs without project
# runtime authority still need scripts/elixir-test.sh to start a private server.
# New jobs use their declared Compose test services beside the box.
# The signing key is checked against its digest (key B97B0AFCAA1A47F044F244A07FCC7D46ACCC4CF8).
RUN --mount=type=cache,target=/var/cache/apt,sharing=locked \
    --mount=type=cache,target=/var/lib/apt/lists,sharing=locked \
    install -d /usr/share/postgresql-common/pgdg \
 && curl -fsSL --retry 5 -o /usr/share/postgresql-common/pgdg/apt.postgresql.org.asc \
      https://www.postgresql.org/media/keys/ACCC4CF8.asc \
 && echo "0144068502a1eddd2a0280ede10ef607d1ec592ce819940991203941564e8e76  /usr/share/postgresql-common/pgdg/apt.postgresql.org.asc" \
      | sha256sum -c - \
 && . /etc/os-release \
 && echo "deb [signed-by=/usr/share/postgresql-common/pgdg/apt.postgresql.org.asc] https://apt.postgresql.org/pub/repos/apt ${VERSION_CODENAME:?}-pgdg main" \
      > /etc/apt/sources.list.d/pgdg.list \
 && apt-get update \
 && apt-get install -y --no-install-recommends postgresql-common \
 && sed -ri 's/^#?(create_main_cluster) .*$/\1 = false/' /etc/postgresql-common/createcluster.conf \
 && apt-get install -y --no-install-recommends postgresql-19 \
 && ln -s /usr/lib/postgresql/19/bin/initdb /usr/lib/postgresql/19/bin/pg_ctl /usr/local/bin/

COPY --from=elixir /usr/local/lib/erlang /usr/local/lib/erlang
COPY --from=elixir /usr/local/lib/elixir /usr/local/lib/elixir
RUN for tool in erl erlc escript epmd; do ln -s ../lib/erlang/bin/$tool /usr/local/bin/$tool; done \
 && for tool in elixir elixirc iex mix; do ln -s ../lib/elixir/bin/$tool /usr/local/bin/$tool; done

USER node
ENV NODE_EXTRA_CA_CERTS=/usr/local/share/ca-certificates/ryker-ca.crt
