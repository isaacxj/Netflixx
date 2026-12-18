"""Netflix's official weekly Top 10 for one country, as a small JSON list the TV app reads.

Netflix publishes every country's weekly Top 10 as one ~34 MB TSV, too heavy for a TV.
This keeps only the newest week for COUNTRY, matches each title to TMDB through Seerr
(so the app can show posters and open the title), and serves it:

    GET /netflix     {"source", "country", "week", "updated", "items": [...]}
    GET /health      "ok"

Each item: rank, category ("tv" or "movie"), title, season, weeksInTop10, tmdbId (or null
when Seerr found no match). Netflix updates the file on Tuesdays; it's checked every
REFRESH_HOURS and only downloaded again when it has changed; a failed download is retried after RETRY_MINUTES. Standard library only.
"""

import csv
import io
import json
import os
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
from datetime import datetime, timezone
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

TSV_URL = "https://www.netflix.com/tudum/top10/data/all-weeks-countries.tsv"
COUNTRY = os.environ.get("COUNTRY", "US").upper()
SEERR_URL = os.environ.get("SEERR_URL", "http://seerr:5055").rstrip("/")
SEERR_SETTINGS = os.environ.get("SEERR_SETTINGS", "/seerr/settings.json")
DATA = os.environ.get("DATA_DIR", "/data")
PORT = int(os.environ.get("PORT", "5056"))
REFRESH_HOURS = float(os.environ.get("REFRESH_HOURS", "6"))
RETRY_MINUTES = float(os.environ.get("RETRY_MINUTES", "15"))
UA = {"User-Agent": "netflixx-top10/1.0"}

FEED = os.path.join(DATA, "netflix.json")
MATCHES = os.path.join(DATA, "tmdb-matches.json")  # "movie|Title" -> tmdb id or null

feed_lock = threading.Lock()
feed = None


def log(msg):
    print(time.strftime("%Y-%m-%d %H:%M:%S"), msg, flush=True)


def load_json(path, default):
    try:
        with open(path) as f:
            return json.load(f)
    except (OSError, ValueError):
        return default


def save_json(path, value):
    tmp = path + ".tmp"
    with open(tmp, "w") as f:
        json.dump(value, f, ensure_ascii=False, indent=1)
    os.replace(tmp, path)


def latest_week(last_modified):
    """Download the TSV (unless unchanged) and return (rows of the newest week, Last-Modified)."""
    req = urllib.request.Request(TSV_URL, headers=dict(UA))
    if last_modified:
        req.add_header("If-Modified-Since", last_modified)
    try:
        resp = urllib.request.urlopen(req, timeout=30)
    except urllib.error.HTTPError as e:
        if e.code == 304:
            return None, last_modified
        raise
    rows, week = [], ""
    with resp:
        reader = csv.DictReader(io.TextIOWrapper(resp, encoding="utf-8"), delimiter="\t")
        for row in reader:
            if row["country_iso2"] != COUNTRY:
                continue
            if row["week"] > week:
                week, rows = row["week"], []
            if row["week"] == week:
                rows.append(row)
        return rows, resp.headers.get("Last-Modified")


def seerr_key():
    return load_json(SEERR_SETTINGS, {}).get("main", {}).get("apiKey", "")


def normalize(s):
    return "".join(ch for ch in s.lower() if ch.isalnum())


def seerr_get(path, key):
    req = urllib.request.Request(f"{SEERR_URL}/api/v1/{path}", headers={**UA, "X-Api-Key": key})
    with urllib.request.urlopen(req, timeout=30) as resp:
        return json.load(resp)


def on_netflix(media_type, tmdb_id, key):
    """Whether TMDB lists the title as streaming on Netflix in COUNTRY."""
    details = seerr_get(f"{media_type}/{tmdb_id}", key)
    for region in details.get("watchProviders") or []:
        if region.get("iso_3166_1") == COUNTRY:
            offers = (region.get("flatrate") or []) + (region.get("ads") or [])
            return any((o.get("name") or "").startswith("Netflix") for o in offers)
    return False


