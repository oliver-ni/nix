"""What everyone has watched of a show, for the client's episode list and grid.

Jellyfin gives a user only their own progress, so this asks as an admin:

  GET /<series id>  [{"userId", "name", "episodes": {<episode id>: percent}}],
                    one entry per person who has played any of it; percent is
                    100 once they have watched the episode; name is their
                    display name in Kanidm, or their username without one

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
KANIDM_URL = os.environ["KANIDM_URL"]
PORT = int(os.environ["PORT"])
CREDENTIALS = Path(os.environ["CREDENTIALS_DIRECTORY"])
ADMIN = f'MediaBrowser Token="{(CREDENTIALS / "jellyfin-api-key").read_text().strip()}"'
KANIDM = f'Bearer {(CREDENTIALS / "kanidm-token").read_text().strip()}'


def get(url, authorization, timeout=30):
    with urlopen(Request(url, headers={"Authorization": authorization}), timeout=timeout) as res:
        return json.load(res)


def jellyfin(path, authorization=ADMIN, **query):
    return get(f"{JELLYFIN_URL}{path}?{urlencode(query)}", authorization)


def display_names():
    """By username, which is what Jellyfin's users and Kanidm's people share."""
    try:
        people = get(f"{KANIDM_URL}/v1/person", KANIDM, timeout=5)
        return {p["attrs"]["name"][0]: p["attrs"]["displayname"][0] for p in people}
    except Exception as e:
        print(f"no display names: {e}", file=sys.stderr)
        return {}


def played(user, series, filter):
    return jellyfin(
        "/Items",
        userId=user["Id"],
        parentId=series,
        recursive="true",
        includeItemTypes="Episode",
        filters=filter,
        enableImages="false",
        enableTotalRecordCount="false",
    )["Items"]


def progress(user, series, names):
    # Jellyfin ANDs filters, so watched and partly watched take a request each. An
    # episode being rewatched is in both, and one of unknown length has no percentage.
    started = played(user, series, "IsResumable")
    watched = played(user, series, "IsPlayed")
    return {
        "userId": user["Id"],
        "name": names.get(user["Name"].lower(), user["Name"]),
        "episodes": {i["Id"]: round(i["UserData"].get("PlayedPercentage", 0)) for i in started}
        | {i["Id"]: 100 for i in watched},
    }


def everyone(series):
    users = jellyfin("/Users", isDisabled="false")
    names = display_names()
    with ThreadPoolExecutor(8) as pool:
        return [p for p in pool.map(lambda u: progress(u, series, names), users) if p["episodes"]]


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
            body = json.dumps(everyone(m[1])).encode()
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
