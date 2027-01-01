"""List the clips the pet integrations save under the media folder.

``media-source://pet_recordings`` has every camera's clips and
``media-source://pet_recordings/<camera>`` one camera's. The clips themselves
are My media's items, so Home Assistant's own local source plays them.
"""

from __future__ import annotations

from datetime import datetime
from pathlib import Path

from homeassistant.components.media_player import BrowseError, MediaClass
from homeassistant.components.media_source import (
    BrowseMediaSource,
    MediaSource,
    MediaSourceItem,
)
from homeassistant.core import HomeAssistant
from homeassistant.util import dt as dt_util

DOMAIN = "pet_recordings"

PETKIT_EVENTS = {"drink_over": "drinking", "pet_detect": "cat detected"}


def _archived(path: Path) -> tuple[datetime, str]:
    """Parse <date>/<time>_<event>.mp4, in local time."""
    time, _, event = path.stem.partition("_")
    when = datetime.strptime(f"{path.parent.name} {time}", "%Y-%m-%d %H%M%S")
    return when.replace(tzinfo=dt_util.get_default_time_zone()), event


def _petkit(path: Path) -> tuple[datetime, str]:
    """Parse <date>/<event>/video/<device>_<unix time>.mp4."""
    when = dt_util.utc_from_timestamp(int(path.stem.rpartition("_")[2]))
    event = path.parent.parent.name
    return dt_util.as_local(when), PETKIT_EVENTS.get(event, event)


CAMERAS = {
    "feeder": ("Feeder", "petlibro/*/*/*.mp4", _archived),
    "fountain": ("Fountain", "*/*/*/video/*.mp4", _petkit),
    "litter-box": ("Litter box", "litterrobot/*/*/*.mp4", _archived),
}


async def async_get_media_source(hass: HomeAssistant) -> PetRecordings:
    return PetRecordings(hass)


class PetRecordings(MediaSource):
    name = "Pet recordings"

    def __init__(self, hass: HomeAssistant) -> None:
        super().__init__(DOMAIN)
        self.hass = hass

    async def async_browse_media(self, item: MediaSourceItem) -> BrowseMediaSource:
        if item.identifier and item.identifier not in CAMERAS:
            raise BrowseError("Unknown camera.")
        return await self.hass.async_add_executor_job(self._browse, item.identifier)

    def _browse(self, camera: str) -> BrowseMediaSource:
        root = Path(self.hass.config.media_dirs["local"])
        clips = []
        for name, pattern, parse in [CAMERAS[camera]] if camera else CAMERAS.values():
            for path in root.glob(pattern):
                try:
                    when, event = parse(path)
                except ValueError:
                    continue
                event = event.replace("_", " ")
                label = event.capitalize() if camera else f"{name}, {event}"
                clips.append((when, label, path))
        clips.sort(reverse=True)

        return BrowseMediaSource(
            domain=DOMAIN,
            identifier=camera,
            title=f"{CAMERAS[camera][0]} recordings" if camera else self.name,
            media_class=MediaClass.DIRECTORY,
            media_content_type="",
            can_play=False,
            can_expand=True,
            # The browser shows videos as a grid of tiles and tracks as rows.
            children_media_class=MediaClass.TRACK,
            children=[
                BrowseMediaSource(
                    domain="media_source",
                    identifier=f"local/{path.relative_to(root)}",
                    title=f"{when:%a %b %-d, %-I:%M %p} · {label}",
                    media_class=MediaClass.VIDEO,
                    media_content_type="video/mp4",
                    can_play=True,
                    can_expand=False,
                )
                for when, label, path in clips
            ],
        )
