"""Archive the Litter-Robot camera's recorded clips into the media folder.

Whisker keeps clips for 2 days (30 with Whisker+), as a few MP4 chunks each
behind presigned URLs. This joins each new clip into
<media>/litterrobot/<robot>/<date>/<time>_<event>.mp4, so they show up under
Media > My media and outlive the cloud's retention.
"""

from __future__ import annotations

import asyncio
import itertools
from datetime import timedelta
import logging
import os
import shutil
import tempfile
import time

from pylitterbot import LitterRobot5

from homeassistant.components.ffmpeg import get_ffmpeg_manager
from homeassistant.core import HomeAssistant
from homeassistant.util import dt as dt_util, slugify

_LOGGER = logging.getLogger(__name__)

INTERVAL = timedelta(minutes=10)
KEEP_DAYS = 30
LIMIT = 30
FULL_EVERY = 6


def _prune(root: str) -> None:
    cutoff = time.time() - KEEP_DAYS * 86400
    for folder, _, files in os.walk(root, topdown=False):
        for name in files:
            path = os.path.join(folder, name)
            if os.path.getmtime(path) < cutoff:
                os.remove(path)
        if folder != root and not os.listdir(folder):
            os.rmdir(folder)


async def _async_join(hass: HomeAssistant, chunks: list[bytes], target: str) -> None:
    """Concatenate a clip's MP4 chunks into ``target`` without re-encoding."""

    def _write() -> str:
        os.makedirs(os.path.dirname(target), exist_ok=True)
        tmp = tempfile.mkdtemp()
        with open(os.path.join(tmp, "chunks.txt"), "w", encoding="utf-8") as file:
            for index, data in enumerate(chunks):
                path = os.path.join(tmp, f"{index:02d}.mp4")
                with open(path, "wb") as chunk:
                    chunk.write(data)
                file.write(f"file '{path}'\n")
        return tmp

    def _finish(tmp: str, ok: bool) -> None:
        shutil.rmtree(tmp, ignore_errors=True)
        if ok:
            os.replace(partial, target)
        elif os.path.exists(partial):
            os.remove(partial)

    partial = f"{target}.part"
    tmp = await hass.async_add_executor_job(_write)
    proc = await asyncio.create_subprocess_exec(
        get_ffmpeg_manager(hass).binary,
        *("-v", "error", "-y", "-f", "concat", "-safe", "0"),
        *("-i", os.path.join(tmp, "chunks.txt"), "-c", "copy", "-f", "mp4", partial),
        stdout=asyncio.subprocess.DEVNULL,
        stderr=asyncio.subprocess.PIPE,
    )
    _, err = await proc.communicate()
    if proc.returncode:
        _LOGGER.debug("ffmpeg failed for %s: %s", target, err.decode())
    await hass.async_add_executor_job(_finish, tmp, not proc.returncode)


async def async_archive_clips(hass: HomeAssistant, robot: LitterRobot5) -> None:
    """Poll the cloud's clip list and download what is not on disk yet."""
    base = hass.config.media_dirs.get("local") or hass.config.path("media")
    root = os.path.join(base, "litterrobot", slugify(robot.name))
    client = robot.get_camera_client()
    # The first poll and every FULL_EVERY-th one read the whole list, so a
    # backlog (first start, downtime) or a clip whose download failed is picked
    # up again before it expires; the rest read only the newest LIMIT.
    for poll in itertools.count():
        try:
            clips = await client.get_videos(
                limit=LIMIT if poll % FULL_EVERY else None,
                timezone=hass.config.time_zone,
            )
            for clip in clips:
                if not clip.id or clip.created_at is None:
                    continue
                when = dt_util.as_local(clip.created_at)
                target = os.path.join(
                    root,
                    when.strftime("%Y-%m-%d"),
                    slugify(f"{when:%H%M%S} {clip.event_type or ''}") + ".mp4",
                )
                if await hass.async_add_executor_job(os.path.exists, target):
                    continue
                if chunks := await client.fetch_video_chunks(clip.id):
                    await _async_join(hass, chunks, target)
            await hass.async_add_executor_job(_prune, root)
        except Exception as err:  # noqa: BLE001 - keep polling whatever the cloud does
            _LOGGER.warning("Clip archive for %s failed: %s", robot.name, err)
        await asyncio.sleep(INTERVAL.total_seconds())
