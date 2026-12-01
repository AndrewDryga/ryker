#!/usr/bin/env python3
"""Pin the filesystem containing a Mac Docker VM disk and guard its engine startup."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import plistlib
import shutil
import stat
import subprocess
import sys
import tempfile
from uuid import UUID

ROOT = Path(__file__).resolve().parent.parent
VOLUME_ERRORS = (KeyError, ValueError, OSError, plistlib.InvalidFileException, subprocess.SubprocessError)


def record_file(install):
    return install / "storage" / "backing-volume.json"


def image_volume(image):
    if not image.is_absolute() or image.resolve(strict=True) != image or not image.is_file():
        raise ValueError("backing image must be an existing regular file at its recorded path")
    mount = image.parent
    while not mount.is_mount():
        mount = mount.parent
    info = plistlib.loads(subprocess.check_output(
        ["/usr/sbin/diskutil", "info", "-plist", str(mount)], timeout=5, stderr=subprocess.DEVNULL))
    if info.get("MountPoint") != str(mount) or info.get("Internal") is not False:
        raise ValueError("backing image must be on a mounted external volume")
    return str(UUID(info["VolumeUUID"])).upper()


def read_pin(install):
    path = record_file(install)
    try:
        fd = os.open(path, os.O_RDONLY | os.O_NONBLOCK | os.O_NOFOLLOW)
    except FileNotFoundError:
        return None
    with os.fdopen(fd, "rb") as stream:
        if not stat.S_ISREG(os.fstat(fd).st_mode):
            raise ValueError("backing volume selection must be a regular file")
        raw = stream.read(16385)
        if len(raw) > 16384:
            raise ValueError("backing volume selection exceeds 16 KiB")
    pin = json.loads(raw)
    if (not isinstance(pin, dict) or set(pin) != {"image", "endpoint", "volume_uuid"}
            or not all(isinstance(value, str) for value in pin.values())
            or not pin["endpoint"].startswith("unix://")):
        raise ValueError("invalid backing volume selection")
    return pin


def checked_image(pin):
    image = Path(pin["image"])
    if image_volume(image) != pin["volume_uuid"]:
        raise ValueError("a different backing volume is mounted at " + str(image))
    return image


def write_atomic(path, content):
    path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile(dir=path.parent, delete=False) as stream:
        try:
            stream.write(content)
            stream.flush()
            os.fsync(stream.fileno())
            os.replace(stream.name, path)
        finally:
            Path(stream.name).unlink(missing_ok=True)


def docker_endpoint(context=None):
    context = context or os.environ.get("DOCKER_CONTEXT")
    if not context:
        if os.environ.get("DOCKER_HOST"):
            return os.environ["DOCKER_HOST"]
        context = subprocess.check_output(["docker", "context", "show"], timeout=10, text=True).strip()
    return json.loads(subprocess.check_output(
        ["docker", "context", "inspect", context, "--format", "{{json .Endpoints.docker.Host}}"],
        timeout=10, text=True))


def pin_image(install, image, context):
    image = image.expanduser().resolve(strict=True)
    volume = image_volume(image)
    endpoint = docker_endpoint(context)
    if not isinstance(endpoint, str) or not endpoint.startswith("unix://"):
        raise ValueError("select a local Docker context for this Mac backing volume")
    pin = {"image": str(image), "volume_uuid": volume, "endpoint": endpoint}
    write_atomic(record_file(install), (json.dumps(pin, indent=2) + "\n").encode())
    print(f"Pinned {image} on {volume} for {endpoint}")


def pin_digest(pin):
    return hashlib.sha256(json.dumps(pin, sort_keys=True).encode()).hexdigest()


def login_agent(install, command, pin):
    # launchd has a different environment at login. Retain absolute executable
    # paths and the caller's PATH. Any engine-specific settings belong in argv.
    suffix = hashlib.sha256(os.fsencode(install)).hexdigest()[:12]
    label = "ai.emisar.ryker.engine." + suffix
    agent = {
        "Label": label,
        "ProgramArguments": [sys.executable, str(Path(__file__).resolve()), "--install", str(install),
                             "--login-pin", pin_digest(pin), "run", "--", *command],
        "EnvironmentVariables": {"PATH": os.environ["PATH"]},
        "RunAtLoad": True,
        "KeepAlive": {"SuccessfulExit": False},
        "ThrottleInterval": 60,
    }
    plist = Path.home() / "Library" / "LaunchAgents" / (label + ".plist")
    write_atomic(plist, plistlib.dumps(agent))
    subprocess.run([ROOT / "scripts/launch-agent.sh", "load", label, plist], check=True)
    print(f"Guarded engine login installed: {plist}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--install", type=Path,
                        default=Path(os.environ.get("RYKER_INSTALL_STATE", ROOT / ".ryker")))
    parser.add_argument("--login-pin", help=argparse.SUPPRESS)
    modes = parser.add_subparsers(dest="mode", required=True)
    pin = modes.add_parser("pin", help="record the VM disk image configured in this engine")
    pin.add_argument("image", type=Path)
    pin.add_argument("--context", required=True, help="local Docker context that owns this disk")
    modes.add_parser("check")
    for mode in ("run", "install-login"):
        modes.add_parser(mode).add_argument("command", nargs=argparse.REMAINDER)
    args = parser.parse_args()
    install = args.install.resolve()
    if args.mode == "pin":
        pin_image(install, args.image, args.context)
        return
    pin = read_pin(install)
    if pin is None:
        raise ValueError("no backing volume pinned for this installation")
    if args.login_pin and args.login_pin != pin_digest(pin):
        raise ValueError("the storage selection changed; reinstall the guarded login item")
    image = checked_image(pin)
    if args.mode == "check":
        if docker_endpoint() != pin["endpoint"]:
            raise ValueError("Docker endpoint differs from the backing volume selection")
        return
    cmd = args.command
    if cmd[:1] == ["--"]:
        cmd = cmd[1:]
    if not cmd or not (exe := shutil.which(cmd[0])):
        raise ValueError("supply the installed engine startup command after --")
    cmd[0] = os.path.abspath(exe)
    if args.mode == "install-login":
        login_agent(install, cmd, pin)
    else:
        os.chdir(image.parent)
        os.execv(cmd[0], cmd)


if __name__ == "__main__":
    try:
        main()
    except VOLUME_ERRORS as error:
        sys.exit(f"Ryker backing volume: {error}")
