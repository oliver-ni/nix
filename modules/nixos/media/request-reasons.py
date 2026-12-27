"""Why each Sonarr/Radarr search downloaded nothing, for jellyfin-client's Requests page.

Neither app keeps why it turned a release down: the decisions of a search only go to its
debug log (on by default), which rolls over. This reads those logs through the apps' API, so
it never causes a search, and keeps the apps' own messages per season or film in OUTPUT:

  {"tv": {<Sonarr series id>: {<season>: {"at": <search time>, "reason": "No copies found"}}},
   "movie": {<Radarr movie id>: {"at": <search time>, "reason": "WEBDL-720p is not wanted in profile (4 releases)"}}}

`reason` has a line per message, and is null when the latest search accepted a release.
"""

import json
import os
import re
import sys
from collections import Counter
from datetime import datetime, timedelta
from pathlib import Path
from urllib.request import Request, urlopen

ARRS = json.loads(os.environ["ARRS"])
OUTPUT = Path(os.environ["OUTPUT"])
CREDENTIALS = Path(os.environ["CREDENTIALS_DIRECTORY"])

# A season is searched as a pack and then episode by episode; searches this close are one.
SAME_SEARCH = timedelta(hours=1)

LINE = re.compile(r"(\d{4}-\d\d-\d\d \d\d:\d\d:\d\d\.\d)\|\w+\|(\w+)\|(.*)")
SEARCH = re.compile(r"Total of \d+ reports were found for \[(.*)\] from (\d+) indexers")
SEASON = re.compile(r"(.*) : S(\d+)(?:E\d+.*)?")
DECISION = re.compile(r"Release '(.*)' from '.*?' (?:(accepted)|rejected for the following reasons: (.*))")

# Releases of something else than what was searched for.
IRRELEVANT = re.compile(
    r"Unknown (Series|Movie)|Wrong (series|season|episode|movie)|matches an alias|Unable to (parse|identify)"
    r"|Episode wasn't requested|not monitored|Full season pack"
)
# Set against what is already here, which says nothing about the episodes that are missing.
OWNED = re.compile(r"Existing file|Episode file on disk|grab event in history|in queue|grabbed and imported")
EPISODE = re.compile(r"S\d+ ?E\d+| - \d+", re.I)
REJECTION = re.compile(r"(?:^|, )\[(?:Permanent|Temporary)\] ")
# A search can turn up a dozen different messages; the page has room for a few.
SHOWN = 2


def reason(releases):
    """The messages behind a search's {release: its rejections, or None when accepted}, with how many releases got each."""
    if None in releases.values():
        return None
    if not releases:
        return "No copies found"
    relevant = [
        r for t, r in releases.items() if not IRRELEVANT.search(r) and not (OWNED.search(r) and EPISODE.search(t))
    ]
    count = Counter(m for r in relevant or releases.values() for m in dict.fromkeys(REJECTION.split(r)) if m)
    messages = [m for m, _ in count.most_common()]
    if relevant:
        messages = [m for m in messages if not OWNED.search(m)] or messages
    else:
        # Nothing else held against another title or season says anything about this one.
        messages = [m for m in messages if IRRELEVANT.search(m) or OWNED.search(m)]
    lines = [f"{m} ({count[m]} release{'s' if count[m] > 1 else ''})" for m in messages[:SHOWN]]
    if len(messages) > SHOWN:
        lines.append(f"{len(messages) - SHOWN} more")
    return "\n".join(lines)


def judge(releases, title, rejections):
    """Adds a verdict. A release comes up in several searches: once accepted it stays so, and an
    episode search turning down a pack doesn't replace what the season search held against it."""
    if title not in releases or releases[title] and not (rejections and IRRELEVANT.search(rejections)):
        releases[title] = rejections


def searches(lines):
    """The latest search of each title in the logs: {bracketed name or (name, season): (at, releases)}."""
    found = {}
    pending = current = None
    for line in lines:
        if not (m := LINE.match(line)):
            continue
        logger, message = m[2], m[3]
        if logger == "ReleaseSearchService" and (s := SEARCH.match(message)):
            # Logged as the last indexer answers, right before the releases are judged, so an RSS
            # sync during the wait isn't taken for the search.
            pending = current = None
            # With every indexer switched off or backed off, nothing was looked for.
            if s[2] == "0":
                continue
            season = SEASON.fullmatch(s[1])
            key = (season[1], int(season[2])) if season else s[1]
            pending = (key, datetime.fromisoformat(m[1]))
        elif logger == "DownloadDecisionMaker":
            if message == "No results found" or message.startswith("Processing ") and message.endswith(" releases"):
                # Without a search before it, this is an RSS sync.
                current = None
                if pending:
                    key, at = pending
                    previous = found.get(key)
                    current = previous[1] if previous and at - previous[0] < SAME_SEARCH else {}
                    found[key] = (at, current)
                    pending = None
            elif current is not None and (d := DECISION.match(message)):
                judge(current, d[1], d[3])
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
        return {e["title"]: str(e["id"]) for e in entries if count[e["title"]] == 1}

    def seasons(self, series):
        """Season as releases number it, which is what gets searched -> seasons as Sonarr lists them."""
        seasons = {}
        for e in json.loads(self.get(f"episode?seriesId={series}")):
            released = e.get("sceneSeasonNumber")
            seasons.setdefault(e["seasonNumber"] if released is None else released, set()).add(e["seasonNumber"])
        return seasons

    def searches(self):
        files = [f for f in json.loads(self.get("log/file")) if ".debug" in f["filename"]]
        files.sort(key=lambda f: f["lastWriteTime"])
        return searches(line for f in files for line in self.get(f"log/file/{f['filename']}").splitlines())


def entry(at, releases):
    return {"at": at.isoformat(), "reason": reason(releases)}


def films(arr):
    ids = arr.ids("movie")
    return {ids[k]: entry(*search) for k, search in arr.searches().items() if k in ids}


def shows(arr):
    ids = arr.ids("series")
    found = {}
    for key, (at, releases) in sorted(arr.searches().items(), key=lambda kv: kv[1][0]):
        if not isinstance(key, tuple) or key[0] not in ids:
            continue
        found.setdefault(ids[key[0]], []).append((key[1], at, releases))
    out = {}
    for series, runs in found.items():
        numbering = arr.seasons(series)
        seasons = {}
        for searched, at, releases in runs:
            for season in numbering.get(searched, ()):
                last = seasons.get(season)
                merged = dict(last[1]) if last and at - last[0] < SAME_SEARCH else {}
                for title, rejections in releases.items():
                    judge(merged, title, rejections)
                seasons[season] = (at, merged)
        out[series] = {str(n): entry(*search) for n, search in seasons.items()}
    return out


def main():
    out = json.loads(OUTPUT.read_text()) if OUTPUT.exists() else {"tv": {}, "movie": {}}
    failed = False
    for name in ARRS:
        try:
            if name == "sonarr":
                for series, seasons in shows(Arr(name)).items():
                    out["tv"].setdefault(series, {}).update(seasons)
            else:
                out["movie"].update(films(Arr(name)))
        except OSError as e:
            print(f"{name}: {e}", file=sys.stderr)
            failed = True
    temp = OUTPUT.with_suffix(".tmp")
    temp.write_text(json.dumps(out))
    temp.replace(OUTPUT)
    sys.exit(failed)


if __name__ == "__main__":
    main()
