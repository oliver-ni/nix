"""Support for the Litter-Robot 5 Pro camera."""

import asyncio
import logging
import os
import secrets
import socket
import struct
from typing import Any, override

from aiohttp import web
from go2rtc_client import Go2RtcRestClient
from go2rtc_client.exceptions import Go2RtcClientError

from pylitterbot import LitterRobot5
from pylitterbot.camera import CameraSession, CameraSignalingRelay
from pylitterbot.exceptions import LitterRobotException
from webrtc_models import RTCConfiguration, RTCIceCandidateInit, RTCIceServer

from homeassistant.components.camera import (
    Camera,
    CameraEntityDescription,
    CameraEntityFeature,
    WebRTCAnswer,
    WebRTCCandidate,
    WebRTCClientConfiguration,
    WebRTCError,
    WebRTCSendMessage,
)
from homeassistant.components.http import HomeAssistantView
from homeassistant.core import HomeAssistant
from homeassistant.util.hass_dict import HassKey
from homeassistant.helpers.entity_platform import AddConfigEntryEntitiesCallback

from .clips import async_archive_clips
from .coordinator import LitterRobotConfigEntry, LitterRobotDataUpdateCoordinator
from .entity import LitterRobotEntity

_LOGGER = logging.getLogger(__name__)

PARALLEL_UPDATES = 0

CAMERA = CameraEntityDescription(key="camera", name=None)

GO2RTC_RTSP_URL = "rtsp://127.0.0.1:18554"
# Time to collect the camera's ICE candidates; WHEP answers cannot trickle them.
WHEP_CANDIDATE_WAIT = 1.5
_CAMERAS: HassKey[dict[str, "LitterRobotCamera"]] = HassKey("litterrobot_cameras")


async def _async_public_ip(stun_url: str) -> str | None:
    """Return this host's public IPv4 address, from a STUN binding request."""
    host, _, port = stun_url.removeprefix("stun:").partition(":")
    loop = asyncio.get_running_loop()
    reply: asyncio.Future[bytes] = loop.create_future()

    class _Protocol(asyncio.DatagramProtocol):
        def datagram_received(self, data: bytes, addr: Any) -> None:
            if not reply.done():
                reply.set_result(data)

    transaction = os.urandom(12)
    try:
        transport, _ = await loop.create_datagram_endpoint(
            _Protocol, remote_addr=(host, int(port or 3478)), family=socket.AF_INET
        )
    except OSError:
        return None
    try:
        transport.sendto(b"\x00\x01\x00\x00\x21\x12\xa4\x42" + transaction)
        data = await asyncio.wait_for(reply, 3)
    except TimeoutError:
        return None
    finally:
        transport.close()
    pos = 20
    while pos + 4 <= len(data):
        kind, length = struct.unpack_from("!HH", data, pos)
        if kind == 0x0020 and length >= 8:  # XOR-MAPPED-ADDRESS
            return socket.inet_ntoa(
                bytes(a ^ b for a, b in zip(data[pos + 8 : pos + 12], data[4:8]))
            )
        pos += 4 + length + (-length % 4)
    return None


class WhepView(HomeAssistantView):
    """WHEP endpoint that lets go2rtc pull a camera, so it can serve RTSP."""

    url = "/api/litterrobot/whep/{token}"
    name = "api:litterrobot:whep"
    requires_auth = False

    async def post(self, request: web.Request, token: str) -> web.Response:
        """Relay go2rtc's offer to the camera and return its answer."""
        camera = request.app["hass"].data.get(_CAMERAS, {}).get(token)
        if camera is None:
            return web.Response(status=404)
        try:
            answer = await camera.async_whep_answer(await request.text())
        except LitterRobotException as ex:
            return web.Response(status=502, text=str(ex))
        return web.Response(
            status=201,
            text=answer,
            content_type="application/sdp",
            headers={"Location": request.path},
        )

    async def delete(self, request: web.Request, token: str) -> web.Response:
        """Close the upstream session."""
        if camera := request.app["hass"].data.get(_CAMERAS, {}).get(token):
            camera.close_webrtc_session(WHEP_SESSION)
        return web.Response(status=200)


WHEP_SESSION = "go2rtc"


async def async_setup_entry(
    hass: HomeAssistant,
    entry: LitterRobotConfigEntry,
    async_add_entities: AddConfigEntryEntitiesCallback,
) -> None:
    """Set up Litter-Robot cameras."""
    coordinator = entry.runtime_data
    if _CAMERAS not in hass.data:
        hass.data[_CAMERAS] = {}
        hass.http.register_view(WhepView())
    robots = [
        robot
        for robot in coordinator.litter_robots()
        if isinstance(robot, LitterRobot5) and robot.has_camera
    ]
    for robot in robots:
        entry.async_create_background_task(
            hass, async_archive_clips(hass, robot), "litterrobot clip archive"
        )
    async_add_entities(LitterRobotCamera(robot, coordinator, CAMERA) for robot in robots)


def _ice_servers(session: CameraSession) -> list[RTCIceServer]:
    servers: list[RTCIceServer] = []
    for cred in session.turn_servers:
        if stun := cred.get("stunUrl"):
            servers.append(RTCIceServer(urls=stun))
        if turn := cred.get("turnUrl"):
            servers.append(
                RTCIceServer(
                    urls=turn,
                    username=cred.get("username"),
                    credential=cred.get("password"),
                )
            )
    return servers


