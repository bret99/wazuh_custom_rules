#!/usr/bin/env python3
"""
systeminfocollect.py (Linux) — incremental browser-history collector
modelled after the Windows PowerShell collector (systeminfocollect.bat).

Behaviour parity with Windows:
  * a per-browser/per-profile WATERMARK is stored in a JSON state file, so only
    NEW visits are collected on every run (WHERE visit_time > watermark);
  * on the very first run an initial lookback (default 60 minutes) is used,
    exactly like $InitialLookbackMinutes on Windows;
  * the output log can be cleared / rotated freely: collection continues from
    the state watermark, so nothing is lost and nothing is duplicated;
  * state is saved per profile even when the output file was emptied.

Output: one JSON object per line, Windows-compatible field names:
    timestamp, url, user, browser, profile, title, dstuser, host

Config (environment, all optional):
  SIC_OUTPUT          output file           (default /var/log/systeminfocollect.json)
  SIC_LOG             collector log         (default /var/log/systeminfocollect.log)
  SIC_STATE           state file            (default /var/lib/systeminfocollect/state.json)
  SIC_LOOKBACK_MIN    initial lookback, min (default 60)
  SIC_BATCH_LIMIT     rows per DB per run   (default 5000)
  SIC_MAX_ROWS        hard cap per source   (default 2000000)
"""
import glob
import hashlib
import json
import logging
import os
import pwd
import shutil
import sqlite3
import tempfile
from datetime import datetime, timedelta, timezone

OUTPUT_FILE = os.environ.get("SIC_OUTPUT", "/var/log/systeminfocollect.json")
LOG_FILE = os.environ.get("SIC_LOG", "/var/log/systeminfocollect.log")
STATE_FILE = os.environ.get("SIC_STATE", "/var/lib/systeminfocollect/state.json")
LOOKBACK_MIN = int(os.environ.get("SIC_LOOKBACK_MIN", "60"))
BATCH_LIMIT = int(os.environ.get("SIC_BATCH_LIMIT", "5000"))
MAX_ROWS = int(os.environ.get("SIC_MAX_ROWS", "2000000"))

CHROME_EPOCH_OFFSET = 11644473600  # seconds 1601-01-01 .. 1970-01-01

log = logging.getLogger("systeminfocollect")
log.setLevel(logging.INFO)
_fmt = logging.Formatter("%(asctime)s - %(levelname)s - %(message)s")
for _h in (logging.FileHandler(LOG_FILE), logging.StreamHandler()):
    try:
        _h.setFormatter(_fmt)
        log.addHandler(_h)
    except Exception:
        pass


# --------------------------------------------------------------------------- #
#  Time helpers.  All engines store different epochs; we also need the raw
#  integer back to store it as a watermark.
# --------------------------------------------------------------------------- #
def _fmt_utc(dt):
    return dt.strftime("%Y-%m-%dT%H:%M:%SZ")


def chrome_to_utc(v):
    try:
        return _fmt_utc(datetime.fromtimestamp(int(v) // 1_000_000 - CHROME_EPOCH_OFFSET,
                                               tz=timezone.utc))
    except (TypeError, ValueError, OverflowError, OSError):
        return None


def us_to_utc(v):
    try:
        return _fmt_utc(datetime.fromtimestamp(int(v) / 1_000_000, tz=timezone.utc))
    except (TypeError, ValueError, OverflowError, OSError):
        return None


def ms_to_utc(v):
    try:
        return _fmt_utc(datetime.fromtimestamp(int(v) / 1000, tz=timezone.utc))
    except (TypeError, ValueError, OverflowError, OSError):
        return None


def s_to_utc(v):
    try:
        return _fmt_utc(datetime.fromtimestamp(int(v), tz=timezone.utc))
    except (TypeError, ValueError, OverflowError, OSError):
        return None


# default watermarks for the very first run (per epoch)
def default_watermarks():
    start = datetime.now(tz=timezone.utc) - timedelta(minutes=LOOKBACK_MIN)
    us = int(start.timestamp() * 1_000_000)
    s = int(start.timestamp())
    ms = int(start.timestamp() * 1000)
    chrome = (s + CHROME_EPOCH_OFFSET) * 1_000_000
    return {"us": us, "s": s, "ms": ms, "chrome": chrome}


