# Releasing Ryker

Ryker releases are public, tag-driven GitHub Releases. The signed artifact is the self-contained
Linux amd64 Elixir release archive: the compiled release the image runs, with its license, published
so anyone can check what a version is. Installing builds from a checkout of the tag
([`operations.md`](operations.md), "Upgrade"); the archive carries no install kit. The workflow
builds and structurally checks it in a job without signing rights, then a separate job signs
`checksums.txt` through GitHub OIDC and cosign, records build provenance and publishes the
finalized changelog section.

The same workflow builds Linux amd64 controller and Coop VM images at the release tag and checks
them before handing them to the publisher. The protected publish job pushes the images to
`ghcr.io/andrewdryga/ryker` and `ghcr.io/andrewdryga/ryker-worker-vm`, attests both digests, and
includes their digest references in `container-images.txt`. Use those references when deploying.

Pushing a version tag is the release-publication boundary. All release preparation before that
push is reversible without rewriting a published release.

## Controller updates between releases

For an installation that needs an untagged controller update, run
[`Controller snapshot`](../.github/workflows/controller-snapshot.yml) on `main`.
Use the same source as every other installation. Keep optional features such as
[operator access](operator-api.md) disabled by leaving their grants unset.

```bash
gh workflow run controller-snapshot.yml --ref main
```

The workflow builds only the Linux amd64 controller. It checks the embedded version
and waits for the latest push CI run on that exact commit to pass. The release
environment publishes the image once as `0.1.0-g<full commit>`. It leaves the worker
image, release tags and running installations alone.

Copy the full commit from the run and the image reference with its digest from the
job summary. Set `SHA` and `IMAGE` to those values and verify them before changing
the installation's controller pin.

```bash
gh attestation verify "oci://$IMAGE" --repo AndrewDryga/ryker \
  --signer-workflow AndrewDryga/ryker/.github/workflows/controller-snapshot.yml \
  --source-ref refs/heads/main --source-digest "$SHA" --deny-self-hosted-runners
```

After deployment, check that both `/healthz` and `/readyz` return 200 with
`x-ryker-version` equal to `0.1.0-g$SHA`. Check that both the worker identities and
their running versions match the pre-deployment inventory.

## Release checks

Local release checks require the Erlang and Elixir versions from `.tool-versions` and ShellCheck.

The runtime is pinned in three places that move together: `.tool-versions`, the Dockerfile's
digest-pinned `hexpm/elixir` builder, and `deploy/compose/coop/Box.Dockerfile`. The Dockerfile's
Debian stages name the snapshot that builder was made on, and
`test/ryker/compose_distribution_test.exs` holds all of them to one version. Package scanners
never see the Erlang runtime or Elixir itself, so `scripts/runtime-releases.sh` fails while a
newer patch of the pinned Erlang/OTP major or Elixir minor is out, and the scheduled Runtime
releases workflow runs it every day. Ryker ran OTP 28.4.1 while 46 advisories were fixed after
it, two of them TLS clients that skipped the server certificate check (bumped 2026-10-08).

The bundled worker copies `Box.Dockerfile` into its own image, and builds the box Ryker's own
repository runs `make dev-check` in from that copy. So a bump reaches the box only with the next
worker image, from `scripts/compose.sh worker-upgrade` ([`operations.md`](operations.md),
"Upgrade"); until then
`scripts/elixir-mix.sh` in the box refuses the older Elixir, and a review of Ryker's repository
fails its gate.

Commit first, then prove the exact Elixir artifact without touching the running deployment:

```bash
make elixir-release-check
```

The release identity is the semantic tag for a public release and otherwise the exact Git commit.
The check builds the archive, verifies it against its trusted digest before listing or extracting
it, requires safe paths, the executable, every migration in the tree and the license
`release-assets.txt` names, refuses development dependencies and eval-only modules (anything built from
`evals/`), and starts the archive to load its migration module, `Ryker.Release`.
`make release-dist` then lays the archive and its checksum manifest out under `dist/` the way
CI publishes them. Production deployment is the Docker Compose project described in
[`operations.md`](operations.md); durable recovery is in PostgreSQL, not in canary/promote
metadata. CI runs the full gate's parts as parallel jobs on a clean runner for every push to
`main`, and the release workflow takes that result for the tagged commit instead of running the
gate again.

## Repository setup

Before the first release:

1. create `AndrewDryga/ryker` and configure this checkout's `origin`;
2. enable GitHub private vulnerability reporting;
3. protect `main`, require every CI job (`static`, `tests`, `eval-replay`, `retention` and
   `release-snapshot`), require current branches,
   and block force pushes and branch deletion;
4. add a tag ruleset for `v*` that restricts tag creation and deletion to release maintainers;
5. create a protected `release` environment with required reviewers and no deployment branches
   except protected branches and `v*` tags;
6. restrict allowed Actions to GitHub-authored actions and the SHA-pinned third-party actions in
   the workflows, and require approval for first-time external contributors;
7. keep the default Actions token read-only; the release job declares its narrow write and OIDC
   permissions itself;
8. after first publication, make both GHCR packages public so operators can pull the images
   anonymously. Package visibility is managed in GitHub Packages.

Ryker has no automatic production deployment. The continuous-delivery boundary publishes
verified service artifacts; an operator explicitly installs and configures them on the target
host.

## Prepare

