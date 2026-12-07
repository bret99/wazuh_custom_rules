#!/usr/bin/env python3
"""
systeminfocollect.py (fixed, Linux)

Collects web-browser history for every local user on a Linux host and writes
one JSON object per line to /var/log/systeminfocollect.json.

The output is a single flat record per visit:
    timestamp, url, user, browser, profile, title, dstuser, host
matching the Windows collector field names, so the Wazuh rules
(browser + title + profile; <url> sub-rules; dstuser) match Linux and
Windows agents identically.

Fixes vs. the original Linux collector:
  * copies SQLite with -wal/-shm preserved (no more lost uncommitted history);
  * uses shutil.copy2 + a private temp dir (no os.system shell-injection and no
    name collisions when several profiles are processed within one second);
  * correct Epiphany schema (urls + visits, microseconds) with legacy fallback;
  * correct Falkon DB (browsedata.db / history.date in milliseconds);
  * adds Opera, Opera GX, Tor Browser, Pale Moon, SeaMonkey, qutebrowser,
    Konqueror, Brave/Edge/Yandex-beta/Thorium/Iridium, Snap and Flatpak paths,
    and honours per-user ~/.local/share;
  * resolves each user's real home via pwd instead of assuming /home/<name>;
  * never crashes on a broken/incompatible DB (per-profile isolation);
  * de-duplicates by (time,url,browser,user) across repeated runs.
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
from datetime import datetime, timezone

OUTPUT_FILE = os.environ.get("SIC_OUTPUT", "/var/log/systeminfocollect.json")
LOG_FILE = os.environ.get("SIC_LOG", "/var/log/systeminfocollect.log")
MAX_ROWS_PER_SOURCE = int(os.environ.get("SIC_MAX_ROWS", "50000"))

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
#  Timestamp helpers.  Every engine uses a different epoch.
# --------------------------------------------------------------------------- #
def _fmt_utc(dt):
    return dt.strftime("%Y-%m-%dT%H:%M:%SZ")


def chrome_time_to_utc(v):
    """Chromium: microseconds since 1601-01-01 UTC."""
    try:
        return _fmt_utc(datetime.fromtimestamp(int(v) // 1_000_000 - 11644473600,
                                               tz=timezone.utc))
    except (TypeError, ValueError, OverflowError, OSError):
        return None


def unix_us_to_utc(v):
    """Firefox / Epiphany visits: microseconds since Unix epoch."""
    try:
        return _fmt_utc(datetime.fromtimestamp(int(v) / 1_000_000, tz=timezone.utc))
    except (TypeError, ValueError, OverflowError, OSError):
        return None


def unix_ms_to_utc(v):
    """Falkon: milliseconds since Unix epoch."""
    try:
        return _fmt_utc(datetime.fromtimestamp(int(v) / 1000, tz=timezone.utc))
    except (TypeError, ValueError, OverflowError, OSError):
        return None


def unix_s_to_utc(v):
    try:
        return _fmt_utc(datetime.fromtimestamp(int(v), tz=timezone.utc))
    except (TypeError, ValueError, OverflowError, OSError):
        return None


def sqlite_text_to_utc(text):
    """'YYYY-MM-DD HH:MM:SS' (from SQLite datetime()) -> ISO Z."""
    if not text:
        return None
    try:
        return datetime.strptime(text, "%Y-%m-%d %H:%M:%S").strftime("%Y-%m-%dT%H:%M:%SZ")
    except ValueError:
        return text


# --------------------------------------------------------------------------- #
#  Safe SQLite copy: preserve -wal and -shm, use a private temp dir.
# --------------------------------------------------------------------------- #
def safe_sqlite_copy(src):
    tmpdir = tempfile.mkdtemp(prefix="sic_")
    dst = os.path.join(tmpdir, "db.sqlite")
    try:
        shutil.copy2(src, dst)
        for suffix in ("-wal", "-shm"):
            if os.path.exists(src + suffix):
                shutil.copy2(src + suffix, dst + suffix)
        return dst, tmpdir
    except Exception as e:
        log.warning("copy failed for %s: %s", src, e)
        shutil.rmtree(tmpdir, ignore_errors=True)
        return None, None


def query_rows(db_path, sql, params=()):
    con = sqlite3.connect(db_path, timeout=10)
    try:
        cur = con.cursor()
        cur.execute(sql, params)
        return cur.fetchall()
    finally:
        con.close()


# --------------------------------------------------------------------------- #
#  Collector
# --------------------------------------------------------------------------- #
class BrowserHistoryCollector:
    def __init__(self, output_file=OUTPUT_FILE):
        self.output_file = output_file
        self.hostname = os.uname().nodename
        self.seen = self._load_existing()

    def _load_existing(self):
        seen = set()
        if not os.path.exists(self.output_file):
            return seen
        try:
            with open(self.output_file, "r", encoding="utf-8") as fh:
                for line in fh:
                    line = line.strip()
                    if not line:
                        continue
                    try:
                        e = json.loads(line)
                    except json.JSONDecodeError:
                        continue
                    # accept both the new schema (timestamp/url/...) and the
                    # legacy one (url_time/url_address/...) for de-dup continuity
                    t = e.get("timestamp") or e.get("url_time", "")
                    u = e.get("url") or e.get("url_address", "")
                    b = e.get("browser") or e.get("url_browser", "")
                    us = e.get("user") or e.get("url_user", "")
                    pr = e.get("profile", "")
                    seen.add(self._hash(t, u, b, pr, us))
        except Exception as e:
            log.error("cannot load existing hashes: %s", e)
        return seen

    @staticmethod
    def _hash(t, url, browser, profile, user):
        return hashlib.md5(f"{t}_{url}_{browser}_{profile}_{user}".encode("utf-8")).hexdigest()

    def _emit(self, when, url, browser, profile, user, title=""):
        if not url:
            return False
        when = when or _fmt_utc(datetime.now(tz=timezone.utc))
        h = self._hash(when, url, browser, profile, user)
        if h in self.seen:
            return False
        rec = {
            "timestamp": when,
            "url": url,
            "user": user,
            "browser": browser,
            "profile": profile,
            "title": title or "",
            "dstuser": user,
            "host": self.hostname,
        }
        try:
            with open(self.output_file, "a", encoding="utf-8") as fh:
                fh.write(json.dumps(rec, ensure_ascii=False) + "\n")
            self.seen.add(h)
            return True
        except Exception as e:
            log.error("cannot write entry: %s", e)
            return False

    # ---- per-DB parsers --------------------------------------------------- #
    def _collect_firefox(self, db, browser, profile, user):
        tmp, tmpdir = safe_sqlite_copy(db)
        if not tmp:
            return 0
        n = 0
        try:
            rows = query_rows(tmp, """
                SELECT h.visit_date, p.url, COALESCE(p.title,'')
                FROM moz_places p JOIN moz_historyvisits h ON p.id = h.place_id
                WHERE p.url NOT LIKE 'place:%' AND h.visit_date > 0
                ORDER BY h.visit_date DESC LIMIT ?""", (MAX_ROWS_PER_SOURCE,))
            for raw, url, title in rows:
                if self._emit(unix_us_to_utc(raw), url, browser, profile, user, title):
                    n += 1
        except Exception as e:
            log.warning("firefox parse failed %s: %s", db, e)
        finally:
            shutil.rmtree(tmpdir, ignore_errors=True)
        return n

    def _collect_chromium(self, db, browser, profile, user):
        tmp, tmpdir = safe_sqlite_copy(db)
        if not tmp:
            return 0
        n = 0
        try:
            try:
                rows = query_rows(tmp, """
                    SELECT v.visit_time, u.url, COALESCE(u.title,'')
                    FROM visits v JOIN urls u ON v.url = u.id
                    WHERE v.visit_time > 0
                    ORDER BY v.visit_time DESC LIMIT ?""", (MAX_ROWS_PER_SOURCE,))
            except sqlite3.Error:
                rows = query_rows(tmp, """
                    SELECT last_visit_time, url, COALESCE(title,'')
                    FROM urls WHERE url NOT LIKE 'chrome://%'
                    ORDER BY last_visit_time DESC LIMIT ?""", (MAX_ROWS_PER_SOURCE,))
            for raw, url, title in rows:
                if self._emit(chrome_time_to_utc(raw), url, browser, profile, user, title):
                    n += 1
        except Exception as e:
            log.warning("chromium parse failed %s: %s", db, e)
        finally:
            shutil.rmtree(tmpdir, ignore_errors=True)
        return n

    def _collect_epiphany(self, db, browser, profile, user):
        tmp, tmpdir = safe_sqlite_copy(db)
        if not tmp:
            return 0
        n = 0
        try:
            # modern GNOME Web: urls + visits, microseconds
            try:
                rows = query_rows(tmp, """
                    SELECT v.visit_time, u.url, COALESCE(u.title,'')
                    FROM visits v JOIN urls u ON v.url = u.id
                    WHERE v.visit_time > 0
                    ORDER BY v.visit_time DESC LIMIT ?""", (MAX_ROWS_PER_SOURCE,))
                for raw, url, title in rows:
                    if self._emit(unix_us_to_utc(raw), url, browser, profile, user, title):
                        n += 1
                if n:
                    return n
            except sqlite3.Error:
                pass
            # legacy single-table layout: history(url,title,last_visit_time)
            try:
                rows = query_rows(tmp, """
                    SELECT last_visit_time, url, COALESCE(title,'')
                    FROM history ORDER BY last_visit_time DESC LIMIT ?""",
                    (MAX_ROWS_PER_SOURCE,))
                for raw, url, title in rows:
                    raw = int(raw or 0)
                    when = unix_us_to_utc(raw) if raw > 10 ** 14 else unix_s_to_utc(raw)
                    if self._emit(when, url, browser, profile, user, title):
                        n += 1
            except sqlite3.Error:
                pass
        except Exception as e:
            log.warning("epiphany parse failed %s: %s", db, e)
        finally:
            shutil.rmtree(tmpdir, ignore_errors=True)
        return n

    def _collect_falkon(self, db, browser, profile, user):
        tmp, tmpdir = safe_sqlite_copy(db)
        if not tmp:
            return 0
        n = 0
        try:
            cols = {r[1] for r in query_rows(tmp, "PRAGMA table_info(history)")}
            # real Falkon: date (ms).  Variants/forks: last_visit (s) or
            # last_visit_time (us).  Pick whatever exists.
            if "date" in cols:
                ts_col, conv = "date", unix_ms_to_utc
            elif "last_visit_time" in cols:
                ts_col, conv = "last_visit_time", unix_us_to_utc
            elif "last_visit" in cols:
                ts_col, conv = "last_visit", unix_s_to_utc
            else:
                log.warning("falkon: no timestamp column in %s", db)
                return 0
            rows = query_rows(tmp, f"""
                SELECT {ts_col}, url, COALESCE(title,'')
                FROM history ORDER BY {ts_col} DESC LIMIT ?""", (MAX_ROWS_PER_SOURCE,))
            for raw, url, title in rows:
                if self._emit(conv(raw), url, browser, profile, user, title):
                    n += 1
        except Exception as e:
            log.warning("falkon parse failed %s: %s", db, e)
        finally:
            shutil.rmtree(tmpdir, ignore_errors=True)
        return n

    def _collect_qutebrowser(self, db, browser, profile, user):
        tmp, tmpdir = safe_sqlite_copy(db)
        if not tmp:
            return 0
        n = 0
        try:
            rows = query_rows(tmp, """
                SELECT atime, url, COALESCE(title,'')
                FROM history ORDER BY atime DESC LIMIT ?""", (MAX_ROWS_PER_SOURCE,))
            for raw, url, title in rows:
                if self._emit(unix_s_to_utc(raw), url, browser, profile, user, title):
                    n += 1
        except Exception as e:
            log.warning("qutebrowser parse failed %s: %s", db, e)
        finally:
            shutil.rmtree(tmpdir, ignore_errors=True)
        return n

    def _collect_konqueror(self, db, browser, profile, user):
        """konq_history is a KConfig file with lines: id\0url\0title\0time\0."""
        n = 0
        try:
            with open(db, "r", encoding="utf-8", errors="ignore") as fh:
                for line in fh.readlines()[-MAX_ROWS_PER_SOURCE:]:
                    line = line.rstrip("\n")
                    if "\\0" not in line:
                        continue
                    parts = line.split("\\0")
                    if len(parts) < 4:
                        continue
                    url, title, raw = parts[1], parts[2], parts[3]
                    if not url.startswith(("http://", "https://")):
                        continue
                    when = unix_s_to_utc(int(raw)) if raw.isdigit() else None
                    if self._emit(when, url, browser, profile, user, title):
                        n += 1
        except Exception as e:
            log.warning("konqueror parse failed %s: %s", db, e)
        return n

    def _collect_text(self, path, browser, profile, user):
        n = 0
        try:
            with open(path, "r", encoding="utf-8", errors="ignore") as fh:
                lines = fh.readlines()[-MAX_ROWS_PER_SOURCE:]
            now = _fmt_utc(datetime.now(tz=timezone.utc))
            for line in lines:
                url = line.strip().split("\t")[0].strip()
                if url.startswith(("http://", "https://")):
                    if self._emit(now, url, browser, profile, user, ""):
                        n += 1
        except Exception as e:
            log.warning("text parse failed %s: %s", path, e)
        return n

    # ---- discovery -------------------------------------------------------- #
    def _target_users(self):
        """(username, home) for every local user plus root.  Never raises."""
        users, seen = [], set()
        try:
            entries = pwd.getpwall()
        except Exception:
            entries = []
        for pw in entries:
            # system accounts are noise; keep root and regular users
            if pw.pw_uid != 0 and pw.pw_uid < 1000:
                continue
            if pw.pw_name in seen:
                continue
            seen.add(pw.pw_name)
            users.append((pw.pw_name, pw.pw_dir))
        # always include the user we run as
        try:
            me = pwd.getpwuid(os.geteuid())
            if me.pw_name not in seen:
                users.append((me.pw_name, me.pw_dir))
        except Exception:
            pass
        # also pick up any real home directory under /home even when the account
        # is not resolvable (LDAP/SSSD/NIS temporarily down) — common in fleets.
        if os.path.isdir("/home"):
            for d in sorted(os.listdir("/home")):
                p = os.path.join("/home", d)
                if os.path.isdir(p) and d not in seen:
                    seen.add(d)
                    users.append((d, p))
        return [(u, h) for u, h in users if h and os.path.isdir(h)]

    def collect_all_history(self):
        log.info("Starting browser history collection...")
        total = 0
        for username, home in self._target_users():
            try:
                total += self._collect_for_user(username, home)
            except Exception as e:
                log.error("user %s failed: %s", username, e)
        log.info("Browser history collection completed (%d new entries)", total)

    def _collect_for_user(self, user, home):
        n = 0
        data_home = os.path.join(home, ".local/share")
        config_home = os.path.join(home, ".config")

        # ---------------- Firefox family ----------------
        ff_bases = [
            (os.path.join(home, ".mozilla/firefox"), "firefox"),
            # modern Firefox (XDG): profiles moved to ~/.config/mozilla/firefox
            (os.path.join(config_home, "mozilla/firefox"), "firefox"),
            (os.path.join(home, ".librewolf"), "librewolf"),
            (os.path.join(config_home, "librewolf"), "librewolf"),
            (os.path.join(home, ".waterfox"), "waterfox"),
            (os.path.join(home, ".mozilla/icecat"), "icecat"),
            (os.path.join(home, ".basilisk"), "basilisk"),
            (os.path.join(home, ".floorp"), "floorp"),
            (os.path.join(config_home, "floorp"), "floorp"),
            (os.path.join(home, ".zen"), "zen"),
            (os.path.join(config_home, "zen"), "zen"),
            (os.path.join(home, ".palemoon"), "palemoon"),
            (os.path.join(home, ".moonchild productions/pale moon"), "palemoon"),
            (os.path.join(home, ".mozilla/seamonkey"), "seamonkey"),
            (os.path.join(home, ".tor-browser/Browser/TorBrowser/Data/Browser"), "tor"),
            (os.path.join(data_home, "torbrowser/tbb/x86_64/tor-browser/Browser/TorBrowser/Data/Browser"), "tor"),
            (os.path.join(home, "snap/firefox/common/.mozilla/firefox"), "firefox"),
            (os.path.join(home, ".var/app/org.mozilla.firefox/.mozilla/firefox"), "firefox-flatpak"),
            (os.path.join(home, ".var/app/org.mozilla.firefox/.config/mozilla/firefox"), "firefox-flatpak"),
            (os.path.join(home, ".var/app/io.gitlab.librewolf-community/.librewolf"), "librewolf-flatpak"),
            (os.path.join(home, ".var/app/one.ablaze.floorp/.floorp"), "floorp-flatpak"),
        ]
        for base, bname in ff_bases:
            if os.path.isdir(base):
                for db in glob.glob(os.path.join(base, "*", "places.sqlite")):
                    prof = os.path.basename(os.path.dirname(db))
                    if self._collect_firefox(db, bname, prof, user):
                        n += 1

        # ---------------- Chromium family ----------------
        ch_bases = [
            (os.path.join(home, ".config/google-chrome"), "chrome"),
            (os.path.join(home, ".config/chromium"), "chromium"),
            (os.path.join(home, ".config/BraveSoftware/Brave-Browser"), "brave"),
            (os.path.join(home, ".config/vivaldi"), "vivaldi"),
            (os.path.join(home, ".config/microsoft-edge"), "edge"),
            (os.path.join(home, ".config/microsoft-edge-beta"), "edge-beta"),
            (os.path.join(home, ".config/microsoft-edge-dev"), "edge-dev"),
            (os.path.join(home, ".config/yandex-browser"), "yandex"),
            (os.path.join(home, ".config/yandex-browser-beta"), "yandex-beta"),
            (os.path.join(home, ".config/slimjet"), "slimjet"),
            (os.path.join(home, ".config/thorium"), "thorium"),
            (os.path.join(home, ".config/iridium"), "iridium"),
            (os.path.join(home, ".config/ungoogled-chromium"), "ungoogled-chromium"),
            (os.path.join(home, "snap/chromium/common/chromium"), "chromium"),
            (os.path.join(home, ".var/app/com.google.Chrome/config/google-chrome"), "chrome-flatpak"),
            (os.path.join(home, ".var/app/org.chromium.Chromium/config/chromium"), "chromium-flatpak"),
            (os.path.join(home, ".var/app/org.brave.Brave/config/BraveSoftware/Brave-Browser"), "brave-flatpak"),
            (os.path.join(home, ".var/app/com.vivaldi.Vivaldi/config/vivaldi"), "vivaldi-flatpak"),
        ]
        for base, bname in ch_bases:
            if not os.path.isdir(base):
                continue
            root_hist = os.path.join(base, "History")   # Opera-style root layout
            if os.path.isfile(root_hist):
                if self._collect_chromium(root_hist, bname, "Default", user):
                    n += 1
            for profdir in glob.glob(os.path.join(base, "*")):
                if not os.path.isdir(profdir):
                    continue
                hist = os.path.join(profdir, "History")
                if os.path.isfile(hist):
                    if self._collect_chromium(hist, bname, os.path.basename(profdir), user):
                        n += 1

        for base, bname in ((os.path.join(home, ".config/opera"), "opera"),
                            (os.path.join(home, ".config/opera-gx"), "opera-gx"),
                            (os.path.join(home, ".config/Opera"), "opera"),
                            (os.path.join(home, ".var/app/com.opera.Opera"), "opera-flatpak")):
            hist = os.path.join(base, "History")
            if os.path.isfile(hist):
                if self._collect_chromium(hist, bname, "Default", user):
                    n += 1

        # ---------------- WebKit / Qt ----------------
        for eph in (os.path.join(data_home, "epiphany/ephy-history.db"),
                    os.path.join(home, ".var/app/org.gnome.Epiphany/data/epiphany/ephy-history.db")):
            if os.path.isfile(eph):
                if self._collect_epiphany(eph, "epiphany", "Default", user):
                    n += 1

        mid = os.path.join(home, ".config/midori/history.db")
        if os.path.isfile(mid):
            if self._collect_epiphany(mid, "midori", "Default", user):
                n += 1

        for fk in glob.glob(os.path.join(home, ".config/falkon/profiles/*/browsedata.db")):
            if self._collect_falkon(fk, "falkon", os.path.basename(os.path.dirname(fk)), user):
                n += 1
        for fk in glob.glob(os.path.join(home, ".config/falkon/profiles/*/browser-history.sqlite")):
            if self._collect_falkon(fk, "falkon", os.path.basename(os.path.dirname(fk)), user):
                n += 1

        for qb in (os.path.join(data_home, "qutebrowser/history.sqlite"),
                   os.path.join(home, ".config/qutebrowser/history.sqlite")):
            if os.path.isfile(qb):
                if self._collect_qutebrowser(qb, "qutebrowser", "Default", user):
                    n += 1

        konq = os.path.join(data_home, "konqueror/konq_history")
        if os.path.isfile(konq):
            if self._collect_konqueror(konq, "konqueror", "Default", user):
                n += 1

        # ---------------- text browsers ----------------
        for rel, bname in ((".lynx_history", "lynx"),
                           (".links/history", "links"),
                           (".links2/history", "links2"),
                           (".w3m/history", "w3m")):
            p = os.path.join(home, rel)
            if os.path.isfile(p):
                if self._collect_text(p, bname, "Default", user):
                    n += 1

        return n


def main():
    BrowserHistoryCollector().collect_all_history()


if __name__ == "__main__":
    main()