# --------------------------------------------------------------------------- #
#  Safe SQLite copy (preserve WAL/SHM), isolated temp dir.
# --------------------------------------------------------------------------- #
def safe_copy(src):
    tmpdir = tempfile.mkdtemp(prefix="sic_")
    dst = os.path.join(tmpdir, "db.sqlite")
    try:
        shutil.copy2(src, dst)
        for sfx in ("-wal", "-shm"):
            if os.path.exists(src + sfx):
                shutil.copy2(src + sfx, dst + sfx)
        return dst, tmpdir
    except Exception as e:
        log.warning("copy failed for %s: %s", src, e)
        shutil.rmtree(tmpdir, ignore_errors=True)
        return None, None


def q(db, sql, params=()):
    con = sqlite3.connect(db, timeout=10)
    try:
        cur = con.cursor()
        cur.execute(sql, params)
        return cur.fetchall()
    finally:
        con.close()


class Collector:
    def __init__(self):
        self.host = os.uname().nodename
        self.state = self._load_state()
        self.defaults = default_watermarks()
        self.new_count = 0
        self.dirty = False

    # ---- state (watermark) management ------------------------------------ #
    def _load_state(self):
        try:
            with open(STATE_FILE, "r", encoding="utf-8") as fh:
                return json.load(fh)
        except Exception:
            return {}

    def _save_state(self):
        if not self.dirty:
            return
        try:
            os.makedirs(os.path.dirname(STATE_FILE), exist_ok=True)
            tmp = STATE_FILE + ".tmp"
            with open(tmp, "w", encoding="utf-8") as fh:
                json.dump(self.state, fh, ensure_ascii=False, indent=1)
            os.replace(tmp, STATE_FILE)
        except Exception as e:
            log.error("cannot save state: %s", e)

    def _watermark(self, key, epoch):
        """Return stored watermark or the first-run default for this epoch."""
        val = self.state.get(key)
        if isinstance(val, dict) and "wm" in val:
            try:
                return int(val["wm"])
            except (TypeError, ValueError):
                pass
        elif isinstance(val, int):
            return val
        return self.defaults[epoch]

    def _advance(self, key, seen_max):
        self.state[key] = {"wm": int(seen_max)}
        self.dirty = True

    # ---- output ---------------------------------------------------------- #
    def emit(self, when, url, browser, profile, user, title=""):
        if not url:
            return
        rec = {
            "timestamp": when or _fmt_utc(datetime.now(tz=timezone.utc)),
            "url": url,
            "user": user,
            "browser": browser,
            "profile": profile,
            "title": title or "",
            "dstuser": user,
            "host": self.host,
        }
        try:
            with open(OUTPUT_FILE, "a", encoding="utf-8") as fh:
                fh.write(json.dumps(rec, ensure_ascii=False) + "\n")
            self.new_count += 1
        except Exception as e:
            log.error("cannot write entry: %s", e)

    # ---- generic incremental driver -------------------------------------- #
    def _run_incremental(self, db, key, browser, profile, user, epoch, extract):
        """Shared logic: watermark -> query new rows -> emit -> advance state.

        extract(db_copy, watermark, limit) must return a list of tuples
        (raw_time_int, url, title) for rows with raw_time > watermark, ASC.
        """
        wm = self._watermark(key, epoch)
        tmp, tmpdir = safe_copy(db)
        if not tmp:
            return
        try:
            rows = extract(tmp, wm, BATCH_LIMIT)
            max_seen = wm
            conv = {"us": us_to_utc, "s": s_to_utc, "ms": ms_to_utc,
                    "chrome": chrome_to_utc}[epoch]
            for raw, url, title in rows:
                try:
                    raw = int(raw)
                except (TypeError, ValueError):
                    continue
                if raw <= wm:
                    continue
                self.emit(conv(raw), url, browser, profile, user, title)
                if raw > max_seen:
                    max_seen = raw
            if max_seen != wm:
                self._advance(key, max_seen)
        except Exception as e:
            log.warning("%s: %s", key, e)
        finally:
            shutil.rmtree(tmpdir, ignore_errors=True)

    # ---- Firefox family -------------------------------------------------- #
    def firefox(self, db, browser, profile, user):
        key = f"{browser}:{profile}"
        self._run_incremental(
            db, key, browser, profile, user, "us",
            lambda d, wm, lim: q(d, """
                SELECT h.visit_date, p.url, COALESCE(p.title,'')
                FROM moz_places p JOIN moz_historyvisits h ON p.id = h.place_id
                WHERE h.visit_date > ? AND p.url NOT LIKE 'place:%'
                ORDER BY h.visit_date ASC LIMIT ?""", (wm, lim)))

    def chromium(self, db, browser, profile, user):
        key = f"{browser}:{profile}"
        def extract(d, wm, lim):
            try:
                return q(d, """
                    SELECT v.visit_time, u.url, COALESCE(u.title,'')
                    FROM visits v JOIN urls u ON v.url = u.id
                    WHERE v.visit_time > ?
                    ORDER BY v.visit_time ASC LIMIT ?""", (wm, lim))
            except sqlite3.Error:
                return q(d, """
                    SELECT last_visit_time, url, COALESCE(title,'')
                    FROM urls WHERE last_visit_time > ? AND url NOT LIKE 'chrome://%'
                    ORDER BY last_visit_time ASC LIMIT ?""", (wm, lim))
        self._run_incremental(db, key, browser, profile, user, "chrome", extract)

    def epiphany(self, db, browser, profile, user):
        key = f"{browser}:{profile}"
        def extract(d, wm, lim):
            try:
                return q(d, """
                    SELECT v.visit_time, u.url, COALESCE(u.title,'')
                    FROM visits v JOIN urls u ON v.url = u.id
                    WHERE v.visit_time > ?
                    ORDER BY v.visit_time ASC LIMIT ?""", (wm, lim))
            except sqlite3.Error:
                # legacy: history(url,title,last_visit_time).  Upgrade a legacy
                # watermark (s) to microseconds so the comparison is correct.
                wm_us = wm if wm > 10 ** 14 else wm * 1_000_000
                return q(d, """
                    SELECT last_visit_time, url, COALESCE(title,'')
                    FROM history WHERE last_visit_time > ?
                    ORDER BY last_visit_time ASC LIMIT ?""", (wm_us, lim))
        self._run_incremental(db, key, browser, profile, user, "us", extract)

    def falkon(self, db, browser, profile, user):
        key = f"{browser}:{profile}"
        def extract(d, wm, lim):
            cols = {r[1] for r in q(d, "PRAGMA table_info(history)")}
            if "date" in cols:                 # real Falkon, ms
                return q(d, "SELECT date,url,COALESCE(title,'') FROM history "
                            "WHERE date > ? ORDER BY date ASC LIMIT ?", (wm, lim))
            if "last_visit_time" in cols:       # us variant
                return q(d, "SELECT last_visit_time,url,COALESCE(title,'') FROM history "
                            "WHERE last_visit_time > ? ORDER BY last_visit_time ASC LIMIT ?",
                         (wm, lim))
            if "last_visit" in cols:            # s variant
                return q(d, "SELECT last_visit,url,COALESCE(title,'') FROM history "
                            "WHERE last_visit > ? ORDER BY last_visit ASC LIMIT ?", (wm, lim))
            return []
        # decide the epoch from the column actually present
        epoch = "ms"
        tmp, tmpdir = safe_copy(db)
        try:
            if tmp:
                cols = {r[1] for r in q(tmp, "PRAGMA table_info(history)")}
                epoch = "ms" if "date" in cols else ("us" if "last_visit_time" in cols else "s")
        finally:
            shutil.rmtree(tmpdir, ignore_errors=True)
        self._run_incremental(db, key, browser, profile, user, epoch, extract)

    def qutebrowser(self, db, browser, profile, user):
        key = f"{browser}:{profile}"
        self._run_incremental(
            db, key, browser, profile, user, "s",
            lambda d, wm, lim: q(d, """
                SELECT atime, url, COALESCE(title,'') FROM history
                WHERE atime > ? ORDER BY atime ASC LIMIT ?""", (wm, lim)))

    def konqueror(self, db, browser, profile, user):
        # text-based KConfig: keep a simple per-file byte watermark
        key = f"{browser}:{profile}"
        try:
            wm = int(self.state.get(key, {}).get("wm", 0)) if isinstance(self.state.get(key), dict) else 0
        except Exception:
            wm = 0
        try:
            size = os.path.getsize(db)
            if size <= wm:
                return
            with open(db, "r", encoding="utf-8", errors="ignore") as fh:
                fh.seek(wm)
                for line in fh:
                    parts = line.rstrip("\n").split("\\0")
                    if len(parts) < 4:
                        continue
                    url, title, raw = parts[1], parts[2], parts[3]
                    if not url.startswith(("http://", "https://")):
                        continue
                    when = s_to_utc(int(raw)) if raw.isdigit() else None
                    self.emit(when, url, browser, profile, user, title)
            self._advance(key, size)
        except Exception as e:
            log.warning("konqueror: %s", e)

    def text_browser(self, path, browser, profile, user):
        """lynx/links/w3m keep an append-only plain list; use a byte watermark."""
        key = f"{browser}:{profile}"
        st = self.state.get(key)
        wm = int(st.get("wm", 0)) if isinstance(st, dict) else 0
        try:
            size = os.path.getsize(path)
            if size <= wm:
                return
            with open(path, "r", encoding="utf-8", errors="ignore") as fh:
                fh.seek(wm)
                for line in fh:
                    url = line.strip().split("\t")[0].strip()
                    if url.startswith(("http://", "https://")):
                        self.emit(_fmt_utc(datetime.now(tz=timezone.utc)),
                                  url, browser, profile, user, "")
            self._advance(key, size)
        except Exception as e:
            log.warning("text browser %s: %s", path, e)

    # ---- discovery ------------------------------------------------------- #
    def _users(self):
        users, seen = [], set()
        try:
            for pw in pwd.getpwall():
                if pw.pw_uid != 0 and pw.pw_uid < 1000:
                    continue
                if pw.pw_name in seen:
                    continue
                seen.add(pw.pw_name)
                users.append((pw.pw_name, pw.pw_dir))
        except Exception:
            pass
        try:
            me = pwd.getpwuid(os.geteuid())
            if me.pw_name not in seen:
                users.append((me.pw_name, me.pw_dir))
        except Exception:
            pass
        if os.path.isdir("/home"):
            for d in sorted(os.listdir("/home")):
                p = os.path.join("/home", d)
                if os.path.isdir(p) and d not in seen:
                    seen.add(d)
                    users.append((d, p))
        return [(u, h) for u, h in users if h and os.path.isdir(h)]

    def run(self):
        log.info("Starting incremental browser-history collection...")
        for user, home in self._users():
            try:
                self._collect_user(user, home)
            except Exception as e:
                log.error("user %s failed: %s", user, e)
        self._save_state()
        log.info("Completed (%d new entries).", self.new_count)

    def _collect_user(self, user, home):
        cfg = os.path.join(home, ".config")
        data = os.path.join(home, ".local/share")

        ff = [
            (f"{home}/.mozilla/firefox", "firefox"),
            (f"{cfg}/mozilla/firefox", "firefox"),          # modern XDG location
            (f"{home}/.librewolf", "librewolf"), (f"{cfg}/librewolf", "librewolf"),
            (f"{home}/.waterfox", "waterfox"),
            (f"{home}/.mozilla/icecat", "icecat"),
            (f"{home}/.basilisk", "basilisk"),
            (f"{home}/.floorp", "floorp"), (f"{cfg}/floorp", "floorp"),
            (f"{home}/.zen", "zen"), (f"{cfg}/zen", "zen"),
            (f"{home}/.palemoon", "palemoon"),
            (f"{home}/.moonchild productions/pale moon", "palemoon"),
            (f"{home}/.mozilla/seamonkey", "seamonkey"),
            (f"{home}/.tor-browser/Browser/TorBrowser/Data/Browser", "tor"),
            (f"{data}/torbrowser/tbb/x86_64/tor-browser/Browser/TorBrowser/Data/Browser", "tor"),
            (f"{home}/snap/firefox/common/.mozilla/firefox", "firefox"),
            (f"{home}/.var/app/org.mozilla.firefox/.mozilla/firefox", "firefox-flatpak"),
            (f"{home}/.var/app/org.mozilla.firefox/.config/mozilla/firefox", "firefox-flatpak"),
        ]
        for base, bname in ff:
            if os.path.isdir(base):
                for db in glob.glob(os.path.join(base, "*", "places.sqlite")):
                    self.firefox(db, bname, os.path.basename(os.path.dirname(db)), user)

        ch = [
            (f"{home}/.config/google-chrome", "chrome"),
            (f"{home}/.config/chromium", "chromium"),
            (f"{home}/.config/chromium-gost", "chromium-gost"),
            (f"{home}/.config/chromium-gost-beta", "chromium-gost-beta"),
            (f"{home}/.config/chromium_gost", "chromium-gost"),
            (f"{home}/.config/BraveSoftware/Brave-Browser", "brave"),
            (f"{home}/.config/vivaldi", "vivaldi"),
            (f"{home}/.config/microsoft-edge", "edge"),
            (f"{home}/.config/microsoft-edge-beta", "edge-beta"),
            (f"{home}/.config/yandex-browser", "yandex"),
            (f"{home}/.config/yandex-browser-beta", "yandex-beta"),
            (f"{home}/.config/slimjet", "slimjet"),
            (f"{home}/.config/thorium", "thorium"),
            (f"{home}/.config/iridium", "iridium"),
            (f"{home}/.config/ungoogled-chromium", "ungoogled-chromium"),
            (f"{home}/snap/chromium/common/chromium", "chromium"),
            (f"{home}/.var/app/com.google.Chrome/config/google-chrome", "chrome-flatpak"),
            (f"{home}/.var/app/org.chromium.Chromium/config/chromium", "chromium-flatpak"),
            (f"{home}/.var/app/org.brave.Brave/config/BraveSoftware/Brave-Browser", "brave-flatpak"),
        ]
        opera = [(f"{home}/.config/opera", "opera"),
                 (f"{home}/.config/opera-gx", "opera-gx"),
                 (f"{home}/.config/Opera", "opera")]
        for base, bname in ch + opera:
            root_hist = os.path.join(base, "History")
            if os.path.isfile(root_hist):
                self.chromium(root_hist, bname, "Default", user)
            if os.path.isdir(base):
                for prof in glob.glob(os.path.join(base, "*")):
                    hist = os.path.join(prof, "History")
                    if os.path.isfile(hist):
                        self.chromium(hist, bname, os.path.basename(prof), user)

        for eph in (f"{data}/epiphany/ephy-history.db",
                    f"{home}/.var/app/org.gnome.Epiphany/data/epiphany/ephy-history.db"):
            if os.path.isfile(eph):
                self.epiphany(eph, "epiphany", "Default", user)
        mid = f"{home}/.config/midori/history.db"
        if os.path.isfile(mid):
            self.epiphany(mid, "midori", "Default", user)
        for fk in glob.glob(f"{home}/.config/falkon/profiles/*/"):
            for name in ("browsedata.db", "browser-history.sqlite"):
                p = os.path.join(fk, name)
                if os.path.isfile(p):
                    self.falkon(p, "falkon", os.path.basename(fk.rstrip("/")), user)
        for qb in (f"{data}/qutebrowser/history.sqlite", f"{home}/.config/qutebrowser/history.sqlite"):
            if os.path.isfile(qb):
                self.qutebrowser(qb, "qutebrowser", "Default", user)
        konq = f"{data}/konqueror/konq_history"
        if os.path.isfile(konq):
            self.konqueror(konq, "konqueror", "Default", user)
        for rel, bname in ((".lynx_history", "lynx"), (".links/history", "links"),
                           (".links2/history", "links2"), (".w3m/history", "w3m")):
            p = os.path.join(home, rel)
            if os.path.isfile(p):
                self.text_browser(p, bname, "Default", user)


def main():
    Collector().run()


if __name__ == "__main__":
    main()
