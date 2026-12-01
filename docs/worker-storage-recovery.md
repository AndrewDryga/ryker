# Worker disk writes and recovery

## Record write volume off-host

Run the Prometheus diskstats collector on the **physical Mac or Linux host**. Its
`node_disk_written_bytes_total` counter measures bytes the OS issued to a device.
A collector inside a worker VM sees the guest disk. SSD firmware may write more bytes
internally. When the device exposes NVMe SMART data, smartctl_exporter also reports
its lifetime host writes, percentage of rated endurance used, and media errors.
A USB enclosure can hide these readings. Leave unavailable readings absent.
See the [node_exporter collectors](https://github.com/prometheus/node_exporter#collectors)
and [smartctl_exporter](https://github.com/prometheus-community/smartctl_exporter).

1. Identify the whole physical drive holding the worker data and its exporter device
   label. On Linux, follow the mount device through `lsblk` to the physical disk.
   On macOS, `diskutil apfs list` maps an APFS volume to its physical store, and
   `diskutil list physical` lists whole drives. Inspect the diskstats and SMART
   endpoints independently. A Linux NVMe namespace can appear as `nvme0n1` in
   diskstats and its controller as `nvme0` in SMART.
2. On a **different host**, add the jobs and rule file from the
   [Prometheus example](../deploy/monitoring/worker-storage.yml) to the site's
   monitoring configuration. Set the exporter addresses, the two exact
   `os_device` labels, a host alias and an opaque `storage_id` for this installation
   of the drive. Recheck device mapping after a reboot and assign a new storage ID
   on replacement. On Macs with two drives, add targets for the internal disk as
   well to see writes that remain there. The examples retain a small allowlist of
   metrics and labels. Restrict the exporter endpoints to the monitoring network
   and configure the site's existing transport authentication. Remove the SMART job
   when unavailable. Use the site's existing Alertmanager routing for
   `RykerWorkerDiskCounterMissing`.
3. Validate the configuration and counter selection from the collector. Compare both
   drives during a quiet interval and a known worker build. Record the workload,
   worker revision, and SSD counters with the measurement. The numbers include
   unrelated writes on a shared host.

```sh
promtool check config deploy/monitoring/worker-storage.yml
promtool test rules deploy/monitoring/worker-storage.test.yml
```

Useful PromQL queries per host and drive:

```promql
increase(node_disk_written_bytes_total{job="ryker-worker-disk"}[24h]) / 1e9
ryker:worker_disk_written_bytes:rate5m
smartctl_device_percentage_used{job="ryker-worker-smart"}
smartctl_device_media_errors{job="ryker-worker-smart"}
```

The first query estimates decimal GB written over a day. Check scrape coverage,
especially around restarts. Missing measurements leave gaps. For a controlled
batch, count distinct successfully completed jobs from the batch receipts on the
measured host and divide writes over the same interval by that count. Report idle
writes separately and leave bytes per job undefined for an empty batch. The
controller's `ryker_work_total{status="settled"}` counts currently retained turns,
which can be pruned. Coop's staging benchmark measures a single stage and workspace
creation separately and can attribute their writes directly. Writable workspaces
can share file data by copy-on-write when the filesystem **inside the worker**
supports it. On Docker or KVM, check the volume holding Coop state in the Linux
guest. The host filesystem holding the VM image is a separate layer. Workers on
a filesystem without file cloning still reuse unchanged files across immutable
stages and perform a regular Git checkout for writable jobs.

## Rehearse loss of a worker and its controller disk

Use a **disposable installation with its own test repository, integrations and
Docker engine**. Rehearsing from a real backup requires an isolated recovery
network and control over outbound delivery, workers, and job credentials. Restore
starts Ryker and resumes durable queues. The archive includes installation keys,
configuration and a database dump. Encrypt the complete archive when storing it
off-host, and keep the decryption key separately. Retain the matching controller
image and source revision alongside the archive. Locally built images need an
off-host copy to restore after disk loss.

1. On the drill installation, use a writable job to commit a known change and
   write `marker.txt` in the job’s task artifacts directory. Record its SHA-256
   independently. Choose a workflow with a subsequent turn on the same request
   so recovery can exercise continuation. Use `scripts/compose.sh fleet-show "$job"` to record its saved
   checkpoint reference, commit and placement generation. Export the marker with
   `scripts/compose.sh fleet-artifacts "$job" "$results" marker.txt` and verify
   the bytes against the recorded digest. Begin the drill only after the controller
   has acknowledged the checkpoint.
2. Take `scripts/compose.sh backup --controller-only` and transfer the encrypted
   archive to independent storage. Record when the backup completed and its digest.
   Keep at least one previously verified backup in the external destination.
   The local helper retains one rolling archive. Stop the drill installation,
   including the old worker, leaving its disks intact and offline. Start the recovery
   timer when the original host becomes unavailable.
3. On a fresh, isolated Docker engine with the matching images available,
   check out the recorded release. Decrypt the archive into an owner-only directory
   and verify its digest. Run `scripts/compose.sh restore "$archive" --controller-only`
   following the [restore procedure](operations.md#backup-and-restore).
   Restore deliberately fences the old worker certificates and placements.
   Once the restored controller serves the archived version, enroll a replacement
   worker using a new identity and disk. Use the [worker provisioning
   instructions](releasing.md#deploying-the-coop-vm-image). Verify its heartbeat and
   release its admission hold if one is present. Confirm the controller is ready
   and accepts the replacement worker.
4. With the old disks still offline, export the job artifact again and compare its
   SHA-256. Resume the same request through its normal continuation or the recovery
   action on its timeline when blocked. Have the replacement read the saved file
   and produce a **new** checked result. Capture its worker identity, the session
   generation, the restored commit and the new result from the job events. Record
   the time until the first successful continuation. A recovered file and a completed
   continuation are distinct acceptance checks.

With `$job`, `$checkpoint` and `$marker_sha256` recorded before the failure,
the file check in step 4 can be run without either worker disk:

```sh
(
  set -eu
  results=$(mktemp -d)
  receipt=$(scripts/compose.sh fleet-artifacts "$job" "$results" marker.txt)
  test "$(printf '%s' "$receipt" | jq -er '.checkpoint')" = "$checkpoint"
  recovered=$(printf '%s' "$receipt" | jq -er '.directory')
  actual=$(shasum -a 256 < "$recovered/marker.txt")
  test "${actual%% *}" = "$marker_sha256"
)
```

The recovery point is the latest controller-acknowledged checkpoint **included in
the restored backup**. A later checkpoint on the lost controller, uncheckpointed worker
edits and worker service-volume data can all be lost. Record the time from the
saved checkpoint to the simulated failure alongside the recovery duration.

Two local tests exercise the underlying contracts. The lifecycle test uses a fake
Docker engine and the real backup and restore scripts. The failover test uses the test
database and the fleet protocol to deliver the exact encrypted checkpoint to a new worker.

```sh
scripts/deploy_test.sh
scripts/elixir-test.sh test/ryker/coop_fleet/failover_end_to_end_test.exs
```
