"""What each Sonarr/Radarr search found and why it was turned down, for jellyfin-client's Requests page.

Neither app keeps why it rejected a release: the decisions of a search only go to its debug
log (on by default), which rolls over. This reads those logs through the apps' API, so it
never causes a search, and keeps the latest run of each search in OUTPUT:

  [{"seriesId": 12, "seasonNumber": 2, "episodeNumber": 5, "absoluteEpisodeNumber": 17,
    "episodeIds": [345], "at": <time>,
    "releases": [{"title": "...", "rejections": ["WEBDL-720p is not wanted in profile"]}]},
   {"movieId": 7, "at": <time>, "releases": [...]}]

The ids are Sonarr's and Radarr's, the numbers those searched for, null in a season's search.
A release without rejections was accepted.
"""

import json
import os
import re
import sys
from collections import Counter
from datetime import datetime
from http.client import IncompleteRead
from pathlib import Path
from urllib.request import Request, urlopen

ARRS = json.loads(os.environ["ARRS"])
OUTPUT = Path(os.environ["OUTPUT"])
CREDENTIALS = Path(os.environ["CREDENTIALS_DIRECTORY"])

LINE = re.compile(r"(\d{4}-\d\d-\d\d \d\d:\d\d:\d\d\.\d)\|\w+\|(\w+)\|(.*)")
SEARCH = re.compile(r"Total of \d+ reports were found for \[(.*)\] from (\d+) indexers")
EPISODES = re.compile(r"(.*) : S(\d+)(?:E(\d+)(?: \((\d+)\))?.*)?")
KEY = "movieId", "seriesId", "seasonNumber", "episodeNumber"
DECISION = re.compile(r"Release '(.*)' from '.*?' (?:accepted|rejected for the following reasons: (.*))")
REJECTION = re.compile(r"(?:^|, )\[(?:Permanent|Temporary)\] ")


def searches(lines):
    """The latest run of each search in the logs, by what was searched for."""
    found = {}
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
            pending = (s[1], datetime.fromisoformat(m[1]).astimezone()) if s[2] != "0" else None
        elif logger == "DownloadDecisionMaker":
            if message == "No results found" or message.startswith("Processing ") and message.endswith(" releases"):
                # Without a search before it, this is an RSS sync.
                releases = None
                if pending:
                    releases = []
                    found[pending[0]] = {"at": pending[1].isoformat(), "releases": releases}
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

    def log(self, name):
        try:
            return self.get(f"log/file/{name}")
        except IncompleteRead as e:
            # The arrs cut the answer short when the file grows while they send it. The next run
            # reads the rest.
            return e.partial.rpartition(b"\n")[0].decode()

    def searches(self):
        files = [f for f in json.loads(self.get("log/file")) if ".debug" in f["filename"]]
        files.sort(key=lambda f: f["lastWriteTime"])
        return searches(line for f in files for line in self.log(f["filename"]).splitlines())


def films(arr):
    ids = arr.ids("movie")
    return [{"movieId": ids[title], **search} for title, search in arr.searches().items() if title in ids]


def shows(arr):
    ids = arr.ids("series")
    out = []
    episodes = {}
    for name, search in arr.searches().items():
        if not (m := EPISODES.fullmatch(name)) or m[1] not in ids:
            continue
        series = ids[m[1]]
        if series not in episodes:
            episodes[series] = json.loads(arr.get(f"episode?seriesId={series}"))
        season, number, absolute = (n and int(n) for n in m.groups()[1:])
        out.append({
            "seriesId": series,
            "seasonNumber": season,
            "episodeNumber": number,
            "absoluteEpisodeNumber": absolute,
            "episodeIds": [e["id"] for e in episodes[series] if covers(m[2], m[3], search["at"], e)],
            **search,
        })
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


def main():
    out = json.loads(OUTPUT.read_text()) if OUTPUT.exists() else []
    failed = False
    for name in ARRS:
        try:
            out += shows(Arr(name)) if name == "sonarr" else films(Arr(name))
        except OSError as e:
            print(f"{name}: {e}", file=sys.stderr)
            failed = True
    temp = OUTPUT.with_suffix(".tmp")
    temp.write_text(json.dumps(list({tuple(s.get(k) for k in KEY): s for s in out}.values())))
    temp.replace(OUTPUT)
    sys.exit(failed)


if __name__ == "__main__":
    main()
