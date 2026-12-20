"""`gce`: a Compute Engine VM that pcode creates, starts, stops and snapshots.

It is the `ssh` transport with a lifecycle around it, all through `gcloud`
(installed and logged in: `gcloud auth login`):

- `create` makes the VM with no public IP. It reaches the internet through
  Cloud NAT and is reached through an Identity-Aware Proxy TCP tunnel
  (`gcloud compute start-iap-tunnel`, as ssh's `ProxyCommand`), so no port is
  open to the internet and no static IP is needed. It also enables the APIs,
  adds the firewall rule that admits only IAP's range to port 22 on VMs tagged
  `pcode-env`, and creates the NAT, each only if missing. Optionally a Spot VM
  (cheaper; Google may stop it, and the next attach starts it again).
- Attaching starts a stopped VM; the VM stops itself after `idle_stop_minutes`
  with no session working or attached (`pcode.envs.agent`), so a stopped VM
  costs only its disk.
- `snapshot` saves the boot disk; `source_snapshot` creates a VM from one.

The first connection runs `gcloud compute ssh` once, which makes and
publishes the key (`~/.ssh/google_compute_engine`, through OS Login or
metadata) and records the host key; later connections are plain ssh.
"""

from __future__ import annotations

import asyncio
import json
import re
import shlex
import tempfile
import time
from pathlib import Path

from pcode.envs.base import (
    Capabilities,
    EnvError,
    EnvStatus,
    Setting,
    run_local,
)
from pcode.envs.ssh import SshProvider

# Where IAP's TCP forwarding connects from (Google's documented range).
IAP_RANGE = "35.235.240.0/20"
NETWORK_TAG = "pcode-env"


def network_names(network: str) -> tuple[str, str, str]:
    """The firewall rule, router and NAT pcode makes: one set per network (routers per region)."""
    return (
        f"pcode-iap-ssh-{network}"[:63],
        f"pcode-router-{network}"[:63],
        f"pcode-nat-{network}"[:63],
    )


_STATUS = {
    "RUNNING": EnvStatus.RUNNING,
    "PROVISIONING": EnvStatus.STARTING,
    "STAGING": EnvStatus.STARTING,
    "REPAIRING": EnvStatus.STARTING,
    "STOPPING": EnvStatus.STOPPING,
    "SUSPENDING": EnvStatus.STOPPING,
    "TERMINATED": EnvStatus.STOPPED,
    "STOPPED": EnvStatus.STOPPED,
    "SUSPENDED": EnvStatus.STOPPED,
}

# Runs as root at every boot: what bootstrapping needs that the image lacks.
STARTUP_SCRIPT = """#!/bin/bash
if ! command -v git >/dev/null || ! command -v curl >/dev/null; then
  if command -v apt-get >/dev/null; then
    apt-get update -q && DEBIAN_FRONTEND=noninteractive apt-get install -yq git curl ca-certificates
  elif command -v dnf >/dev/null; then
    dnf install -yq git curl
  fi
fi
"""