class LitterRobotCamera(LitterRobotEntity[LitterRobot5], Camera):
    """Litter-Robot 5 Pro camera, streamed to the browser over WebRTC."""

    _attr_supported_features = CameraEntityFeature.STREAM
    _attr_is_streaming = True

    @property
    @override
    def use_stream_for_stills(self) -> bool:
        """Take snapshots from the RTSP restream; the camera has no still URL."""
        return True

    def __init__(
        self,
        robot: LitterRobot5,
        coordinator: LitterRobotDataUpdateCoordinator,
        description: CameraEntityDescription,
    ) -> None:
        """Initialize the camera."""
        super().__init__(robot, coordinator, description)
        Camera.__init__(self)
        self._relays: dict[str, CameraSignalingRelay] = {}
        self._ice_servers: list[RTCIceServer] = []
        self._public_ip: str | None = None
        self._whep_token = secrets.token_urlsafe(24)
        self._stream_name = f"litterrobot_{robot.serial}"
        self._registered = False

    @override
    async def async_added_to_hass(self) -> None:
        await super().async_added_to_hass()
        await self._async_refresh_ice_servers()
        self.hass.data[_CAMERAS][self._whep_token] = self

    @override
    async def stream_source(self) -> str | None:
        """Return the go2rtc RTSP restream, used by HomeKit and recordings."""
        # Registered here, not at startup, so go2rtc being down then costs a
        # failed snapshot and not the entity. go2rtc keeps it across restarts.
        if not self._registered:
            if not (go2rtc := self.hass.data.get(HassKey("go2rtc"))):
                return None
            source = (
                f"webrtc:http://127.0.0.1:{self.hass.http.server_port}"
                f"/api/litterrobot/whep/{self._whep_token}"
            )
            try:
                await Go2RtcRestClient(go2rtc.session, go2rtc.url).streams.add(
                    self._stream_name, source
                )
            except Go2RtcClientError as ex:
                _LOGGER.warning("Could not add %s to go2rtc: %r", self.name, ex)
                return None
            self._registered = True
        return f"{GO2RTC_RTSP_URL}/{self._stream_name}"

    async def async_whep_answer(self, offer_sdp: str) -> str:
        """Answer a non-trickle offer, with the camera's ICE candidates inlined."""
        self.close_webrtc_session(WHEP_SESSION)
        relay = CameraSignalingRelay(self.robot.get_camera_client())
        self._relays[WHEP_SESSION] = relay
        answer: list[str] = []
        candidates: list[str] = []
        # go2rtc gathers host candidates only. The camera's TURN relay drops
        # packets from addresses the camera was not told about, so announce our
        # public address; the port is learned from go2rtc's first packet.
        if self._public_ip:
            await relay.send_candidate(
                {
                    "candidate": f"candidate:9 1 udp 1694498815 {self._public_ip}"
                    " 50000 typ srflx raddr 0.0.0.0 rport 0"
                }
            )
        await relay.start(
            offer_sdp,
            answer.append,
            lambda c: candidates.append(c.get("candidate", "")),
        )
        await asyncio.sleep(WHEP_CANDIDATE_WAIT)
        lines = answer[0].replace("\r\n", "\n").strip().split("\n")
        # Candidates belong to the first media section; later ones may be rejected.
        media = [i for i, line in enumerate(lines) if line.startswith("m=")]
        end = media[1] if len(media) > 1 else len(lines)
        lines[end:end] = [f"a={c}" for c in candidates if c] + ["a=end-of-candidates"]
        return "\r\n".join(lines) + "\r\n"

    async def _async_refresh_ice_servers(self) -> None:
        try:
            session = await self.robot.get_camera_client().generate_session(
                auto_start=False
            )
        except LitterRobotException as ex:
            _LOGGER.debug("Could not fetch camera ICE servers: %s", ex)
            return
        self._ice_servers = _ice_servers(session)
        for cred in session.turn_servers:
            if (stun := cred.get("stunUrl")) and (ip := await _async_public_ip(stun)):
                self._public_ip = ip
                break

    @override
    def _async_get_webrtc_client_configuration(self) -> WebRTCClientConfiguration:
        # TURN credentials are short-lived; refresh them for the next viewer.
        self.hass.async_create_task(self._async_refresh_ice_servers())
        return WebRTCClientConfiguration(
            configuration=RTCConfiguration(ice_servers=self._ice_servers)
        )

    @override
    async def async_handle_async_webrtc_offer(
        self, offer_sdp: str, session_id: str, send_message: WebRTCSendMessage
    ) -> None:
        relay = CameraSignalingRelay(self.robot.get_camera_client())
        self._relays[session_id] = relay

        def on_candidate(candidate: dict[str, Any]) -> None:
            send_message(
                WebRTCCandidate(
                    RTCIceCandidateInit(
                        candidate.get("candidate", ""),
                        sdp_mid=candidate.get("sdpMid"),
                        sdp_m_line_index=candidate.get("sdpMLineIndex"),
                    )
                )
            )

        try:
            await relay.start(
                offer_sdp, lambda sdp: send_message(WebRTCAnswer(sdp)), on_candidate
            )
        except LitterRobotException as ex:
            self._relays.pop(session_id, None)
            send_message(WebRTCError("litterrobot_camera_failed", str(ex)))

    @override
    async def async_on_webrtc_candidate(
        self, session_id: str, candidate: RTCIceCandidateInit
    ) -> None:
        if relay := self._relays.get(session_id):
            await relay.send_candidate(
                {
                    "candidate": candidate.candidate,
                    "sdpMid": candidate.sdp_mid or "0",
                    "sdpMLineIndex": candidate.sdp_m_line_index or 0,
                }
            )

    @override
    def close_webrtc_session(self, session_id: str) -> None:
        if relay := self._relays.pop(session_id, None):
            self.hass.async_create_task(relay.close())

    @override
    async def async_will_remove_from_hass(self) -> None:
        for relay in self._relays.values():
            await relay.close()
        self._relays.clear()
        self.hass.data[_CAMERAS].pop(self._whep_token, None)
        await super().async_will_remove_from_hass()
