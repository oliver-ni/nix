"""What each Sonarr/Radarr search found and why it was turned down, for jellyfin-client's Requests page.

Neither app keeps why it rejected a release: the decisions of a search only go to its debug
log (on by default), which rolls over. This reads those logs through the apps' API, so it
never causes a search, and keeps the latest searches in OUTPUT, with the apps' own ids:

  [{"app": "sonarr", "seriesId": 12, "episodeIds": [345, 346], "at": <time>,
    "releases": [{"title": "...", "rejections": ["WEBDL-720p is not wanted in profile"]}]},
   {"app": "radarr", "movieId": 7, "at": <time>, "releases": [...]}]

A release without rejections was accepted.
"""

import json
import os
import re
import sys
from collections import Counter
from datetime import UTC, datetime
from pathlib import Path
from urllib.request import Request, urlopen

ARRS = json.loads(os.environ["ARRS"])
OUTPUT = Path(os.environ["OUTPUT"])
CREDENTIALS = Path(os.environ["CREDENTIALS_DIRECTORY"])

LINE = re.compile(r"(\d{4}-\d\d-\d\d \d\d:\d\d:\d\d\.\d)\|\w+\|(\w+)\|(.*)")
SEARCH = re.compile(r"Total of \d+ reports were found for \[(.*)\] from (\d+) indexers")
EPISODES = re.compile(r"(.*) : S(\d+)(?:E(\d+).*)?")
DECISION = re.compile(r"Release '(.*)' from '.*?' (?:accepted|rejected for the following reasons: (.*))")
REJECTION = re.compile(r"(?:^|, )\[(?:Permanent|Temporary)\] ")


def utc(time):
    """`time`, in the server's zone unless it names one, so that times sort as text."""
    return datetime.fromisoformat(time).astimezone(UTC).isoformat(timespec="milliseconds")


def searches(lines):
    """What was searched for in the logs, when, and the releases it found."""
    found = []
    pending = releases = None
    for line in lines:
        if not (m := LINE.match(line)):
            continue
        logger, message = m[2], m[3]
        if logger == "ReleaseSearchService" and (s := SEARCH.match(message)):
            # Logged as the last indexer answers, right before the releases are judged, so an RSS
            # sync during the wait isn't taken for the search.
            releases = None
            # With every indexer switched off or backed off, nothing was looked for.
            pending = (s[1], utc(m[1])) if s[2] != "0" else None
        elif logger == "DownloadDecisionMaker":
            if message == "No results found" or message.startswith("Processing ") and message.endswith(" releases"):
                # Without a search before it, this is an RSS sync.
                releases = None
                if pending:
                    releases = []
                    found.append((*pending, releases))
                    pending = None
            elif releases is not None and (d := DECISION.match(message)):
                releases.append({"title": d[1], "rejections": [r for r in REJECTION.split(d[2] or "") if r]})
    return found


class Arr:
    def __init__(self, name):
        self.url = ARRS[name]
        self.key = (CREDENTIALS / f"{name}-api-key").read_text().strip()

    def get(self, path):
        with urlopen(Request(f"{self.url}/api/v3/{path}", headers={"X-Api-Key": self.key}), timeout=60) as res:
            return res.read().decode()

    def ids(self, path):
        """Title -> id, without titles that two entries share: the log can't tell them apart."""
        entries = json.loads(self.get(path))
        count = Counter(e["title"] for e in entries)
        return {e["title"]: e["id"] for e in entries if count[e["title"]] == 1}

    def searches(self):
        files = [f for f in json.loads(self.get("log/file")) if ".debug" in f["filename"]]
        files.sort(key=lambda f: f["lastWriteTime"])
        return searches(line for f in files for line in self.get(f"log/file/{f['filename']}").splitlines())


def films(arr):
    ids = arr.ids("movie")
    return [
        {"app": "radarr", "movieId": ids[title], "at": at, "releases": releases}
        for title, at, releases in arr.searches()
        if title in ids
    ]


def shows(arr):
    ids = arr.ids("series")
    out = []
    episodes = {}
    for name, at, releases in arr.searches():
        if not (m := EPISODES.fullmatch(name)) or m[1] not in ids:
            continue
        series = ids[m[1]]
        if series not in episodes:
            episodes[series] = json.loads(arr.get(f"episode?seriesId={series}"))
        if covered := [e["id"] for e in episodes[series] if covers(m[2], m[3], at, e)]:
            out.append({"app": "sonarr", "seriesId": series, "episodeIds": covered, "at": at, "releases": releases})
    return out


def covers(season, number, at, episode):
    """Whether a search for `season`, or its episode `number`, is for `episode`. Searches go by the
    numbers releases use, which can differ from Sonarr's own."""

    def released(scene, own):
        return episode[own] if episode.get(scene) is None else episode[scene]

    if released("sceneSeasonNumber", "seasonNumber") != int(season):
        return False
    if number is not None:
        return released("sceneEpisodeNumber", "episodeNumber") == int(number)
    # A season search leaves out what hadn't aired yet.
    aired = episode.get("airDateUtc")
    return aired is not None and datetime.fromisoformat(aired) <= datetime.fromisoformat(at)


def title(search):
    return search["app"], search.get("seriesId", search.get("movieId"))


def repeats(later, earlier):
    """Whether `later`, of the same title, ran `earlier` again: a season's search covers more as it airs.

    It doesn't replace one episode's search, since it may have left that episode out: the log
    doesn't say which of the season's episodes it was for.
    """
    now, before = set(later.get("episodeIds", [])), set(earlier.get("episodeIds", []))
    return now == before or len(before) > 1 and before < now


def latest(searches):
    """`searches` without those a later one repeated; of two copies, the first stays."""
    kept = {}
    for s in sorted(searches, key=lambda s: s["at"], reverse=True):
        later = kept.setdefault(title(s), [])
        if not any(repeats(k, s) for k in later):
            later.append(s)
    return [s for later in kept.values() for s in later]


def stored():
    if not OUTPUT.exists():
        return []
    out = json.loads(OUTPUT.read_text())
    if isinstance(out, list):
        return out
    # Written before searches were a list; what they found may have left the logs since.
    return [
        {"app": "sonarr", "seriesId": int(id), "episodeIds": s["episodes"], "at": utc(s["at"]), "releases": s["releases"]}
        for id, found in out["tv"].items()
        for s in found.values()
        if s["episodes"]
    ] + [
        {"app": "radarr", "movieId": int(id), "at": utc(s["at"]), "releases": s["releases"]}
        for id, s in out["movie"].items()
    ]


def main():
    found = []
    failed = False
    for name in ARRS:
        try:
            found += shows(Arr(name)) if name == "sonarr" else films(Arr(name))
        except OSError as e:
            print(f"{name}: {e}", file=sys.stderr)
            failed = True
    temp = OUTPUT.with_suffix(".tmp")
    temp.write_text(json.dumps(latest(found + stored())))
    temp.replace(OUTPUT)
    sys.exit(failed)


if __name__ == "__main__":
    main()