class GceProvider(SshProvider):
    kind = "gce"
    description = "A Compute Engine VM pcode creates, starts on attach, and stops when idle"
    capabilities = Capabilities(provision=True, suspend=True, snapshot=True, idle_stop=True)
    settings = (
        Setting("project", "Google Cloud project (default: gcloud's configured project)"),
        Setting(
            "configuration",
            "gcloud configuration (account and project) to run as, e.g. a personal one",
        ),
        Setting("zone", "Zone", default="us-central1-a"),
        Setting("instance", "VM name (default: pcode-NAME)"),
        Setting("machine_type", "Machine type", default="e2-standard-4"),
        Setting("disk_size_gb", "Boot disk size in GB", default=50, type=int),
        Setting("disk_type", "Boot disk type", default="pd-balanced"),
        Setting("image_family", "Image family", default="debian-12"),
        Setting("image_project", "Image project", default="debian-cloud"),
        Setting("network", "VPC network", default="default"),
        Setting(
            "spot", "Use a Spot VM (stopped, not deleted, when reclaimed)", default=False, type=bool
        ),
        Setting(
            "iap",
            "Connect through an IAP tunnel with no public IP (false: a public IP, ssh to it)",
            default=True,
            type=bool,
        ),
        Setting(
            "idle_stop_minutes", "Stop the VM after this long idle; 0 never", default=30, type=int
        ),
        Setting("source_snapshot", "Create the boot disk from this snapshot"),
        Setting(
            "ssh_options", "Extra ssh -o options, e.g. ForwardAgent=yes", default=[], type=list
        ),
    )

    # Configuration

    @property
    def project(self) -> str:
        project = self.config.get("project") or self.state.get("project")
        if not project:
            raise EnvError(
                f"Environment {self.name} has no project; "
                f"`pcode env set {self.name} project=PROJECT`."
            )
        return str(project)

    @property
    def zone(self) -> str:
        return str(self.setting("zone"))

    @property
    def region(self) -> str:
        return self.zone.rsplit("-", 1)[0]

    @property
    def instance(self) -> str:
        return str(self.config.get("instance") or f"pcode-{self.name}")

    @property
    def gcloud_flags(self) -> list[str]:
        """`--configuration`, when set: which Google account every gcloud call uses."""
        configuration = self.config.get("configuration")
        return [f"--configuration={configuration}"] if configuration else []

    @classmethod
    async def complete_config(cls, config: dict) -> dict:
        if not config.get("project"):
            flags = [f"--configuration={c}"] if (c := config.get("configuration")) else []
            result = await run_local(
                ["gcloud", "config", "get-value", "project", *flags], check=False
            )
            project = result.stdout.decode().strip()
            if result.returncode != 0 or not project or project == "(unset)":
                raise EnvError("Give project=PROJECT, or set one with `gcloud config set project`.")
            config["project"] = project
        return config

    async def gcloud(self, *args: str, check: bool = True, timeout: float | None = 600):
        return await run_local(
            ["gcloud", *args, *self.gcloud_flags, f"--project={self.project}", "--quiet"],
            check=check,
            timeout=timeout,
        )

    # Lifecycle

    async def describe_instance(self) -> dict | None:
        result = await self.gcloud(
            "compute",
            "instances",
            "describe",
            self.instance,
            f"--zone={self.zone}",
            "--format=json(status,id,networkInterfaces[0].accessConfigs[0].natIP)",
            check=False,
            timeout=60,
        )
        if result.returncode != 0:
            error = result.stderr.decode(errors="replace")
            if "not found" in error.lower() or "was not found" in error:
                return None
            raise EnvError(f"gcloud could not describe {self.instance}: {error.strip()[-1000:]}")
        return json.loads(result.stdout or b"{}")

    async def status(self) -> EnvStatus:
        info = await self.describe_instance()
        if info is None:
            return EnvStatus.MISSING
        if info.get("id"):
            self.state["instance_id"] = str(info["id"])
        try:
            ip = info["networkInterfaces"][0]["accessConfigs"][0]["natIP"]
        except KeyError, IndexError, TypeError:
            ip = ""
        if ip:
            self.state["external_ip"] = ip
        return _STATUS.get(str(info.get("status")), EnvStatus.UNREACHABLE)

    async def create(self) -> None:
        if await self.describe_instance() is not None:
            raise EnvError(f"VM {self.instance} already exists in {self.zone}.")
        await self.gcloud("services", "enable", "compute.googleapis.com", "iap.googleapis.com")
        if self.setting("iap"):
            await self._ensure_firewall()
            await self._ensure_nat()
        with tempfile.NamedTemporaryFile("w", suffix=".sh", delete=False) as script:
            script.write(STARTUP_SCRIPT)
        try:
            await self.gcloud(*self.create_args(Path(script.name)), timeout=900)
        finally:
            Path(script.name).unlink(missing_ok=True)
        await self.status()
        await self._prime()

    def create_args(self, startup_script: Path) -> list[str]:
        args = [
            "compute",
            "instances",
            "create",
            self.instance,
            f"--zone={self.zone}",
            f"--machine-type={self.setting('machine_type')}",
            f"--boot-disk-size={self.setting('disk_size_gb')}GB",
            f"--boot-disk-type={self.setting('disk_type')}",
            f"--tags={NETWORK_TAG}",
            f"--network={self.setting('network')}",
            f"--labels=pcode-env={self.name}",
            f"--metadata-from-file=startup-script={startup_script}",
            "--metadata=enable-oslogin=TRUE",
            "--shielded-secure-boot",
        ]
        if snapshot := self.config.get("source_snapshot"):
            args.append(f"--source-snapshot={snapshot}")
        else:
            args += [
                f"--image-family={self.setting('image_family')}",
                f"--image-project={self.setting('image_project')}",
            ]
        if self.setting("iap"):
            args.append("--no-address")
        if self.setting("spot"):
            args += ["--provisioning-model=SPOT", "--instance-termination-action=STOP"]
        return args

    async def _ensure_firewall(self) -> None:
        rule = network_names(self.setting("network"))[0]
        exists = await self.gcloud(
            "compute", "firewall-rules", "describe", rule, check=False, timeout=60
        )
        if exists.returncode == 0:
            return
        await self.gcloud(
            "compute",
            "firewall-rules",
            "create",
            rule,
            f"--network={self.setting('network')}",
            "--direction=INGRESS",
            "--action=allow",
            "--rules=tcp:22",
            f"--source-ranges={IAP_RANGE}",
            f"--target-tags={NETWORK_TAG}",
        )

    async def _ensure_nat(self) -> None:
        """Outbound internet with no public IP: package installs and model APIs need it."""
        _, router_name, nat_name = network_names(self.setting("network"))
        router = await self.gcloud(
            "compute", "routers", "describe", router_name, f"--region={self.region}", check=False
        )
        if router.returncode != 0:
            await self.gcloud(
                "compute",
                "routers",
                "create",
                router_name,
                f"--network={self.setting('network')}",
                f"--region={self.region}",
            )
        nat = await self.gcloud(
            "compute",
            "routers",
            "nats",
            "describe",
            nat_name,
            f"--router={router_name}",
            f"--region={self.region}",
            check=False,
        )
        if nat.returncode != 0:
            await self.gcloud(
                "compute",
                "routers",
                "nats",
                "create",
                nat_name,
                f"--router={router_name}",
                f"--region={self.region}",
                "--auto-allocate-nat-external-ips",
                "--nat-all-subnet-ip-ranges",
            )

    async def start(self) -> None:
        info = await self.describe_instance()
        verb = "resume" if info and info.get("status") == "SUSPENDED" else "start"
        await self.gcloud("compute", "instances", verb, self.instance, f"--zone={self.zone}")
        await self.status()  # A public IP changes on every start.

    async def stop(self) -> None:
        await self.gcloud("compute", "instances", "stop", self.instance, f"--zone={self.zone}")

    async def destroy(self) -> None:
        await self.gcloud("compute", "instances", "delete", self.instance, f"--zone={self.zone}")
        self.state.pop("instance_id", None)
        self.state.pop("ssh_user", None)

    async def snapshot(self, label: str) -> str:
        name = snapshot_name(self.name, label)
        # The boot disk is named after the VM.
        await self.gcloud(
            "compute",
            "disks",
            "snapshot",
            self.instance,
            f"--zone={self.zone}",
            f"--snapshot-names={name}",
            f"--labels=pcode-env={self.name}",
            timeout=1800,
        )
        return name

    async def ensure_running(self, *, timeout: float = 300.0) -> None:
        status = await self.status()
        if status == EnvStatus.MISSING:
            raise EnvError(
                f"VM {self.instance} does not exist; run `pcode env create {self.name}`."
            )
        if status in (EnvStatus.STOPPED, EnvStatus.STOPPING):
            if status == EnvStatus.STOPPING:
                await self._wait_for("TERMINATED", "STOPPED", "SUSPENDED")
            await self.start()
        if not self.state.get("ssh_user"):
            await self._prime()
        await super().ensure_running(timeout=timeout)

    async def _wait_for(self, *wanted: str, timeout: float = 300.0) -> None:
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            info = await self.describe_instance()
            if info is None or info.get("status") in wanted:
                return
            await asyncio.sleep(5)

    async def _prime(self) -> None:
        """Let `gcloud compute ssh` publish a key and record the host key; learn the user."""
        args = ["compute", "ssh", self.instance, f"--zone={self.zone}", "--command=whoami"]
        if self.setting("iap"):
            args.append("--tunnel-through-iap")
        deadline = time.monotonic() + 300
        while True:
            # The VM answers a while after it reports RUNNING.
            result = await self.gcloud(*args, check=False, timeout=180)
            lines = result.stdout.decode(errors="replace").split()
            if result.returncode == 0 and lines:
                self.state["ssh_user"] = lines[-1]
                return
            if time.monotonic() > deadline:
                detail = result.stderr.decode(errors="replace").strip()[-1500:]
                raise EnvError(f"Cannot ssh to {self.instance}: {detail}")
            await asyncio.sleep(5)

    # Transport: plain ssh, through the IAP tunnel unless `iap` is off.

    def ssh_target(self) -> str:
        user = self.state.get("ssh_user")
        if not user:
            raise EnvError(f"Environment {self.name} has not been connected to yet.")
        if self.setting("iap"):
            return f"{user}@{self.instance}"
        ip = self.state.get("external_ip")
        if not ip:
            raise EnvError(f"VM {self.instance} has no known public IP; is it running?")
        return f"{user}@{ip}"

    def ssh_options(self) -> list[str]:
        home = Path.home() / ".ssh"
        options = [
            "-i",
            str(home / "google_compute_engine"),
            "-o",
            f"UserKnownHostsFile={home / 'google_compute_known_hosts'}",
            "-o",
            "StrictHostKeyChecking=accept-new",
            "-o",
            "IdentitiesOnly=yes",
        ]
        if instance_id := self.state.get("instance_id"):
            # How gcloud names the VM's host key in its known-hosts file.
            options += ["-o", f"HostKeyAlias=compute.{instance_id}"]
        if self.setting("iap"):
            proxy = (
                f"gcloud compute start-iap-tunnel {self.instance} 22 --listen-on-stdin "
                f"--zone={self.zone} --project={self.project} --verbosity=warning"
            )
            for flag in self.gcloud_flags:
                proxy += f" {shlex.quote(flag)}"
            options += ["-o", f"ProxyCommand={proxy}"]
        for option in self.setting("ssh_options") or ():
            options += ["-o", str(option)]
        return options

    def describe(self) -> list[str]:
        lines = [
            f"VM {self.instance} in {self.config.get('project', '?')}/{self.zone}, "
            f"{self.setting('machine_type')}{' (Spot)' if self.setting('spot') else ''}",
            "Reached through an IAP tunnel, no public IP"
            if self.setting("iap")
            else "Reached at its public IP",
            f"Stops itself after {self.setting('idle_stop_minutes')} idle minutes"
            if self.setting("idle_stop_minutes")
            else "Never stops itself",
        ]
        return lines + [f"{key}: {value}" for key, value in sorted(self.config.items())]


def snapshot_name(env: str, label: str) -> str:
    """A valid snapshot name: lowercase, digits and dashes, starting with a letter, <= 63."""
    label = label or time.strftime("%Y%m%d-%H%M%S", time.gmtime())
    raw = f"pcode-{env}-{label}".lower()
    name = re.sub(r"[^a-z0-9-]+", "-", raw).strip("-")[:63].rstrip("-")
    return name
