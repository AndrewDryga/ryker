"""Boot one hardware-isolated Coop host from its own durable guest disk."""
import fcntl
import json
import os
from pathlib import Path
import re
import signal
import socket
import subprocess
import tempfile
import time
from uuid import UUID

ROOT = Path("/opt/worker")
STATE = Path("/state")
DNS_LABEL = r"[a-zA-Z0-9](?:[a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?"
GIB = 1024**3


def controller_environment(url):
    match = re.fullmatch(r"https://([a-zA-Z0-9.-]+)(?::([0-9]{1,5}))?/?", url)
    if match:
        host, port = match.groups()
        port = int(port) if port else 443
        if len(host) <= 253 and 1 <= port <= 65535 and all(
            re.fullmatch(DNS_LABEL, label) for label in host.split(".")
        ):
            return (
                f"RYKER_WORKER_CONTROLLER={url}\n"
                f"RYKER_WORKER_HOST={host}\n"
                f"RYKER_WORKER_PORT={port}\n"
            )
    raise SystemExit("Expected an HTTPS controller origin with a DNS hostname or IPv4 address")


def grow_disk(disk, target_gib):
    if target_gib <= 0:
        raise SystemExit("DATA_GIB must be positive")
    info = subprocess.check_output(["qemu-img", "info", "-f", "qcow2", "--output=json", disk])
    if json.loads(info)["virtual-size"] >= target_gib * GIB:
        return

    filesystem = os.statvfs(disk.parent)
    if filesystem.f_blocks * filesystem.f_frsize < target_gib * GIB:
        raise SystemExit(f"The backing filesystem is smaller than the requested {target_gib} GiB guest disk")
    subprocess.run(["qemu-img", "resize", "-f", "qcow2", disk, f"{target_gib}G"], check=True)


def main():
    volume_id = os.environ.get("RYKER_WORKER_VOLUME_ID")
    if volume_id is not None:
        # This identity is provisioned on the host volume, outside the image.
        # Missing mounts and replacement disks must stop before any file is created.
        marker = STATE / ".ryker-volume-id"
        try:
            if marker.is_symlink() or not marker.is_file() or marker.stat().st_size > 64:
                raise ValueError("missing marker")
            if UUID(marker.read_text().strip()) != UUID(volume_id):
                raise ValueError("different volume")
        except (ValueError, OSError) as error:
            raise SystemExit("Required worker backing volume is missing or has another identity") from error
    worker = os.environ["WORKER_ID"]
    if worker != worker.lower() or not re.fullmatch(DNS_LABEL, worker):
        raise SystemExit("WORKER_ID must be a lowercase DNS label")
    memory_mib = os.environ.get("GUEST_MEMORY_MIB", "8192")
    if not re.fullmatch(r"[1-9][0-9]{0,5}", memory_mib):
        raise SystemExit("GUEST_MEMORY_MIB must be a positive whole number of MiB")
    controller = controller_environment(os.environ["RYKER_WORKER_CONTROLLER"])
    key = Path("/secrets/operator.pub").read_text().strip()
    if not re.fullmatch(r"ssh-ed25519 [A-Za-z0-9+/]+=*( [^\r\n]+)?", key):
        raise SystemExit("Expected one operator Ed25519 public key")
    os.umask(0o077)
    # Keep the lock for the VM lifetime, including its shutdown.
    lock = (STATE / ".owner.lock").open("a+")
    fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
    identity = STATE / "worker-id"
    disk = STATE / "guest.qcow2"
    data_gib = int(os.environ["DATA_GIB"])
    if identity.exists():
        if identity.read_text().strip() != worker:
            raise SystemExit("Worker disk belongs to another identity")
    elif disk.exists():
        raise SystemExit("Existing worker disk has no identity")
    else:
        identity.write_text(worker + "\n")
    if disk.exists():
        grow_disk(disk, data_gib)
    else:
        if (STATE / "initialized").exists():
            raise SystemExit("Initialized worker lost its guest disk; restore it")
        temporary = STATE / "guest.new"
        subprocess.run(["qemu-img", "convert", "-O", "qcow2", ROOT / "debian.qcow2", temporary], check=True)
        grow_disk(temporary, data_gib)
        temporary.replace(disk)
    (STATE / "initialized").touch()

    with tempfile.TemporaryDirectory() as temp:
        work = Path(temp)
        (work / "meta-data").write_text(f"instance-id: {worker}\nlocal-hostname: {worker}\n")
        (work / "user-data").write_text((ROOT / "user-data").read_text())
        (work / "operator.pub").write_text(key + "\n")
        (work / "controller.env").write_text(controller)
        subprocess.run(["genisoimage", "-quiet", "-V", "cidata", "-J", "-r", "-o", "seed.iso",
                        "meta-data", "user-data", "operator.pub", "controller.env"], cwd=work, check=True)
        qmp = work / "qmp"
        vm = subprocess.Popen([
            "qemu-system-x86_64", "-machine", "q35,accel=kvm", "-cpu", "host", "-smp", "4",
            "-m", memory_mib, "-display", "none", "-monitor", "none", "-serial", "stdio",
            "-qmp", f"unix:{qmp},server=on,wait=off", "-no-reboot",
            "-drive", f"file={disk},format=qcow2,if=virtio,cache=none,discard=unmap",
            "-drive", f"file={work}/seed.iso,format=raw,if=virtio,readonly=on",
            "-drive", f"file={ROOT}/tools.iso,format=raw,if=virtio,readonly=on",
            "-netdev", "user,id=guest,ipv6=off,hostfwd=tcp:127.0.0.1:2222-:22",
            "-device", "virtio-net-pci,netdev=guest",
        ], stdin=subprocess.DEVNULL)
        stopping = False

        def stop(_signal, _frame):
            nonlocal stopping
            stopping = True

        signal.signal(signal.SIGTERM, stop)
        signal.signal(signal.SIGINT, stop)
        while vm.poll() is None:
            if stopping:
                with socket.socket(socket.AF_UNIX) as control:
                    control.settimeout(5)
                    control.connect(str(qmp))
                    reader = control.makefile("rb")
                    reader.readline()
                    for command in ["qmp_capabilities", "system_powerdown"]:
                        control.sendall(json.dumps({"execute": command}).encode() + b"\n")
                        while True:
                            response = json.loads(reader.readline())
                            if "error" in response:
                                raise RuntimeError(response["error"])
                            if "return" in response:
                                break
                break
            time.sleep(0.5)
        return vm.wait()


if __name__ == "__main__":
    raise SystemExit(main())
