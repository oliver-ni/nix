"""Bring the arrs' downloads home from the seedbox slot file by file.

Every POLL_SECONDS, copy each file qBittorrent has finished and home lacks,
the first files of every torrent before later ones, so one large download does
not hold up the start of another. A show's first episode is downloaded first.

Sonarr imports a pack only once the whole torrent is done, so an episode that
lands before that is imported here, as part of the same tracked download.
Whatever this cannot match is left for Sonarr's own import at the end.
"""

import json
import os
import subprocess
import sys
import time
from concurrent.futures import FIRST_COMPLETED, ThreadPoolExecutor, wait
from pathlib import Path
from statistics import median

import requests

env = os.environ

QBITTORRENT_URL = env["QBITTORRENT_URL"]
SONARR_URL = env["SONARR_URL"]
CATEGORIES = json.loads(env["CATEGORIES"])
DOWNLOADS = env["DOWNLOADS"]
LOCAL_DOWNLOADS = Path(env["LOCAL_DOWNLOADS"])
TRANSFERS = int(env["TRANSFERS"])
POLL_SECONDS = int(env["POLL_SECONDS"])
CREDENTIALS = Path(env["CREDENTIALS_DIRECTORY"])

QB_AUTH = tuple((CREDENTIALS / "qbittorrent-auth").read_text().strip().split(":", 1))
SONARR_HEADERS = {"X-Api-Key": (CREDENTIALS / "sonarr-api-key").read_text().strip()}
VIDEO = {".mkv", ".mp4", ".avi", ".m4v", ".ts"}
MAX_PRIORITY = 7
QUEUE_WAIT_SECONDS = 120


def log(*args):
    print(*args, file=sys.stderr, flush=True)


def qb(method, path, **kwargs):
    r = requests.request(method, f"{QBITTORRENT_URL}/api/v2/{path}", auth=QB_AUTH, timeout=60, **kwargs)
    r.raise_for_status()
    return r


def sonarr(method, path, **kwargs):
    r = requests.request(method, f"{SONARR_URL}/api/v3/{path}", headers=SONARR_HEADERS, timeout=120, **kwargs)
    r.raise_for_status()
    return r.json()


def prefer_first_episode(torrent, files):
    videos = [f for f in files if Path(f["name"]).suffix.lower() in VIDEO]
    if len(videos) > 1 and all(f["priority"] == 1 for f in files):
        # Samples and creditless openings are far shorter than an episode.
        typical = median(f["size"] for f in videos)
        videos = [f for f in videos if f["size"] >= typical / 2]
        qb("POST", "torrents/filePrio", data={"hash": torrent["hash"], "id": videos[0]["index"], "priority": MAX_PRIORITY})
        log(f"downloading first: {videos[0]['name']}")


def queued_episodes(torrent):
    """Sonarr's queue rows for the torrent, by episode id. It lists a new
    download at its next refresh, a minute apart, which a file can beat home."""
    while True:
        queue = sonarr("GET", "queue", params={"pageSize": 1000})["records"]
        rows = {q["episodeId"]: q for q in queue if (q.get("downloadId") or "").lower() == torrent["hash"].lower() and q.get("episodeId")}
        if rows or time.time() > torrent["added_on"] + QUEUE_WAIT_SECONDS:
            return rows
        time.sleep(POLL_SECONDS)


def best_quality(file, release):
    """The file's quality, unless only the release title names the source;
    Sonarr reads a missing source as television."""
    def named(q):
        return q["quality"]["source"] not in ("unknown", "television")
    return release if named(release) and not named(file) else file


def import_episode(torrent, path):
    rows = queued_episodes(torrent)
    [current] = qb("GET", "torrents/info", params={"hashes": torrent["hash"]}).json()
    if current["progress"] == 1:
        return
    # Asking by downloadId returns nothing until the torrent is done.
    for item in sonarr("GET", "manualimport", params={"folder": str(path), "filterExistingFiles": "false"}):
        episodes = {e["id"] for e in item.get("episodes") or []}
        if item["rejections"] or not episodes or not episodes <= rows.keys():
            log(f"leaving for Sonarr: {path.name}: {[r['reason'] for r in item['rejections']]}")
            continue
        file = {k: item[k] for k in ("path", "languages", "releaseGroup", "indexerFlags", "releaseType") if k in item}
        file |= {"seriesId": item["series"]["id"], "episodeIds": sorted(episodes), "downloadId": torrent["hash"].upper()}
        file["quality"] = best_quality(item["quality"], rows[min(episodes)]["quality"])
        # copy hardlinks; a move would take the file from under the slot mirror.
        sonarr("POST", "command", json={"name": "ManualImport", "importMode": "copy", "files": [file]})
        log(f"importing early: {path.name}")


def fetch(torrent, name):
    relative = f"{torrent['category']}/{name}"
    local = LOCAL_DOWNLOADS / relative
    subprocess.run(
        ["rclone", "copyto", "--inplace=false", "--size-only", "--multi-thread-streams", "8", f"seedbox:{DOWNLOADS}/{relative}", str(local)],
        check=True,
    )
    log(f"home: {relative}")
    if torrent["category"] == "sonarr" and local.suffix.lower() in VIDEO:
        import_episode(torrent, local)


def missing_files():
    """(rank within its torrent, torrent, name) of every finished file that is
    not at home at its full size."""
    for torrent in qb("GET", "torrents/info").json():
        if torrent["category"] not in CATEGORIES:
            continue
        files = sorted(qb("GET", "torrents/files", params={"hash": torrent["hash"]}).json(), key=lambda f: f["name"])
        for f in files:
            # Unfinished files are listed with the suffix they have on disk.
            f["name"] = f["name"].removesuffix(".!qB")
        if torrent["category"] == "sonarr" and torrent["progress"] < 1:
            prefer_first_episode(torrent, files)
        for rank, f in enumerate(files):
            local = LOCAL_DOWNLOADS / torrent["category"] / f["name"]
            if f["progress"] == 1 and not (local.is_file() and local.stat().st_size == f["size"]):
                yield rank, torrent, f["name"]


def main():
    running = {}
    with ThreadPoolExecutor(TRANSFERS) as pool:
        while True:
            try:
                for _, torrent, name in sorted(missing_files(), key=lambda m: m[0]):
                    key = (torrent["hash"], name)
                    if len(running) < TRANSFERS and key not in running:
                        running[key] = pool.submit(fetch, torrent, name)
            except requests.RequestException as e:
                log(f"could not read the slot: {e}")

            if running:
                wait(running.values(), timeout=POLL_SECONDS, return_when=FIRST_COMPLETED)
            else:
                time.sleep(POLL_SECONDS)
            for key, future in list(running.items()):
                if future.done():
                    del running[key]
                    if future.exception():
                        log(f"failed: {key[1]}: {future.exception()}")
                        time.sleep(1)


if __name__ == "__main__":
    main()
