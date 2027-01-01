"""The pet cameras' recorded clips as flat lists, newest first."""

from homeassistant.core import HomeAssistant
from homeassistant.helpers import config_validation as cv
from homeassistant.helpers.typing import ConfigType

CONFIG_SCHEMA = cv.empty_config_schema("pet_recordings")


async def async_setup(hass: HomeAssistant, config: ConfigType) -> bool:
    return True
