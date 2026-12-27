"""Everyone's place in a show, for the client's episode list and grid.

Jellyfin gives a user only their own progress, so this asks as an admin:

  GET /<series id>  [{"userId", "name", "episodeId", "percent"}], one row per
                    person who has played any of it, at the episode they played
                    last; percent is 100 once they have watched it

The caller's own Authorization header has to open the series in Jellyfin first,
so only people who can see a show learn who is watching it.
"""

import json
import os
import re
import sys
from concurrent.futures import ThreadPoolExecutor
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.error import HTTPError
from urllib.parse import urlencode
from urllib.request import Request, urlopen

JELLYFIN_URL = os.environ["JELLYFIN_URL"]
PORT = int(os.environ["PORT"])
API_KEY = (Path(os.environ["CREDENTIALS_DIRECTORY"]) / "jellyfin-api-key").read_text().strip()
ADMIN = f'MediaBrowser Token="{API_KEY}"'


def jellyfin(path, authorization=ADMIN, **query):
    req = Request(f"{JELLYFIN_URL}{path}?{urlencode(query)}", headers={"Authorization": authorization})
    with urlopen(req, timeout=30) as res:
        return json.load(res)


def place(user, series):
    """The episode `user` played last; a season marked watched at once counts as its last episode."""
    items = jellyfin(
        "/Items",
        userId=user["Id"],
        parentId=series,
        recursive="true",
        includeItemTypes="Episode",
        sortBy="DatePlayed,ParentIndexNumber,IndexNumber",
        sortOrder="Descending",
        limit=1,
        enableImages="false",
        enableTotalRecordCount="false",
    )["Items"]
    data = items[0]["UserData"] if items else {}
    if not data.get("LastPlayedDate"):
        return None
    return {
        "userId": user["Id"],
        "name": user["Name"],
        "episodeId": items[0]["Id"],
        "percent": round(data.get("PlayedPercentage") or (100 if data["Played"] else 0)),
    }


def places(series):
    users = jellyfin("/Users", isDisabled="false")
    with ThreadPoolExecutor(8) as pool:
        return [p for p in pool.map(lambda u: place(u, series), users) if p]


class Handler(BaseHTTPRequestHandler):
    def do_GET(self):
        m = re.fullmatch(r"/([0-9a-f]{32})", self.path)
        if not m:
            return self.send_error(404)
        try:
            item = jellyfin(f"/Items/{m[1]}", self.headers.get("Authorization", ""))
        except HTTPError as e:
            return self.send_error(e.code)
        except Exception as e:
            return self.fail(e)
        # Given anything but a folder as the parent, Jellyfin searches every library.
        if item["Type"] != "Series":
            return self.send_error(404)
        try:
            body = json.dumps(places(m[1])).encode()
        except Exception as e:
            return self.fail(e)
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def fail(self, e):
        print(f"{self.path}: {e}", file=sys.stderr)
        self.send_error(502)


ThreadingHTTPServer(("127.0.0.1", PORT), Handler).serve_forever()
