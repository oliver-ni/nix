"""Archive a camera feeder's recorded clips into Home Assistant's media folder.

PETLIBRO keeps clips in its cloud as HLS, behind signed URLs that expire.
This copies each new clip to <media>/petlibro/<device>/<date>/<time>.mp4, so
they show up under Media > My media and outlive the cloud's retention.
"""
from __future__ import annotations

import asyncio
import logging
import os
import time
from datetime import datetime, timedelta

from homeassistant.components.ffmpeg import get_ffmpeg_manager
from homeassistant.core import HomeAssistant
from homeassistant.util import dt as dt_util, slugify

_LOGGER = logging.getLogger(__name__)

INTERVAL = timedelta(minutes=10)
LOOKBACK = timedelta(days=2)
KEEP_DAYS = 30


def media_root(hass: HomeAssistant, domain: str, name: str) -> str:
    base = hass.config.media_dirs.get("local") or hass.config.path("media")
    return os.path.join(base, domain, slugify(name))


def prune(root: str) -> None:
    cutoff = time.time() - KEEP_DAYS * 86400
    for folder, _, files in os.walk(root, topdown=False):
        for name in files:
            path = os.path.join(folder, name)
            if os.path.getmtime(path) < cutoff:
                os.remove(path)
        if folder != root and not os.listdir(folder):
            os.rmdir(folder)


async def ffmpeg_copy(hass: HomeAssistant, args: list[str], target: str) -> bool:
    """Run ffmpeg with stream copy into ``target``, written atomically."""
    await hass.async_add_executor_job(
        lambda: os.makedirs(os.path.dirname(target), exist_ok=True)
    )
    partial = f"{target}.part"
    proc = await asyncio.create_subprocess_exec(
        get_ffmpeg_manager(hass).binary,
        "-v", "error", "-y", *args, "-c", "copy", "-f", "mp4", partial,
        stdout=asyncio.subprocess.DEVNULL,
        stderr=asyncio.subprocess.PIPE,
    )  # fmt: skip
    _, err = await proc.communicate()
    if proc.returncode:
        _LOGGER.debug("ffmpeg failed for %s: %s", target, err.decode(errors="replace"))
        if os.path.exists(partial):
            os.remove(partial)
        return False
    os.replace(partial, target)
    return True


async def async_archive_clips(hass: HomeAssistant, device) -> None:
    """Poll the cloud's clip list and download what is not on disk yet."""
    root = media_root(hass, "petlibro", device.name)
    while True:
        try:
            now = dt_util.utcnow()
            clips = await device.api.session.post(
                "/hls/video/getList",
                json={
                    "deviceSn": device.serial,
                    "startTime": int((now - LOOKBACK).timestamp() * 1000),
                    "endTime": int(now.timestamp() * 1000),
                },
            )
            for clip in clips or []:
                video_id, start = clip.get("videoId"), clip.get("videoStartTime")
                if not video_id or not start:
                    continue
                when = dt_util.as_local(datetime.fromtimestamp(start / 1000, dt_util.UTC))
                target = os.path.join(
                    root,
                    when.strftime("%Y-%m-%d"),
                    slugify(f"{when:%H%M%S} {clip.get('type') or ''}") + ".mp4",
                )
                if os.path.exists(target):
                    continue
                url = await device.api.session.post(
                    "/hls/video/getSignedUrl",
                    json={"videoId": video_id, "deviceSn": device.serial},
                )
                if isinstance(url, dict):
                    url = url.get("url") or url.get("signedUrl")
                if url:
                    await ffmpeg_copy(hass, ["-i", url], target)
            await hass.async_add_executor_job(prune, root)
        except Exception as err:  # noqa: BLE001 - keep polling whatever the cloud does
            _LOGGER.warning("Clip archive for %s failed: %s", device.name, err)
        await asyncio.sleep(INTERVAL.total_seconds())