def tmdb_match(title, media_type, key):
    """Best TMDB id for a Netflix title via Seerr's search. Titles repeat (three films
    called "The Kitchen"), so among the likely candidates the one TMDB says is on Netflix
    here wins; then an exact title match; then TMDB popularity."""
    # Seerr rejects reserved characters it hasn't been sent percent-encoded, ' and ! included.
    results = seerr_get(f"search?page=1&query={urllib.parse.quote(title, safe='')}", key).get("results", [])
    results = [r for r in results if r.get("mediaType") == media_type]
    if not results:
        return None
    want = normalize(title)

    def exact(r):
        names = (r.get("title"), r.get("name"), r.get("originalTitle"), r.get("originalName"))
        return any(n and normalize(n) == want for n in names)

    candidates = sorted(results[:6], key=lambda r: (not exact(r), -(r.get("popularity") or 0)))
    for r in candidates:
        try:
            if on_netflix(media_type, r["id"], key):
                return r["id"]
        except Exception as e:
            log(f"details failed for {media_type}/{r['id']}: {e}")
    return candidates[0]["id"]


def build(rows, week):
    key = seerr_key()
    matches = load_json(MATCHES, {})
    items = []
    for row in sorted(rows, key=lambda r: (r["category"], int(r["weekly_rank"]))):
        media_type = "tv" if row["category"].upper().startswith("TV") else "movie"
        title = row["show_title"]
        cache_key = f"{media_type}|{title}"
        if cache_key not in matches or matches[cache_key] is None:
            try:
                matches[cache_key] = tmdb_match(title, media_type, key)
            except Exception as e:  # Seerr down: leave unmatched, retry next refresh
                log(f"search failed for {title!r}: {e}")
                matches[cache_key] = None
        season = row.get("season_title") or ""
        items.append({
            "rank": int(row["weekly_rank"]),
            "category": media_type,
            "title": title,
            "season": None if season in ("", "N/A") else season,
            "weeksInTop10": int(row.get("cumulative_weeks_in_top_10") or 0),
            "tmdbId": matches[cache_key],
        })
    save_json(MATCHES, matches)
    return {
        "source": "netflix",
        "country": COUNTRY,
        "week": week,
        "updated": datetime.now(timezone.utc).isoformat(timespec="seconds"),
        "items": items,
    }


def refresh():
    global feed
    with feed_lock:
        current = feed
    rows, last_modified = latest_week((current or {}).get("lastModified"))
    if rows is None:
        if not any(i["tmdbId"] is None for i in current["items"]):
            log("Netflix Top 10 unchanged")
            return
        rows = current["rows"]  # unchanged, but retry the titles Seerr didn't match
    if not rows:
        log(f"no rows for country {COUNTRY}")
        return
    new = build(rows, rows[0]["week"])
    new["lastModified"] = last_modified
    new["rows"] = rows
    save_json(FEED, new)
    with feed_lock:
        feed = new
    missing = sum(i["tmdbId"] is None for i in new["items"])
    log(f"week {new['week']}: {len(new['items'])} titles, {missing} without a TMDB match")


def refresher():
    while True:
        try:
            refresh()
            wait = REFRESH_HOURS * 3600
        except Exception as e:
            wait = RETRY_MINUTES * 60
            log(f"refresh failed, trying again in {RETRY_MINUTES:g} min: {e}")
        time.sleep(wait)


class Handler(BaseHTTPRequestHandler):
    def do_GET(self):
        path = urllib.parse.urlparse(self.path).path.rstrip("/")
        if path == "/health":
            return self.send(200, "text/plain", b"ok")
        if path != "/netflix":
            return self.send(404, "text/plain", b"not found")
        with feed_lock:
            current = feed
        if not current:
            return self.send(503, "text/plain", b"first download still running")
        body = {k: v for k, v in current.items() if k not in ("lastModified", "rows")}
        self.send(200, "application/json", json.dumps(body, ensure_ascii=False).encode())

    def send(self, code, ctype, body):
        self.send_response(code)
        self.send_header("Content-Type", f"{ctype}; charset=utf-8")
        self.send_header("Cache-Control", "max-age=3600")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *args):
        pass


if __name__ == "__main__":
    os.makedirs(DATA, exist_ok=True)
    feed = load_json(FEED, None)
    threading.Thread(target=refresher, daemon=True).start()
    log(f"serving Netflix Top 10 ({COUNTRY}) on :{PORT}")
    ThreadingHTTPServer(("", PORT), Handler).serve_forever()
