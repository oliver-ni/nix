"""Why each Sonarr/Radarr search downloaded nothing, for jellyfin-client's Requests page.

Neither app keeps why it turned a release down: the decisions of a search only go to its
debug log (on by default), which rolls over. This reads those logs through the apps' API, so
it never causes a search, and keeps one short reason per season or film in OUTPUT:

  {"tv": {<Sonarr series id>: {<season>: {"at": <search time>, "reason": "No copies found"}}},
   "movie": {<Radarr movie id>: {"at": <search time>, "reason": "Only 720p copies"}}}

`reason` is null when the latest search accepted a release.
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
SEARCH = re.compile(r"Searching indexers for \[(.*)\]\. (\d+) active indexers")
SEASON = re.compile(r"(.*) : S(\d+)(?:E\d+.*)?")
DECISION = re.compile(r"Release '(.*)' from '.*?' (?:(accepted)|rejected for the following reasons: (.*))")

# Releases of something else than what was searched for.
IRRELEVANT = re.compile(
    r"Unknown (Series|Movie)|Wrong (series|season|episode|movie)|matches an alias|Unable to (parse|identify)"
    r"|Episode wasn't requested|not monitored|Full season"
)
# Set against what is already here. A pack for a season with a few episodes missing gets these beside
# the reason it was refused; alone, or on a single episode, they mean nothing new was found.
OWNED = re.compile(
    r"Existing file|Episode file on disk|Season pack does not meet|grab event in history|in queue|grabbed and imported"
)
EPISODE = re.compile(r"S\d+ ?E\d+| - \d+", re.I)
KINDS = [
    (r"\] ([^\]]+) is not wanted in profile", None),
    (r"is wanted, but found", "wrong-language"),
    (r"Hardcode subs", "hard-subbed"),
    (r"larger than maximum", "oversized"),
    (r"smaller than minimum", "undersized"),
    (r"Custom Formats .* have score", "low-rated"),
    (r"Not enough seeders", "unseeded"),
    (r"blocklisted", "previously failed"),
    (r"Multi-season", "multi-season"),
]


def quality(name):
    """`WEBDL-720p` as `720p`; from 1080p up the source is what was refused: `1080p Blu-ray`."""
    if not (m := re.fullmatch(r"(\w+)-((\d+)p.*)", name)):
        return {"SDTV": "SD"}.get(name, name)
    if int(m[3]) < 1080 or "Remux" in m[2]:
        return m[2]
    return f"{m[2]} {({'Bluray': 'Blu-ray', 'WEBDL': 'web', 'WEBRip': 'web', 'HDTV': 'TV'}).get(m[1], m[1])}"


def kind(release, rejections):
    """What kept a release from being downloaded; None when it holds nothing that was missing."""
    owned = OWNED.search(rejections)
    if owned and EPISODE.search(release):
        return None
    for pattern, label in KINDS:
        if m := re.search(pattern, rejections):
            return label or quality(m[1])
    return None if owned else "unsuitable"


def reason(releases):
    """One line for a search's {release: its rejections, or None when accepted}."""
    if None in releases.values():
        return None
    relevant = {t: r for t, r in releases.items() if not IRRELEVANT.search(r)}
    kinds = Counter(k for t, r in relevant.items() if (k := kind(t, r)))
    if not kinds:
        return "No new copies found" if relevant else "No copies found"
    top = [k for k, _ in kinds.most_common(2)]
    return f"{'Only' if len(kinds) <= 2 else 'Mostly'} {' and '.join(top)} copies"


def searches(lines):
    """The latest search of each title in the logs: {bracketed name or (name, season): (at, releases)}."""
    found = {}
    pending = current = None
    for line in lines:
        if not (m := LINE.match(line)):
            continue
        logger, message = m[2], m[3]
        if logger == "ReleaseSearchService" and (s := SEARCH.match(message)):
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
                # The episode searches turn down the packs that the season search judged.
                if d[2] or d[1] not in current or not IRRELEVANT.search(d[3]):
                    current[d[1]] = None if d[2] else d[3]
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

    def searches(self):
        files = [f for f in json.loads(self.get("log/file")) if ".debug" in f["filename"]]
        files.sort(key=lambda f: f["lastWriteTime"])
        return searches(line for f in files for line in self.get(f"log/file/{f['filename']}").splitlines())


def update(entries, key, at, releases):
    entries[key] = {"at": at.isoformat(), "reason": reason(releases)}


def main():
    out = json.loads(OUTPUT.read_text()) if OUTPUT.exists() else {"tv": {}, "movie": {}}
    failed = False
    for name in ARRS:
        try:
            arr = Arr(name)
            found = arr.searches()
            ids = arr.ids("series" if name == "sonarr" else "movie")
        except OSError as e:
            print(f"{name}: {e}", file=sys.stderr)
            failed = True
            continue
        kept = out["tv" if name == "sonarr" else "movie"]
        for key, (at, releases) in found.items():
            if name == "radarr" and key in ids:
                update(kept, ids[key], at, releases)
            elif name == "sonarr" and isinstance(key, tuple) and key[0] in ids:
                update(kept.setdefault(ids[key[0]], {}), str(key[1]), at, releases)
    temp = OUTPUT.with_suffix(".tmp")
    temp.write_text(json.dumps(out))
    temp.replace(OUTPUT)
    sys.exit(failed)


if __name__ == "__main__":
    main()
