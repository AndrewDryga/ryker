"""Check the connection settings shared by the guest connector and firewall."""

import unittest
from pathlib import Path
from tempfile import TemporaryDirectory
from types import SimpleNamespace
from unittest.mock import call, patch

import launch
from launch import controller_environment


class BootOrderTest(unittest.TestCase):
    # A reused disk enabled both services before refreshing their binaries.
    def test_connect_and_docker_wait_for_the_current_boots_tools(self):
        guest = Path(__file__).parent / "guest"
        for name in ("docker.service", "coop-worker.service"):
            unit = (guest / name).read_text().splitlines()
            for key in ("After=", "Requires="):
                dependencies = [dep for line in unit if line.startswith(key)
                                for dep in line[len(key):].split()]
                self.assertIn("coop-prepare.service", dependencies, name)
        prepare = (guest / "prepare.sh").read_text()
        self.assertIn("systemctl start --no-block coop-worker", prepare)
        self.assertNotIn("enable --now docker", prepare)


class ControllerSettingsTest(unittest.TestCase):
    def test_private_gateway_uses_the_deployed_host_and_port(self):
        self.assertEqual(
            controller_environment("https://fleet.internal:4322"),
            "RYKER_WORKER_CONTROLLER=https://fleet.internal:4322\n"
            "RYKER_WORKER_HOST=fleet.internal\n"
            "RYKER_WORKER_PORT=4322\n",
        )

    def test_default_https_port(self):
        self.assertIn(
            "RYKER_WORKER_PORT=443\n",
            controller_environment("https://192.0.2.5"),
        )

    def test_rejects_invalid_authorities_and_injection(self):
        for url in (
            "http://fleet.internal",
            "https://fleet.internal:0",
            "https://fleet.internal:65536",
            "https://fleet..internal",
            "https://user@fleet.internal",
            "https://fleet.internal/path",
            "https://fleet.internal:4322;accept",
            "https://fleet.internal\nPORT=22",
        ):
            with self.subTest(url=url), self.assertRaises(SystemExit):
                controller_environment(url)


class ExistingDiskTest(unittest.TestCase):
    # An empty mount after disk loss must never become a new worker silently.
    def test_missing_or_replaced_worker_volume_stops_before_initialization(self):
        from uuid import uuid4
        with TemporaryDirectory() as directory:
            root = Path(directory)
            state = root / "state"
            state.mkdir()
            key = root / "operator.pub"
            key.write_text("ssh-ed25519 QUJD fixture\n")
            expected = str(uuid4())
            env = dict(WORKER_ID="worker-a", DATA_GIB="80", RYKER_WORKER_VOLUME_ID=expected,
                       RYKER_WORKER_CONTROLLER="https://fleet.internal:4322")
            with patch.dict("launch.os.environ", env), patch("launch.STATE", state), \
                 patch("launch.Path", return_value=key), patch("launch.subprocess.run") as run:
                for existing in (None, str(uuid4())):
                    if existing:
                        (state / ".ryker-volume-id").write_text(existing + "\n")
                    with self.subTest(existing=existing), self.assertRaisesRegex(SystemExit, "volume"):
                        launch.main()
                    self.assertFalse((state / ".owner.lock").exists())
                    self.assertFalse((state / "worker-id").exists())
                    run.assert_not_called()

    # Previously a larger DATA_GIB left an already-enrolled worker at its old size.
    def test_existing_guest_expands_without_replacing_its_disk(self):
        with TemporaryDirectory() as directory:
            state = Path(directory)
            disk = state / "guest.qcow2"
            disk.touch()
            (state / "worker-id").write_text("worker-a\n")
            (state / "initialized").touch()
            key = state / "operator.pub"
            key.write_text("ssh-ed25519 QUJD fixture\n")
            (state / ".ryker-volume-id").write_text("f118a0a5-c1e6-45b9-9644-c10963baace8\n")
            env = dict(RYKER_WORKER_VOLUME_ID="f118a0a5-c1e6-45b9-9644-c10963baace8",
                       WORKER_ID="worker-a", DATA_GIB="300", GUEST_MEMORY_MIB="10240",
                       RYKER_WORKER_CONTROLLER="https://fleet.internal:4322")
            with (
                patch.dict("launch.os.environ", env),
                patch("launch.STATE", state),
                patch("launch.Path", side_effect=lambda path: key if path == "/secrets/operator.pub" else Path(path)),
                patch("launch.ROOT", Path(__file__).resolve().parent),
                patch("launch.os.umask"),
                patch("launch.fcntl.flock", side_effect=lambda lock, _mode: self.addCleanup(lock.close)),
                patch("launch.subprocess.check_output", return_value=b'{"virtual-size":154618822656}'),
                patch("launch.os.statvfs", return_value=SimpleNamespace(f_blocks=334, f_frsize=1024**3)),
                patch("launch.subprocess.run") as run,
                patch("launch.subprocess.Popen", side_effect=SystemExit("start VM")) as popen,
                self.assertRaisesRegex(SystemExit, "start VM"),
            ):
                launch.main()
            self.assertEqual(run.call_args_list[0], call(["qemu-img", "resize", "-f", "qcow2", disk, "300G"], check=True))
            args = popen.call_args.args[0]
            self.assertEqual(args[args.index("-m") + 1], "10240")
            self.assertIn(f"file={disk},format=qcow2,if=virtio,cache=none,discard=unmap", args)

    def test_larger_existing_disk_keeps_its_capacity_on_rollback(self):
        with patch("launch.subprocess.check_output", return_value=b'{"virtual-size":322122547200}'), \
             patch("launch.subprocess.run") as run:
            launch.grow_disk(Path("/state/guest.qcow2"), 144)
        run.assert_not_called()

    def test_guest_waits_for_backing_filesystem_growth(self):
        with patch("launch.subprocess.check_output", return_value=b'{"virtual-size":154618822656}'), \
             patch("launch.os.statvfs", return_value=SimpleNamespace(f_blocks=160, f_frsize=1024**3)), \
             patch("launch.subprocess.run") as run, \
             self.assertRaisesRegex(SystemExit, "backing filesystem"):
            launch.grow_disk(Path("/state/guest.qcow2"), 300)
        run.assert_not_called()


if __name__ == "__main__":
    unittest.main()