1. Work from a clean `main` that is not behind `origin/main`.
2. Run `make release-check`. It executes the complete gate, then builds and inspects the exact
   unsigned Elixir release archive.
3. Refuse a no-op release. Compare the latest version tag to `main`; if only documentation or the
   changelog changed, attribute those notes to the existing release instead of cutting a
   byte-identical archive.
4. Treat the `## Unreleased` entries as the release scope. Replace placeholders and ensure they
   describe user-visible behavior rather than commit history.

## Finalize

1. Choose semantic version `X.Y.Z`: new functionality is a minor bump, fixes and hardening are a
   patch bump, and incompatible behavior is a major bump. An explicitly requested version wins.
2. Rename the top `## Unreleased` heading to `## X.Y.Z`; keep it as the first changelog section.
3. Commit only that finalization, then create an annotated tag on the commit:

   ```bash
   git tag -a vX.Y.Z -m vX.Y.Z
   ```

4. Add a fresh empty `## Unreleased` section above `## X.Y.Z` in a later commit. The workflow
   requires the tagged commit to remain reachable from protected `origin/main`.

The workflow rejects a non-semantic tag, a lightweight tag, a changelog heading that does not
match the tag, or empty release notes.

## Publish

Show the version and release summary and obtain explicit confirmation before pushing. Publication
is intentionally two commands:

```bash
git push origin main
git push origin vX.Y.Z
```

Watch `.github/workflows/release.yml` to completion, then confirm the GitHub Release contains the
assets below. The workflow first finds CI's run for the tagged commit's push to `main`, waiting while
it runs: a green run stands in for the gate, a red one refuses the release, and only when no run
finished (a later push cancels the one before it) does the workflow run CI itself. It contains:

- `ryker_X.Y.Z_elixir_linux_amd64.tar.gz`;
- `checksums.txt`;
- `checksums.txt.bundle`
- `container-images.txt` with the two published OCI image digests.

The workflow smoke-tests its local artifacts before creating the draft, records provenance, and
only then makes the release public.

To verify the Elixir archive, put it and the checksum files in one directory and run
`scripts/check-release.sh DIRECTORY vX.Y.Z` from this repository. It verifies the OIDC-signed
manifest with cosign and the archive's checksum before the archive is listed, extracted, or
executed. It ends by starting the archive, so it runs on Linux amd64, the one
platform the archive is built for. Attestations are not release assets; `gh attestation verify --repo AndrewDryga/ryker`
checks the GitHub-hosted build provenance separately.

## Failure policy

If the workflow fails before a release is published, inspect and delete any incomplete draft before
retrying. Fix the cause and replace the unpublished tag only after confirming no public asset
exists. Once any release is public, never rewrite its tag or assets; correct it with a new patch
release.

## Deploying the Coop VM image

The worker image needs a Linux amd64 host with KVM. Give the container read/write access to
`/dev/kvm`, a durable directory at `/state` owned by UID 1000 and group 993, and one operator
Ed25519 public key mounted at `/secrets/operator.pub`. The SSH port is bound to loopback at 2222
inside the container. Keep a separate state directory for each worker.

For workers on a dedicated disk, configure the host to mount that filesystem by UUID
before the worker service (on systemd, use `RequiresMountsFor=` on the host unit).
Give the container a bind mount with an existing source path; Docker
`--mount type=bind,src=...,dst=/state` refuses a missing source. Give each worker
directory a unique marker once, while the correct volume is mounted. For example,
with `WORKER_STATE` set to that worker's directory:

```bash
findmnt --target "$WORKER_STATE" --output TARGET,SOURCE,UUID
(set -C; uuidgen > "$WORKER_STATE/.ryker-volume-id")
cat "$WORKER_STATE/.ryker-volume-id"
```

Store that UUID in the deployment as `RYKER_WORKER_VOLUME_ID`, independently of
the disk, and ensure UID 1000 can read the marker. At every start the VM launcher
checks the marker before writing a lock, identity, or guest image. A missing mount,
empty directory, or another worker's disk leaves startup refused. Restore a lost
guest and its marker from an authorized backup, or enroll a replacement as a
new worker. The marker identifies the provisioned state directory; the host UUID
mount selects its physical filesystem. The [storage recovery drill](worker-storage-recovery.md)
covers loss of the worker between saved checkpoints.

Set `WORKER_ID` to a stable lowercase DNS label, `DATA_GIB` to the virtual disk size in GiB,
and `RYKER_WORKER_CONTROLLER` to the controller's HTTPS origin. To grow an existing guest, expand
the backing filesystem first, increase `DATA_GIB`, then restart its worker.
`GUEST_MEMORY_MIB` defaults to 8192. Increase the container's memory allowance
along with the guest, leaving room for QEMU. The guest's trim timer returns
unused disk blocks to the backing filesystem. The launcher keeps
larger disks at their existing size if an older setting is restored. The guest firewall permits
private traffic to the addresses and TCP port of that origin. Copy the controller's public fleet
CA to `/var/lib/coop/worker-ca.pem` inside the guest and put its one-time enrollment token at
`/var/lib/coop/enroll-token`. In the controller, open Settings → Models and import the model
account from its signed-in Coop. The guest stores its worker identity. The controller holds
the provider login and gives the worker temporary access for each job.

For a local build before the Coop commit is published, pass
`--build-context coop-upstream=/path/to/bare-coop.git` when building the worker Dockerfile.
It checks the same pinned commit as the release build.
