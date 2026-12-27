# /// script
# requires-python = ">=3.13"
# dependencies = ["pymobiledevice3==11.82.0"]
# ///
"""Reach the iPhone over Tailscale, for when it is away from OMEN's network.

iOS resets lockdownd connections (what libimobiledevice uses) that come from
outside the phone's own subnet, but its RemotePairing port accepts a paired
host from any address. This opens a tunnel through that port, without root.

    iphone-tailscale.py charging UDID IP      exit 0 when reachable and charging
    iphone-tailscale.py encryption UDID IP    print true or false
    iphone-tailscale.py backup UDID IP DIR    incremental backup into DIR/UDID
"""

import asyncio
import os
import plistlib
import sys
import time
from pathlib import Path
from typing import Any

from pymobiledevice3.remote.userspace_tunnel import UserspaceRsdTunnel
from pymobiledevice3.services import mobilebackup2
from pymobiledevice3.services.device_link import DeviceLink, DLMessage

PORT = 49152  # RemotePairing
CONNECT_TIMEOUT = 40
HEARTBEAT_SECONDS = 30
# Received bytes per heartbeat that count as activity. An idle tunnel stays
# well below this; the ACKs for data sent to the phone alone exceed it.
ACTIVE_BYTES = 20_000
WIFI_CHECK_SECONDS = 5
SLOW_STAGE_SECONDS = 5


def log(message: str) -> None:
    print(time.strftime("%F %T"), message, flush=True)


async def heartbeat(tunnel: UserspaceRsdTunnel) -> None:
    """Log while data flows: iOS can go 15+ minutes between progress reports,
    and iphone-backup.sh stops a backup whose log goes quiet."""
    received = 0
    write = tunnel.tun.write

    def counting_write(data: bytes) -> None:
        nonlocal received
        received += len(data)
        write(data)

    tunnel.tun.write = counting_write
    previous = 0
    while True:
        await asyncio.sleep(HEARTBEAT_SECONDS)
        if received - previous >= ACTIVE_BYTES:
            log(f"receiving: {received / 1e6:.1f} MB so far")
        previous = received


async def stop_without_wifi(ip: str) -> None:
    """Exit the process once the phone leaves Wi-Fi: Tailscale would carry the
    open tunnel over to cellular and use up mobile data. iOS refuses new
    RemotePairing connections when it has no Wi-Fi."""
    refused = 0
    while refused < 2:
        await asyncio.sleep(WIFI_CHECK_SECONDS)
        try:
            async with asyncio.timeout(CONNECT_TIMEOUT):
                _, writer = await asyncio.open_connection(ip, PORT)
            writer.close()
            refused = 0
        except ConnectionRefusedError:
            refused += 1
        except OSError:  # includes timeouts: slow Wi-Fi, not proof of cellular
            pass
    log("the phone left Wi-Fi; stopping so the backup does not use mobile data")
    # Closing the tunnel cleanly would wait on the phone and keep sending.
    os._exit(1)


class BackupLink(DeviceLink):
    """DeviceLink with binary replies and a log line per slow stage.

    iOS asks for the listing of all 256 backup folders at the start and end of
    a backup, one at a time. As XML, pymobiledevice3's default, that is three
    times the data; idevicebackup2 sends binary too."""

    stage = "connecting"
    stage_messages = 0
    stage_started = 0.0

    async def status_response(
        self, status_code: int, status_str: str = "", status_dict: Any = None
    ) -> None:
        # Listings only (the free-space reply is a plain number). Whole seconds,
        # as in XML and from idevicebackup2: only binary keeps the fraction, and
        # iOS never sees it otherwise.
        if isinstance(status_dict, dict):
            for entry in status_dict.values():
                modified = entry.get("DLFileModificationDate")
                if modified is not None:
                    entry["DLFileModificationDate"] = modified.replace(microsecond=0)
        await self.service.send_plist(
            [
                "DLMessageStatusResponse",
                status_code & 0xFFFFFFFFFFFFFFFF,
                status_str or "___EmptyParameterString___",
                status_dict if status_dict is not None else {},
            ],
            fmt=plistlib.FMT_BINARY,
        )

    async def receive_message(self) -> DLMessage:
        """Time each run of same-named requests, up to the next other one."""
        message = await super().receive_message()
        now = time.monotonic()
        if message[0] != self.stage:
            seconds = now - self.stage_started
            if self.stage_messages and seconds >= SLOW_STAGE_SECONDS:
                log(f"{self.stage} x{self.stage_messages} took {seconds:.0f}s")
            self.stage = message[0]
            self.stage_messages = 0
            self.stage_started = now
        self.stage_messages += 1
        return message


async def backup(tunnel: UserspaceRsdTunnel, ip: str, directory: Path) -> None:
    reported = -1.0

    def progress(percent: float) -> None:
        nonlocal reported
        if percent - reported >= 1:
            reported = percent
            log(f"progress: {percent:.0f}%")

    mobilebackup2.DeviceLink = BackupLink  # the service has no hook for it
    service = mobilebackup2.Mobilebackup2Service(tunnel.rsd)
    watchers = [
        asyncio.create_task(heartbeat(tunnel)),
        asyncio.create_task(stop_without_wifi(ip)),
    ]
    try:
        await service.backup(
            full=False, backup_directory=directory, progress_callback=progress
        )
    finally:
        for watcher in watchers:
            watcher.cancel()
    log("Backup Successful.")


async def main(command: str, udid: str, ip: str, *rest: str) -> int:
    if command == "backup" and not (Path(rest[0]) / udid / "Manifest.db").exists():
        log("no earlier backup to update; make the first one over USB or Wi-Fi")
        return 1
    tunnel = UserspaceRsdTunnel(serial=udid, remotepairing_address=(ip, PORT))
    async with asyncio.timeout(CONNECT_TIMEOUT):
        rsd = await tunnel.aopen()
    try:
        if command == "charging":
            battery = await rsd.get_value("com.apple.mobile.battery")
            return 0 if battery["ExternalConnected"] else 1
        if command == "encryption":
            on = await rsd.get_value("com.apple.mobile.backup", "WillEncrypt")
            print("true" if on else "false")
            return 0
        if command == "backup":
            await backup(tunnel, ip, Path(rest[0]))
            return 0
        raise SystemExit(f"unknown command: {command}")
    finally:
        await tunnel.aclose()


if __name__ == "__main__":
    sys.exit(asyncio.run(main(*sys.argv[1:])))
