@echo off & (py -3 -x "%~f0" || (echo. & echo Python isn't set up on this PC. Install it from python.org/downloads - tick "Add python.exe to PATH" - then run this again.)) & pause & exit /b
"""Spark Studio library updater for Windows. Just double-click update-spark.bat.

The line above is a tiny Windows launcher; everything below it is Python, run with
"py -x" (which skips that first line).

What it does:
  - Lists your Pinterest boards and downloads new pins from the boards you use,
    straight into the matching Spark folder (see BOARDS below).
  - Boards to sort by hand go to the "_Sorting" folder next to your Spark folder, which
    isn't synced: Reference & Sculpture into "_Sorting\_To sort" (for Photo-Figure or
    Photo-Portrait), the other sort-later boards into their own folders there, and
    ArtStation likes into "_Sorting\ArtStation Likes" (see ARTSTATION_MODE).
  - Skips every image you already have, in _Spark or _Sorting, by recognising the
    Pinterest pin ID or image hash in its file name. Images it downloads are
    remembered, so deleting one later doesn't bring it back.
"""
import glob
import json
import os
import re
import shutil
import sqlite3
import subprocess
import sys
import tempfile
import time

VERSION = "2026-11-29.3"   # bump on every change so installed copies update themselves
UPDATE_URLS = ("https://raw.githubusercontent.com/JasonLayel/SparkLibrary/main/tools/update-spark.bat",
               "https://sparkjl.netlify.app/tools/update-spark.bat")

PINTEREST_USER = "JasonLayel"
ARTSTATION_LIKES = "https://www.artstation.com/jasonlayel/likes"
# "all" = every image of each liked project, "main" = only each project's first image, "off" = skip ArtStation
ARTSTATION_MODE = "off"
BROWSER = "firefox"  # the browser you're logged in to Pinterest with: firefox, chrome or edge

SORTING = "_Sorting"   # beside the Spark folder: images you'll sort by hand, kept out of Google Drive
TO_SORT = "_To sort"
ARTSTATION_FOLDER = "ArtStation Likes"
# Pinterest board -> Spark folder. Board names match ignoring case and punctuation ("&", "/", "and").
# A rule with "loose": True also catches any board whose name contains that name.
# "sorting": True puts the folder in _Sorting instead of the Spark folder.
# Secret boards don't appear in Pinterest's board list, so they're opened by address; add
# "url": "https://www.pinterest.com/JasonLayel/<board>/" to a rule if its address isn't found.
BOARDS = [
    {"board": "Digital Painting",           "folder": "Environments"},
    {"board": "Sketching",                  "folder": "Character-Sketch"},
    {"board": "Character Design / Fashion", "folder": "Character-Render"},
    {"board": "Reference & Sculpture",      "folder": TO_SORT,                "sorting": True},
    # Each in its own folder in _Sorting, to sort later
    {"board": "Chibi",                      "folder": "Chibi",                "sorting": True},
    {"board": "Pixel",                      "folder": "Pixel",                "sorting": True},
    {"board": "Still Life",                 "folder": "Still Life",           "sorting": True},
    {"board": "Value Study",                "folder": "Value Study",          "sorting": True},
    {"board": "Copic Exercises",            "folder": "Copic Exercises",      "sorting": True},
    {"board": "Watercolor Exercises",       "folder": "Watercolor Exercises", "sorting": True},
    {"board": "Watercolor",                 "folder": "Watercolor",           "sorting": True},
]
# Spark folders whose images came from Pinterest (used to recognise the Spark folder
# and to check, on the first run, how many existing images can be matched to pins).
PINTEREST_FOLDERS = ("Environments", "Character-Sketch", "Character-Render", "Photo-Figure", "Photo-Portrait")

DATA_DIR = os.path.join(os.environ.get("LOCALAPPDATA") or os.path.expanduser("~"), "SparkStudio")
SETTINGS_FILE = os.path.join(DATA_DIR, "settings.json")
KNOWN_FILE = os.path.join(DATA_DIR, "known-images.json")
FILTER_FILE = os.path.join(DATA_DIR, "gallery-dl-filter.json")
ARCHIVE_FILE = os.path.join(DATA_DIR, "gdl-archive.sqlite3")
COOKIES_FILE = os.path.join(DATA_DIR, "pinterest-cookies.txt")   # deleted again at the end of each run
LOG_FILE = os.path.join(DATA_DIR, "gallery-dl.log")

IMAGE_EXTS = {".jpg", ".jpeg", ".png", ".webp", ".gif", ".avif", ".bmp", ".heic", ".heif"}
# A pin ID, alone ("311944711663121720") or as gallery-dl names it ("pinterest_311944711663121720_2"),
# and Pinterest's 32-character image code. Copy suffixes like " (1)" are allowed.
PIN_ID_RE = re.compile(r"^(?:pinterest_(\d+)|(\d{9,20}))(?:[ _(-].*)?$", re.IGNORECASE)
HASH_RE = re.compile(r"^([0-9a-f]{32})(?:[ _(-].*)?$", re.IGNORECASE)
E_ID_RE = re.compile(r"^pinterest_(e\d+_[\w-]+)$")             # newer pins have IDs like "e1_AfqPSh..."
DIRECTORY, URL, QUEUE = 2, 3, 6                              # gallery-dl -j message types
GET_EXTS = ("jpg", "jpeg", "png", "webp", "gif", "avif", "bmp")   # images only: Spark can't show video or audio


def norm(name):
    words = re.sub(r"[^a-z0-9]+", " ", name.lower().replace("&", " and ")).split()
    return "".join(w for w in words if w != "and")


def board_rule(name):
    n = norm(name)
    for rule in BOARDS:
        if n == norm(rule["board"]):
            return rule
    for rule in BOARDS:
        if rule.get("loose") and norm(rule["board"]) in n:
            return rule
    return None


def load_json(path, default):
    try:
        with open(path, encoding="utf-8") as f:
            return json.load(f)
    except (OSError, ValueError):
        return default


def save_json(path, data):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    tmp = path + ".tmp"
    with open(tmp, "w", encoding="utf-8") as f:
        json.dump(data, f)
    os.replace(tmp, path)


def ask_yes(question):
    return input(question + " [y/N] ").strip().lower() in ("y", "yes")


def pick_folder(initial=None):
    print("A window will open: choose your Spark folder (the one with Environments, Character-Sketch, ...).")
    try:
        import tkinter
        from tkinter import filedialog
        root = tkinter.Tk()
        root.withdraw()
        root.attributes("-topmost", True)
        path = filedialog.askdirectory(parent=root, title="Choose your Spark folder",
                                       initialdir=initial or "", mustexist=True)
        root.destroy()
    except Exception:
        path = input("Paste the path of your Spark folder and press Enter: ").strip().strip('"')
    return os.path.normpath(path) if path else ""


def looks_like_spark(folder):
    try:
        names = {n.lower() for n in os.listdir(folder)}
    except OSError:
        return False
    return any(f.lower() in names for f in PINTEREST_FOLDERS)


def countdown_start(seconds=10):
    """True to start; False if you pressed C to choose a different folder."""
    if os.name != "nt":
        return input("Press Enter to start, or C then Enter to choose a different folder: ").strip().lower() != "c"
    import msvcrt
    print(f"Starting in {seconds} seconds. Press Enter to start now, or C to choose a different folder.")
    end = time.time() + seconds
    while time.time() < end:
        if msvcrt.kbhit():
            key = msvcrt.getwch().lower()
            if key == "c":
                return False
            if key in ("\r", "\n", " "):
                return True
        time.sleep(0.05)
    return True


def choose_spark_dir(settings):
    folder = settings.get("spark_dir")
    if folder and os.path.isdir(folder):
        print(f"Spark folder: {folder}")
        if countdown_start():
            return folder
    while True:
        folder = pick_folder(folder)
        if not folder:
            return ""
        if looks_like_spark(folder) or ask_yes(
                f"{folder} doesn't contain any of {', '.join(PINTEREST_FOLDERS)}. Use it anyway?"):
            settings["spark_dir"] = folder
            save_json(SETTINGS_FILE, settings)
            print(f"Spark folder: {folder}")
            return folder


def scan(folder):
    """Pin IDs and image hashes found in image file names, image counts per top-level folder,
    and a few names that couldn't be matched."""
    ids, hashes, counts, matched, unmatched = set(), set(), {}, {}, []
    for dirpath, _dirnames, filenames in os.walk(folder):
        rel = os.path.relpath(dirpath, folder)
        top = "" if rel == "." else rel.split(os.sep)[0]
        for fn in filenames:
            stem, ext = os.path.splitext(fn)
            if ext.lower() not in IMAGE_EXTS:
                continue
            counts[top] = counts.get(top, 0) + 1
            stem = re.sub(r" \(\d+\)$", "", stem)
            m = PIN_ID_RE.match(stem)
            h = None if m else HASH_RE.match(stem)
            e = None if (m or h) else E_ID_RE.match(stem)
            if m:
                ids.add(m.group(1) or m.group(2))
            elif h:
                hashes.add(h.group(1).lower())
            elif e:
                ids.add(e.group(1))
                ids.add(re.sub(r"_\d+$", "", e.group(1)))   # without a video's media number
            else:
                if len(unmatched) < 200:
                    unmatched.append((top, fn))
                continue
            matched[top] = matched.get(top, 0) + 1
    return ids, hashes, counts, matched, unmatched


def firefox_logins():
    """[(profile folder, cookies.txt text)] for every Firefox profile with a Pinterest login,
    most recently used first.

    gallery-dl's own Firefox reader ignores cookies.sqlite-wal, where Firefox keeps recent
    changes (often a fresh Pinterest login) while it's running. Copying the -wal file first
    and then the database, and opening the copy, lets SQLite apply those changes."""
    profiles = os.path.join(os.environ.get("APPDATA", ""), "Mozilla", "Firefox", "Profiles")
    databases = glob.glob(os.path.join(profiles, "*", "cookies.sqlite"))

    def last_used(db):   # the -wal file is what changes while Firefox runs
        return max(os.path.getmtime(f) for f in (db, db + "-wal") if os.path.exists(f))

    logins = []
    for db in sorted(databases, key=last_used, reverse=True):
        tmp = tempfile.mkdtemp(prefix="spark-cookies-")
        try:
            copy = os.path.join(tmp, "cookies.sqlite")
            if os.path.exists(db + "-wal"):
                shutil.copyfile(db + "-wal", copy + "-wal")
            shutil.copyfile(db, copy)
            con = sqlite3.connect(copy)
            try:
                ms = con.execute("PRAGMA user_version").fetchone()[0] >= 16
                rows = con.execute(
                    "SELECT host, path, isSecure, expiry, name, value FROM moz_cookies "
                    "WHERE host LIKE '%pinterest.%' AND NOT INSTR(originAttributes, 'userContextId=')").fetchall()
            finally:
                con.close()
        except (OSError, sqlite3.Error):
            continue
        finally:
            shutil.rmtree(tmp, ignore_errors=True)
        if not any(r[4] == "_pinterest_sess" for r in rows):
            continue
        now = int(time.time())
        lines = ["# Netscape HTTP Cookie File"]
        for host, path, secure, expiry, name, value in rows:
            expires = int(expiry / 1000) if ms and expiry else int(expiry or 0)
            if expires == 0:
                expires = now + 86400          # session cookie
            if expires < now:
                continue
            lines.append("\t".join([host, "TRUE" if host.startswith(".") else "FALSE", path or "/",
                                    "TRUE" if secure else "FALSE", str(expires), name, value]))
        logins.append((os.path.basename(os.path.dirname(db)), "\n".join(lines) + "\n"))
    return logins


def use_login(text):
    os.makedirs(DATA_DIR, exist_ok=True)
    with open(COOKIES_FILE, "w", encoding="utf-8", newline="\n") as f:
        f.write(text)


def login_args():
    if os.path.exists(COOKIES_FILE):
        return ["--cookies", COOKIES_FILE]
    return [] if BROWSER == "firefox" else ["--cookies-from-browser", BROWSER]


def gdl_logged(args):
    """Run gallery-dl; return its exit code and the warnings/errors it logged."""
    try:
        os.remove(LOG_FILE)
    except OSError:
        pass
    rc = gdl(["--write-log", LOG_FILE] + args).returncode
    issues = []
    try:
        with open(LOG_FILE, encoding="utf-8", errors="replace") as f:
            issues = [line.strip() for line in f if re.search(r"\]\[(warning|error)\]", line, re.I)]
    except OSError:
        pass
    return rc, issues


def gdl(args, capture=False):
    cmd = [sys.executable, "-m", "gallery_dl", "--config-ignore", *args]   # ignore any personal gallery-dl config
    if capture:
        return subprocess.run(cmd, capture_output=True, text=True, encoding="utf-8", errors="replace")
    return subprocess.run(cmd)


def upgrade_gallery_dl():
    return subprocess.run([sys.executable, "-m", "pip", "install", "--quiet", "--upgrade", "gallery-dl"]).returncode == 0


def list_boards():
    """[(board name, board URL, pin count)] from gallery-dl's board listing (no pins are downloaded)."""
    r = gdl(login_args() + ["-j", f"https://www.pinterest.com/{PINTEREST_USER}/"], capture=True)
    try:
        messages = json.loads(r.stdout or "[]")
    except ValueError:
        messages = []
    boards = [((m[2].get("name") or m[1]).strip(), m[1], m[2].get("pin_count")) for m in messages
              if isinstance(m, list) and len(m) >= 3 and m[0] == QUEUE and isinstance(m[2], dict)]
    problem = "; ".join(m[1].get("message", "") for m in messages
                        if isinstance(m, list) and len(m) >= 2 and m[0] == -1 and isinstance(m[1], dict))
    return boards, problem or (r.stderr or "").strip()[-600:]


def filter_expr(ids, hashes):
    """gallery-dl evaluates this for each file and skips it when False."""
    return (f"str(extension).lower() in {GET_EXTS!r} and str(id) not in {set(ids)!r}"
            f" and str(filename).lower() not in {set(hashes)!r}")


def slug_candidates(name):
    out = []
    for variant in (name.lower().replace("&", " "), name.lower().replace("&", " and ")):
        slug = re.sub(r"[^a-z0-9]+", "-", variant).strip("-")
        if slug and slug not in out:
            out.append(slug)
    return out


def probe(url, count=5):
    """The first few files gallery-dl sees on a board, without downloading.
    Returns (files, whether the board opened, error message)."""
    r = gdl(login_args() + ["-j", "--range", f"1-{count}", url], capture=True)
    try:
        messages = json.loads(r.stdout or "[]")
    except ValueError:
        messages = []
    msgs = [m for m in messages if isinstance(m, list) and m]
    files = [m[2] for m in msgs if m[0] == URL and len(m) >= 3 and isinstance(m[2], dict)]
    opened = bool(files) or any(m[0] == DIRECTORY for m in msgs)
    error = next((m[1].get("message", "") for m in msgs
                  if m[0] == -1 and len(m) >= 2 and isinstance(m[1], dict)), "")
    if not opened and not error:
        error = ((r.stderr or "").strip().splitlines() or [""])[-1]
    return files, opened, error


def fetch_smaller(issues, target):
    """Pinterest sometimes refuses a pin's full-size image (403). Save its 736px version
    instead. Returns (number saved, the issues that remain)."""
    import urllib.request
    saved, remaining, pending = 0, [], None
    for line in issues:
        m = re.search(r"403 Forbidden' for '(https://i\.pinimg\.com/originals/[^']+)'", line)
        if m:
            if pending:
                remaining.append(pending[1])
            pending = (m.group(1), line)
            continue
        m = re.search(r"Failed to download (\S+)", line)
        if m and pending:
            url, warning = pending
            pending = None
            stem, ext = os.path.splitext(m.group(1))
            small = url.replace("/originals/", "/736x/", 1)
            for candidate, save_ext in ((small, ext), (re.sub(r"\.\w+$", ".jpg", small), ".jpg")):
                try:
                    req = urllib.request.Request(candidate, headers={
                        "User-Agent": "Mozilla/5.0", "Referer": "https://www.pinterest.com/"})
                    with urllib.request.urlopen(req, timeout=30) as resp:
                        data = resp.read()
                    os.makedirs(target, exist_ok=True)
                    with open(os.path.join(target, stem + save_ext), "wb") as f:
                        f.write(data)
                    saved += 1
                    break
                except Exception:
                    continue
            else:
                remaining += [warning, line]
            continue
        if pending:
            remaining.append(pending[1])
            pending = None
        remaining.append(line)
    if pending:
        remaining.append(pending[1])
    return saved, remaining


def pin_text(pins):
    return f" ({pins:,} pins)" if isinstance(pins, int) else ""


def image_count(folder):
    return sum(scan(folder)[2].values()) if os.path.isdir(folder) else 0


def resolve_folder(spark, name):
    for entry in os.listdir(spark):
        if entry.lower() == name.lower() and os.path.isdir(os.path.join(spark, entry)):
            return os.path.join(spark, entry)
    return os.path.join(spark, name)


def self_update():
    """Replace this file with the newest version from GitHub and run that instead, so the
    updater never has to be downloaded again. Returns True if the newer version ran."""
    me = os.path.abspath(sys.argv[0]) if sys.argv and sys.argv[0] else ""
    if not me.lower().endswith(".bat") or os.environ.get("SPARK_UPDATED"):
        return False
    import urllib.request
    for url in UPDATE_URLS:
        try:
            req = urllib.request.Request(url, headers={"User-Agent": "spark-updater", "Cache-Control": "no-cache"})
            with urllib.request.urlopen(req, timeout=15) as resp:
                data = resp.read()
        except Exception:
            continue
        m = re.search(rb'^VERSION = "([^"]+)"', data, re.M)
        if not data.startswith(b"@echo off") or not m:
            continue
        latest = m.group(1).decode("ascii", "replace")
        if latest == VERSION:
            return False
        try:
            with open(me, "wb") as f:
                f.write(data)
        except OSError:
            return False
        print(f"Updated the updater from version {VERSION} to {latest}.\n")
        subprocess.run([sys.executable, "-x", me], env=dict(os.environ, SPARK_UPDATED="1"))
        return True
    return False


def main():
    print(f"Spark Studio library updater (version {VERSION})\n")
    os.makedirs(DATA_DIR, exist_ok=True)
    settings = load_json(SETTINGS_FILE, {})
    spark = choose_spark_dir(settings)
    if not spark:
        print("No Spark folder chosen, so nothing was downloaded.")
        return

    print("\nMaking sure gallery-dl is installed and up to date...")
    if not upgrade_gallery_dl():
        print("Couldn't install gallery-dl. Check your internet connection and try again.")
        return

    sorting = os.path.join(os.path.dirname(spark), SORTING)
    os.makedirs(sorting, exist_ok=True)
    home = os.path.dirname(spark)
    where = lambda path: os.path.relpath(path, home)   # e.g. "_Spark\Environments"

    known = load_json(KNOWN_FILE, {})
    ids, hashes, before, matched, unmatched = scan(spark)
    sort_ids, sort_hashes, _, _, _ = scan(sorting)
    ids |= sort_ids
    hashes |= sort_hashes
    ids |= set(known.get("ids", []))
    hashes |= set(known.get("hashes", []))

    if not settings.get("first_run_done"):
        wanted = {f.lower() for f in PINTEREST_FOLDERS}
        total = sum(v for k, v in before.items() if k.lower() in wanted)
        ok = sum(v for k, v in matched.items() if k.lower() in wanted)
        print(f"\nYou have {total} images in your Pinterest folders. {ok} of them have a pin ID or image"
              f" hash in their name, so they'll be skipped.")
        if total and ok < total * 0.9:
            print(f"The other {total - ok} can't be matched to a pin. Any that are still on your boards may be"
                  f" downloaded again as second copies (Spark hides exact copies, but they take up space).")
            examples = [os.path.join(t, f) for t, f in unmatched if t.lower() in wanted][:6]
            if examples:
                print("Examples: " + ", ".join(examples))
            if not ask_yes("Continue?"):
                return

    print("\nReading your Pinterest boards...")
    try:
        os.remove(COOKIES_FILE)
    except OSError:
        pass
    manual = os.path.join(os.path.dirname(os.path.abspath(sys.argv[0])), "pinterest-cookies.txt")
    logins = []
    if os.path.isfile(manual):
        with open(manual, encoding="utf-8", errors="replace") as f:
            logins.append(("pinterest-cookies.txt next to the updater", f.read()))
    if BROWSER == "firefox":
        logins += [(f"Firefox profile {name}", text) for name, text in firefox_logins()]
    if logins:
        use_login(logins[0][1])
        login = f"Using your Pinterest login from {logins[0][0]}."
    elif BROWSER == "firefox":
        login = ("No Pinterest login found in Firefox, so only your public boards are visible. "
                 "Log in at pinterest.com in Firefox, then run this again.")
    else:
        login = f"Using your {BROWSER.title()} login."
    print(login)
    boards, problem = list_boards()
    secret_ok = None   # whether Pinterest accepted a login for a secret board (None: not needed)
    results, missing = [], []
    if not boards:
        print("Couldn't read your Pinterest boards. Make sure you're logged in to Pinterest in "
              f"{BROWSER.title()}, then run this again.")
        if problem:
            print("Details: " + problem)
    else:
        plan, skipped = [], []
        for name, url, pins in boards:
            rule = board_rule(name)
            if rule:
                plan.append((name, url, pins, resolve_folder(sorting if rule.get("sorting") else spark, rule["folder"])))
            else:
                skipped.append(name)
        print(f"Found {len(boards)} boards in your board list.")
        absent = [r for r in BOARDS if not r.get("loose") and not any(board_rule(b[0]) is r for b in boards)]
        if absent and logins:
            # Secret boards only open for a login Pinterest accepts; try each one we found.
            test = absent[0].get("url") or f"https://www.pinterest.com/{PINTEREST_USER}/{slug_candidates(absent[0]['board'])[0]}/"
            secret_ok = False
            for source, text in logins:
                use_login(text)
                if probe(test, 1)[1]:
                    login, secret_ok = f"Using your Pinterest login from {source}.", True
                    break
            if not secret_ok:
                use_login(logins[0][1])
                login = (f"Pinterest didn't accept the login from {', '.join(src for src, _ in logins)}"
                         " for your secret boards.")
            print(login)
        # Pinterest leaves secret boards out of that list, so open those directly by address.
        for rule in BOARDS:
            if rule.get("loose") or any(board_rule(b[0]) is rule for b in boards):
                continue
            print(f"Opening \"{rule['board']}\" directly...")
            tried = []
            candidates = ([rule["url"]] if rule.get("url") else []) + \
                [f"https://www.pinterest.com/{PINTEREST_USER}/{slug}/" for slug in slug_candidates(rule["board"])]
            for candidate in candidates:
                files, opened, error = probe(candidate, 1)
                if opened:
                    board = (files[0].get("board") or {}) if files else {}
                    plan.append((rule["board"], candidate, board.get("pin_count"),
                                 resolve_folder(sorting if rule.get("sorting") else spark, rule["folder"])))
                    break
                tried.append(f"{candidate} ({error or 'not found'})")
            else:
                missing.append((rule["board"], tried))
        for name, _url, pins, target in plan:
            print(f"  {name}{pin_text(pins)} -> {where(target)}")
        for name, _tried in missing:
            print(f"Note: couldn't open a board called \"{name}\".")
        if skipped:
            print("Not downloading these boards: " + ", ".join(skipped))
        for name, url, pins, target in plan:
            print(f"\n=== Pinterest \"{name}\" -> {where(target)} ===")
            had = image_count(target)
            save_json(FILTER_FILE, {"extractor": {"file-filter": filter_expr(ids, hashes)}})
            rc, issues = gdl_logged(["--config", FILTER_FILE] + login_args() + ["--download-archive", ARCHIVE_FILE,
                                    "--sleep-request", "0.5", "-D", target, url])
            smaller, issues = fetch_smaller(issues, target)
            new = image_count(target) - had
            note = f"{smaller} of these saved at 736px (Pinterest refused the full-size image)" if smaller else ""
            if new == 0 and not issues:   # say why nothing came down
                files, _opened, _error = probe(url, 5)
                images = [f for f in files if str(f.get("extension", "")).lower() in GET_EXTS]
                owned = sum(1 for f in images if str(f.get("id")) in ids or str(f.get("filename", "")).lower() in hashes)
                note = (f"checked its first {len(images)} images: {owned} already in your library" if images
                        else "gallery-dl found no images on this board (videos and audio are skipped)")
            if smaller and not issues:
                rc = 0   # the only problems were the refused full-size images, now saved smaller
            results.append((name, pins, where(target), new, rc, issues, note))
            if os.path.isdir(target):  # a pin saved to two boards only comes down once
                new_ids, new_hashes, _, _, _ = scan(target)
                ids |= new_ids
                hashes |= new_hashes

    art = None
    if ARTSTATION_MODE in ("all", "main"):
        target = resolve_folder(sorting, ARTSTATION_FOLDER)
        print(f"\n=== ArtStation likes -> {where(target)} ===")
        args = ["--download-archive", ARCHIVE_FILE, "--sleep-request", "0.5", "-D", target, ARTSTATION_LIKES]
        if ARTSTATION_MODE == "main":   # only the first image of each liked project
            save_json(FILTER_FILE, {"extractor": {"file-filter": "num == 1"}})
            args = ["--config", FILTER_FILE] + args
        had = image_count(target)
        rc, issues = gdl_logged(args)
        art = (where(target), image_count(target) - had, rc, issues)

    try:
        os.remove(COOKIES_FILE)   # don't leave a copy of your login lying around
    except OSError:
        pass
    after_ids, after_hashes, _, _, _ = scan(spark)
    sort_ids, sort_hashes, _, _, _ = scan(sorting)
    save_json(KNOWN_FILE, {"ids": sorted(ids | after_ids | sort_ids),
                           "hashes": sorted(hashes | after_hashes | sort_hashes)})
    settings["first_run_done"] = True
    save_json(SETTINGS_FILE, settings)

    def show_issues(rc, issues):
        for line in issues[:2]:
            print("      " + line[:180])
        if len(issues) > 2:
            print(f"      ...and {len(issues) - 2} more")
        if rc and not issues:
            print("      gallery-dl reported a problem; scroll up for yellow/red lines")

    print("\n=== Done ===")
    print("  " + login)
    for name, pins, folder, new, rc, issues, note in results:
        print(f"  Pinterest \"{name}\"{pin_text(pins)} -> {folder}: {new} new")
        show_issues(rc, issues)
        if note:
            print("      " + note)
    for name, tried in missing:
        print(f"  Not downloaded: couldn't open a board called \"{name}\".")
        for attempt in tried[:2]:
            print("      tried " + attempt[:180])
    if missing and boards:
        print("  Boards in your board list: " + ", ".join(b[0] for b in boards))
    if missing and not secret_ok:
        print("  To get secret boards: in Pinterest, make them public, run this again, then make them")
        print("  secret again. Or save your Pinterest cookies with a Firefox \"cookies.txt\" add-on as")
        print("  pinterest-cookies.txt next to update-spark.bat; it's used first when it's there.")
    if art:
        print(f"  ArtStation likes -> {art[0]}: {art[1]} new")
        show_issues(art[2], art[3])
    else:
        print("  ArtStation: paused (ARTSTATION_MODE is \"off\").")
    if any(os.path.basename(r[2]).lower() == TO_SORT.lower() and r[3] for r in results):
        print(f"Move the images in \"{SORTING}\\{TO_SORT}\" into Photo-Figure or Photo-Portrait when you have a minute.")
    print("When Google Drive finishes syncing, press Refresh in Spark Studio.")


if __name__ == "__main__":
    try:
        sys.stdout.reconfigure(errors="replace")
    except Exception:
        pass
    try:
        if not self_update():
            main()
    except KeyboardInterrupt:
        print("\nStopped.")
    except Exception as exc:
        print(f"\nSomething went wrong: {exc!r}")
        print("Copy the text in this window if you want help with it.")
    sys.exit(0)
