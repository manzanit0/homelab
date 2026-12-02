#!/usr/bin/env python3
"""Fix the tags of the music collection, one album folder at a time.

For each album folder:

1. MusicBrainz is asked what the album is, through the matcher of beets. It
   is asked twice if needed: first with the tags the files already have, then
   with the artist and album taken from the folder names.
2. A candidate is good enough when its distance is at most THRESHOLD and it
   has at least four in five of the files in the folder. Its names, track
   numbers and year are then used, the names in Latin script where
   MusicBrainz has them so and from $RETAG_STATE/spellings.tsv where it
   does not. A folder that $RETAG_STATE/pins.tsv
   gives a release for is that release, however far it is: that is for the
   albums a person has looked at and recognised.
3. Otherwise the folder names are the truth: genre/artist/album, with the
   title and track number taken from the tags when they have them and from
   the file name when they do not. An album whose discs are folders of
   their own (`CD1`, `Album CD2`) gets its disc numbers from them. Where
   the folder names mislead, pins.tsv can give the artist, album, year and
   disc instead.
4. Either way the names are normalised: one capital at the start of each
   word, plain quotes and hyphens, single spaces. The genre is the name of
   the top folder.

    retag.sh scan [FOLDER]     ask MusicBrainz; slow, can be interrupted and
                               run again, and only reads the music
    retag.sh report [FOLDER]   what each album would become
    retag.sh write [FOLDER]    write the tags; add --dry-run to only count
    retag.sh undo FILE         put back what a `write` replaced

FOLDER is relative to the music folder, for example `Soul` or
`Soul/Sade`. `scan` keeps its answers in $RETAG_STATE/scan.jsonl, so
`report` and `write` need neither the network nor a second look at
MusicBrainz, and the rules below can be changed and tried again in seconds.
"""

import argparse
import collections
import datetime
import functools
import json
import os
import re
import stat
import sys
import time
import unicodedata
from pathlib import Path

ROOT = Path(os.environ.get("MUSIC_FOLDER", "/mnt/Heritage/Musica"))
STATE = Path(os.environ.get("RETAG_STATE", Path.home() / "music-retag"))
CACHE = STATE / "scan.jsonl"
# What someone has said of an album folder, one folder to a line, with tabs
# between the parts. Either the ID of its MusicBrainz release:
#     Jazz/Gene Ammons/Red Top<TAB>f07bd48b-...
# and `scan` looks again at a folder whose release is new or has changed. Or
# the names to use in place of what its folders say, any of artist, album,
# year and disc:
#     Rock/Lynyrd Skynyrd/Legend<TAB>artist=Lynyrd Skynyrd<TAB>album=Legend
PINS = STATE / "pins.tsv"

# How far a MusicBrainz candidate may be from the files and still be used:
# 0 is identical. On a trial every candidate up to 0.13 was the right album
# and the ones from 0.22 up were sometimes not.
THRESHOLD = float(os.environ.get("RETAG_THRESHOLD", "0.15"))

AUDIO = {".mp3", ".flac", ".m4a", ".ogg", ".opus", ".wma", ".wav"}
VARIOUS = "Various Artists"

# Top folders that are not a genre. Their files keep the genre they have.
NOT_GENRES = {"MyIpod", "Otros", "Grupos", "Van The Man"}

# What is taken from a MusicBrainz match.
MB_FIELDS = (
    "title", "artist", "albumartist", "album", "track", "tracktotal", "disc",
    "disctotal", "year", "month", "day", "comp", "mb_trackid",
    "mb_releasetrackid", "mb_albumid", "mb_artistid", "mb_albumartistid",
    "mb_releasegroupid",
)
# What is remembered of the tags a file has now.
CUR_FIELDS = ("title", "artist", "albumartist", "album", "track", "disc", "year")
NAMES = ("title", "artist", "albumartist", "album")
# What the files of one album have in common.
SHARED = (
    "album", "albumartist", "comp", "year", "month", "day", "genre",
    "mb_albumid", "mb_albumartistid", "mb_releasegroupid",
)


# ---------------------------------------------------------------- names ----

PUNCT = str.maketrans({
    "’": "'", "‘": "'", "´": "'", "`": "'", "“": '"', "”": '"',
    "‐": "-", "‑": "-", "–": "-", "—": "-", "…": "...",
})
ROMAN = re.compile(r"^[IVX]+$")
PLACEHOLDER = re.compile(
    r"^(unknown( artist| album)?|(artista |album )?desconocido|track|pista|"
    r"audiotrack|titel|untitled|sin titulo)?[\s\d._-]*$", re.I)


def clean(s):
    """Plain quotes and hyphens, single spaces, no space at the ends."""
    s = unicodedata.normalize("NFC", s or "").translate(PUNCT)
    return " ".join(s.split())


def key(s):
    """A name reduced to what matters when comparing two spellings of it."""
    s = unicodedata.normalize("NFKD", clean(s)).casefold().replace("&", "and")
    s = "".join(c for c in s if c.isalnum())
    return s[3:] if s.startswith("the") and len(s) > 3 else s


def titlecase(s):
    """One capital at the start of each word.

    Nothing is made lower case unless the whole name is in capitals, so
    McCartney, UB40 and AC/DC stay as they are. In a name that is all
    capitals, roman numerals, initials (T.B.) and words without a vowel (ZZ,
    DJ) are left alone.
    """
    s = clean(s)
    letters = [c for c in s if c.isalpha()]
    shouting = (
        bool(letters) and all(c.isupper() for c in letters)
        and any(len(w) >= 4 for w in re.findall(r"[^\W\d_]+", s)))

    def word(w):
        bare = w.strip("()[].,:;!?\"'")
        if (shouting and not ROMAN.match(bare)
                and not re.match(r"^(\w\.)+\w?$", bare)
                and re.search(r"[AEIOUÁÉÍÓÚ]", w)):
            w = w.lower()
        return re.sub(
            r"(^'?|[-/(\[\"¿¡.])([^\W\d_])",
            lambda m: m.group(1) + m.group(2).upper(), w)

    return " ".join(word(w) for w in s.split(" "))


def junk(s, kind="name", track=None):
    """True for a tag that says nothing: empty, `Track 01`, artist `01`."""
    s = clean(s)
    if not s or (PLACEHOLDER.match(s) and not s.isdigit()):
        return True
    if s.isdigit():
        return kind == "artist" or (kind == "title" and int(s) == (track or -1))
    return False


def plurality(values):
    """The commonest of `values` by key(), in its commonest spelling, and
    how many of them it is."""
    values = [v for v in values if v]
    if not values:
        return "", 0
    top, n = collections.Counter(key(v) for v in values).most_common(1)[0]
    spelling = collections.Counter(v for v in values if key(v) == top)
    return spelling.most_common(1)[0][0], n


# -------------------------------------------------------------- folders ----

DISC_DIR = re.compile(r"^(?:cd|dis[ck]o?|record)\s*[-_.#]?\s*(\d{1,2})(?!\d)", re.I)
DISC_END = re.compile(
    r"[\s(\[-]+(?:cd|dis[ck]o?)\s*[-_.#]?\s*(\d{1,2})[)\]]?$", re.I)
DISC_ANY = re.compile(
    r"(?<![a-z])(?:cd|dis[ck]o?|record)\s*[-_.#]?\s*(\d{1,2})(?!\d)", re.I)
VA_PREFIX = re.compile(
    r"^(?:v\.?\s?a\.?|various(?: artists)?|varios(?: artistas)?)\s*-\s*(.+)$",
    re.I)
VA_NAMES = {"va", "various", "variousartists", "varios", "variosartistas"}
QUALITY = re.compile(
    r"(?:\s+[@\[(]?|\s*[@\[(])(?:(?:128|160|192|224|256|320)\s*(?:kbps|k)?|"
    r"flac|mp3|vbr|v0)[\])]?$", re.I)
VOLUME = re.compile(r"^vol(?:ume)?\.?\s*\d+(?:\s*[(\[][^)\]]*[)\]])?$", re.I)
YEAR_END = re.compile(r"\s*[(\[]((?:19|20)\d\d)[)\]]$")
YEAR_START = re.compile(
    r"^[(\[]?((?:19|20)\d\d)[)\]]?(?:\s*[-.]\s+|\s+[-.]?\s*)(?=\S)")


def spaced(s):
    """`Chico_Buarque-O_Essencial`: underscores that stand for spaces."""
    return s.replace("_", " ") if "_" in s and " " not in s else s


def starts_with_name(text, name):
    return bool(name) and (
        key(text) == key(name)
        or re.match(re.escape(clean(name)) + r"\b", clean(text), re.I))


def album_name(name, artist):
    """The album and year in a folder name such as
    `Jethro Tull - Aqualung (1971) @320` or `1974 - T.B. Sheets`."""
    s, year = spaced(clean(name)), None
    while (m := QUALITY.search(s)):
        s = s[:m.start()]
    if (m := YEAR_END.search(s)):
        year, s = int(m.group(1)), s[:m.start()]
    if (m := YEAR_START.match(s)):
        year, s = year or int(m.group(1)), s[m.end():]
    # `Artist - Album`, and `Artist-Album` when the artist is exactly that.
    m = re.match(r"^(.+?)(?:\s+-\s*|\s*-\s+)(.+)$", s)
    if m and starts_with_name(m.group(1), artist):
        s = m.group(2)
    elif (m := re.match(r"^(.+?)-(.+)$", s)) and key(m.group(1)) == key(artist or ""):
        s = m.group(2)
    return s.strip(" -") or clean(name), year


def folders(rel_dir, tag_artist="", tag_album=""):
    """What the folders an album is in say about it.

    The first folder is the genre, the last one the album and the one above
    it the artist. Folders in between group artists (`Jazz/Cantantes
    Femeninas/Eva Cassidy/Imagine`) or albums (a box set), so when one of the
    folders above is named like the artist in the tags, that one is the
    artist.
    """
    out = dict(genre=None, artist=None, album=None, year=None, disc=None)
    parts = Path(rel_dir).parts
    if not parts:
        return out
    out["genre"], rest = parts[0], list(parts[1:])
    if not rest:
        return out

    if len(rest) >= 2 and (m := DISC_DIR.match(rest[-1])):
        title = rest[-1][m.end():].strip(" -_.:")
        if len(title) > 2 and starts_with_name(rest[-2], tag_artist):
            # `Anonymous 4/CD2 - Wolcum Yule`: an artist's albums, numbered.
            rest[-1] = title
        else:
            out["disc"] = int(m.group(1))
            rest.pop()
    name, above = rest[-1], rest[:-1]

    # The folder above that is named like the artist in the tags or, failing
    # that, like the start of an `Artist - Album` folder name.
    k = key(tag_artist)
    prefix = re.match(r"^(.+?)\s+-\s*\S", clean(name))
    named = next(
        (i for wanted in (k, key(prefix.group(1)) if prefix else "")
         for i in reversed(range(len(above))) if wanted and key(above[i]) == wanted),
        None)
    artist = above[named] if named is not None else (above[-1] if above else None)

    if out["disc"] is None and (m := DISC_END.search(name)):
        out["disc"] = int(m.group(1))
        if named is not None and named < len(above) - 1:
            name = above[-1]          # a disc inside a box set
        else:
            name = name[:m.start()]

    if (m := VA_PREFIX.match(clean(name))):
        artist, name = VARIOUS, m.group(1)
    elif artist and key(artist) in VA_NAMES:
        artist = VARIOUS
    elif (k and key(name) == k and named is None and out["disc"] is None
            and not (above and key(above[-1]) == key(tag_album))):
        # An artist folder with loose tracks in it. (When the folder above
        # is named like the album tag, the two tags are just swapped.)
        return {**out, "artist": name}
    elif not above:
        m = re.match(r"^(.+?)\s+-\s+(.+)$", clean(name))
        if m and (not k or key(m.group(1)) == k):
            artist = m.group(1) if not k else tag_artist
            name = m.group(2)

    album, year = album_name(name, artist or tag_artist)
    if above and VOLUME.match(album):
        # `Born to Swing/Vol. 2`: the folder above is the rest of the name.
        series, series_year = album_name(above[-1], artist or tag_artist)
        album, year = f"{series} {album}", year or series_year
    out.update(artist=artist, album=album, year=year)
    return out


def from_filename(stem, names, numbered):
    """(disc, track, title) from a file name such as `01 - Title`,
    `1-05 Title` or `Artist - Album - 05 - Title`. `names` are the key()s of
    the artist and album, which are dropped; `numbered` says whether a
    leading number is a track number in this folder."""
    def drop(s):
        segs = re.split(r"\s+-\s+", s)
        while len(segs) > 1 and key(segs[0]) in names:
            segs.pop(0)
        return " - ".join(segs)

    s, disc, track = drop(spaced(clean(stem))), None, None
    m = re.match(r"^(?:(\d)[-.])?(\d{1,3})(?!\d)\s*[-._)]*\s*(.*)$", s)
    if m and numbered:
        disc = int(m.group(1)) if m.group(1) else None
        track, rest = int(m.group(2)), drop(m.group(3))
        if rest:                       # a file named just `07` keeps that name
            s = re.sub(rf"^0*{track}\s+(?=\S)", "", rest)   # `11 11 Brain Worker`
        if track >= 100 and disc is None:
            disc, track = divmod(track, 100)
    return disc, track, s


def fallback(album):
    """Tags for each file of an album from its folders. Returns
    {path: tags}; a field that the folders say nothing about is left out and
    so keeps the value it has."""
    files = album["files"]
    track_artists = [
        "" if junk(f["cur"].get("artist"), "artist") else clean(f["cur"]["artist"])
        for f in files]
    album_artists = [
        a for f in files
        if not junk(a := f["cur"].get("albumartist"), "artist")
        and key(a) not in VA_NAMES]
    tag_artist = plurality(album_artists or track_artists)[0]
    top_artist, top_count = plurality(track_artists)
    tagged = [a for a in track_artists if a]

    tag_album = plurality([f["cur"].get("album") for f in files])[0]
    info = folders(album["dir"], tag_artist, tag_album)
    artist = info["artist"]
    if artist and artist != VARIOUS:
        # A folder that groups several artists is not an artist: the tags
        # name many, none of them often, and few of them like the folder.
        related = sum(
            1 for a in tagged if key(artist) in key(a) or key(a) in key(artist))
        if (len(tagged) >= len(files) / 2 and top_count < len(files) / 2
                and related < len(tagged) / 2):
            artist = VARIOUS
    elif not artist and info["album"]:
        # An album straight under its genre: the tags say whose it is.
        if tagged and top_count >= 0.75 * len(files):
            artist = top_artist
        elif len(tagged) >= len(files) / 2:
            artist = VARIOUS
    # What someone has said of this folder comes before what it is named.
    given = read_pins().get(album["dir"], {})
    artist = given.get("artist", artist)

    def folder(d):
        """What the folder a file is in says: the discs of an album are
        often folders of their own, inside the album's or beside it."""
        o = folders(d, tag_artist, tag_album)
        if Path(album["dir"]) not in Path(d).parents:
            return o
        # Inside the album's folder, so one of its discs.
        m = DISC_ANY.search(Path(d).name)
        o["disc"] = o["disc"] or (int(m.group(1)) if m else None)
        if info["album"] and key(info["album"]) != key(artist or ""):
            return {**o, "album": info["album"], "year": info["year"]}
        # The folder above is the artist's: `Neil Diamond/Greatest Hits CD1`.
        if o["album"] and key(o["album"]) == key(artist or tag_artist or ""):
            o["album"] = None
        return o

    own = {}
    for f in files:
        d = str(Path(f["path"]).parent)
        if d not in own:
            own[d] = {
                **folder(d),
                **{k: given[k] for k in ("album", "year", "disc") if k in given}}

    names = {
        key(n) for n in (
            artist, info["artist"], tag_artist, *(o["album"] for o in own.values()))
        if n}
    stems = [Path(f["path"]).stem for f in files]
    numbered = sum(s[:1].isdigit() for s in stems) >= 0.8 * len(stems)

    out = {}
    for f, stem, track_artist in zip(files, stems, track_artists):
        cur, t = f["cur"], {}
        here = own[str(Path(f["path"]).parent)]
        if info["genre"] and info["genre"] not in NOT_GENRES:
            t["genre"] = info["genre"]
        if artist:
            t["albumartist"] = artist
            t["comp"] = artist == VARIOUS
            if artist == VARIOUS:
                if track_artist:
                    t["artist"] = track_artist
            elif "artist" in given:
                t["artist"] = artist
            elif track_artist and key(artist) in key(track_artist):
                # `Tony Bennett & Lady Gaga` in a Tony Bennett folder.
                t["artist"] = track_artist if key(track_artist) != key(artist) else artist
            else:
                t["artist"] = artist
        if here["album"]:
            t["album"] = here["album"]
        if here["year"]:
            t["year"] = here["year"]

        disc, number, title = from_filename(stem, names, numbered)
        track = cur.get("track") or number
        if junk(cur.get("title"), "title", track):
            t["title"] = title
        else:
            # A title tag that repeats the track number: `05 - Title`.
            m = re.match(r"^(\d{1,3})\s*[-.]\s+(\S.*)$", clean(cur["title"]))
            t["title"] = m.group(2) if m and int(m.group(1)) == track else cur["title"]
        if number and not cur.get("track"):
            t["track"] = number
        if here["disc"] or (disc and not cur.get("disc")):
            t["disc"] = here["disc"] or disc
        out[f["path"]] = t
    return out


def plan(album):
    """The tags each file of a scanned album should have: {path: tags}."""
    if album.get("match"):
        genre = Path(album["dir"]).parts[:1]
        out = {}
        for path, tags in album["match"]["tags"].items():
            t = dict(tags)
            for k in ("month", "day"):
                t[k] = t.get(k) or None
            if genre and genre[0] not in NOT_GENRES:
                t["genre"] = genre[0]
            out[path] = t
        if len(out) < len(album["files"]):
            # Files the release does not have, a bonus track say: named from
            # the folders like any other, but kept in this album.
            shared = {
                k: t[k] for k in SHARED if k in (t := next(iter(out.values())))}
            for path, t in fallback(album).items():
                out.setdefault(path, {**t, **shared})
    else:
        out = fallback(album)
    cur = {f["path"]: f["cur"] for f in album["files"]}
    for path, t in out.items():
        for k in ("artist", "albumartist"):
            # Also a name the file keeps because the folders say nothing.
            name_now = t.get(k) or cur[path].get(k)
            for name, latin in read_spellings().items():
                if name_now and name in name_now:
                    name_now = t[k] = name_now.replace(name, latin)
        for k in NAMES:
            if t.get(k):
                t[k] = titlecase(t[k])
    return out


# ----------------------------------------------------------------- scan ----

def read_cache(prefix=""):
    """The scanned albums, last answer for each folder, in folder order."""
    albums = {}
    if CACHE.exists():
        with CACHE.open(encoding="utf-8") as f:
            for line in f:
                try:
                    album = json.loads(line)
                except ValueError:
                    continue          # a line cut short by an interruption
                albums[album["dir"]] = album
    prefix = prefix.strip("/")
    return [
        a for d, a in sorted(albums.items())
        if not prefix or d == prefix or d.startswith(prefix + "/")]


def beets():
    """Set beets up as a library, without its own config or database."""
    os.environ["BEETSDIR"] = str(STATE / "beets")
    (STATE / "beets").mkdir(parents=True, exist_ok=True)
    from beets import config, plugins
    config["plugins"] = ["musicbrainz"]
    config["original_date"] = True      # the year the album came out, not
                                        # the year of this reissue
    config["per_disc_numbering"] = True  # disc 2 starts again at track 1
    config["raise_on_error"] = True     # a network error is not "no match"
    # Names in Latin script: `Pyotr Ilyich Tchaikovsky`, where MusicBrainz
    # has that spelling beside `Пётр Ильич Чайковский`.
    config["import"]["languages"] = ["en"]
    plugins.load_plugins()


# The few artist names that MusicBrainz has in no Latin spelling, or that
# the tags have garbled, and the one to use, with a tab between them:
#     Виктор Попов<TAB>Viktor Popov
SPELLINGS = STATE / "spellings.tsv"


@functools.lru_cache(maxsize=None)
def read_spellings():
    """{a name as MusicBrainz has it: its Latin spelling}."""
    out = {}
    if SPELLINGS.exists():
        for line in SPELLINGS.read_text(encoding="utf-8").splitlines():
            name, _, latin = line.partition("\t")
            if name.strip() and latin.strip():
                out[name.strip()] = latin.strip()
    return out


@functools.lru_cache(maxsize=None)
def read_pins():
    """{folder: what pins.tsv says of it}: {"release": ID}, or the names
    given for it under artist, album, year and disc."""
    pins = {}
    if PINS.exists():
        for line in PINS.read_text(encoding="utf-8").splitlines():
            folder, *given = (part.strip() for part in line.split("\t"))
            given = [g for g in given if g]
            if not folder or not given:
                continue
            if "=" not in given[0]:
                pin = {"release": given[0]}
            else:
                pin = dict(g.split("=", 1) for g in given if "=" in g)
                for k in ("year", "disc"):
                    if k in pin:
                        pin[k] = int(pin[k])
            pins[folder.strip("/") or "."] = pin
    return pins


def candidates(items, artist=None, album=None, ids=()):
    from beets.autotag import Source, tag_album
    for attempt in range(4):
        try:
            return tag_album(
                Source.from_items(items), artist, album, list(ids)).candidates
        except Exception as e:  # MusicBrainz is down, or the network is
            if attempt == 3:
                raise
            print(f"    lookup failed ({e}); trying again in a minute", flush=True)
            time.sleep(60)


def lookup(items, info):
    """(match, best) for the items of one album folder. `match` is the first
    candidate that is good enough, or None; `best` describes the closest
    candidate either way."""
    def pick(found, how, state):
        good = []
        for c in found:
            d = float(c.distance)
            if state["best"] is None or d < state["best"]["distance"]:
                state["best"] = dict(
                    distance=round(d, 3), artist=c.info.artist,
                    album=c.info.album, id=c.info.album_id, by=how)
            if d <= THRESHOLD and len(c.extra_items) <= len(items) // 5:
                good.append(c)
        # One that has every file, if there is one, then the closest.
        return min(
            good, key=lambda c: (bool(c.extra_items), float(c.distance)),
            default=None)

    state = {"best": None}
    tag_terms = None
    if any(i.artist or i.album for i in items):
        from beets.util import get_most_common_tags
        likely = get_most_common_tags(items)
        tag_terms = (key(likely.artist), key(likely.album))
        if (c := pick(candidates(items), "tags", state)):
            return c, state["best"]

    # Again, as if the files were tagged the way their folders are named.
    artist, album = info["artist"], info["album"]
    if artist and album and (key(artist), key(album)) != tag_terms:
        for i in items:
            i.album = album
            i.albumartist = artist
            if artist != VARIOUS or not i.artist:
                i.artist = artist
        if (c := pick(candidates(items, artist, album), "folders", state)):
            return c, state["best"]
    return None, state["best"]


def scan(args):
    beets()
    from beets.importer.tasks import albums_in_dir
    from beets.library import Item

    def rel(path):
        return os.path.relpath(os.fsdecode(path), ROOT)

    pins = {
        d: pin["release"] for d, pin in read_pins().items() if "release" in pin}

    def settled(album):
        """False for a folder whose pin is not what it was scanned with."""
        match = album.get("match") or {}
        if album["dir"] in pins or match.get("pinned"):
            return pins.get(album["dir"]) == match.get("id")
        return True

    done = {a["dir"] for a in read_cache() if settled(a)}
    top = ROOT / args.folder
    if not top.is_dir():
        sys.exit(f"{top} is not a folder")
    n = 0
    with CACHE.open("a", encoding="utf-8") as cache:
        for dirs, paths in albums_in_dir(os.fsencode(top)):
            where = rel(dirs[0])
            if where in done:
                continue
            items, unreadable = [], []
            for p in paths:
                if Path(os.fsdecode(p)).suffix.lower() not in AUDIO:
                    continue
                try:
                    items.append(Item.from_path(p))
                except Exception:
                    unreadable.append(rel(p))
            if not items:
                continue

            album = dict(
                dir=where, unreadable=unreadable, match=None,
                files=[
                    dict(path=rel(i.path), cur={k: i.get(k) for k in CUR_FIELDS})
                    for i in items])
            tag_artist = plurality(
                [a for i in items
                 if not junk(a := i.albumartist or i.artist, "artist")])[0]
            info = folders(where, tag_artist, plurality([i.album for i in items])[0])
            # A file without a title or a track number is matched on the
            # ones in its name.
            names = {key(x) for x in (info["artist"], info["album"], tag_artist) if x}
            stems = [Path(os.fsdecode(i.path)).stem for i in items]
            numbered = sum(s[:1].isdigit() for s in stems) >= 0.8 * len(stems)
            for i, stem in zip(items, stems):
                if junk(i.title, "title", i.track):
                    i.title = from_filename(stem, names, True)[2]
                if not i.track:
                    i.track = from_filename(stem, names, numbered)[1] or 0

            if where in pins:
                found = candidates(items, ids=[pins[where]])
                if not found:
                    sys.exit(f"{where}: MusicBrainz has no release {pins[where]}")
                match = found[0]
                album["best"] = dict(
                    distance=round(float(match.distance), 3),
                    artist=match.info.artist, album=match.info.album,
                    id=match.info.album_id, by="pin")
            else:
                match, album["best"] = lookup(items, info)
            if match:
                album["match"] = dict(
                    distance=round(float(match.distance), 3),
                    id=match.info.album_id, pinned=where in pins,
                    tags={
                        rel(item.path): {
                            k: data[k] for k in MB_FIELDS if data.get(k) is not None}
                        for item, data in match.merged_pairs})
            cache.write(json.dumps(album, ensure_ascii=False) + "\n")
            cache.flush()
            n += 1
            best = album["best"]
            print(
                f"{n:5} {'MusicBrainz' if match else 'folders':11} "
                f"{best['distance'] if best else '':5} {where}", flush=True)
    print(f"scanned {n} album folders; `report` shows what they would become")


# --------------------------------------------------------------- report ----

def report(args):
    albums = read_cache(args.folder)
    if not albums:
        sys.exit("nothing scanned yet: run `scan` first")
    lines, matched, tracks, matched_tracks = [], 0, 0, 0
    for album in albums:
        tags = plan(album)
        tracks += len(tags)
        first = next(iter(tags.values()))
        artists = {t.get("albumartist") or t.get("artist") or "?" for t in tags.values()}
        albums_ = {t.get("album") or "?" for t in tags.values()}
        what = " | ".join([
            first.get("albumartist") or (artists.pop() if len(artists) == 1 else "?"),
            albums_.pop() if len(albums_) == 1 else f"({len(albums_)} albums)",
            str(first.get("year") or "-"), f"{len(tags)} tracks"])
        best = album.get("best")
        if album.get("match"):
            matched += 1
            matched_tracks += len(tags)
            source = f"MusicBrainz {album['match']['distance']:.2f}"
            if album["match"].get("pinned"):
                source += ", chosen in pins.tsv"
            if (extra := len(tags) - len(album["match"]["tags"])):
                source += f", {extra} of the files not on that release"
        else:
            source = "folders" + (
                f" (closest {best['distance']:.2f}: {best['artist']} - {best['album']})"
                if best else " (nothing found)")
        lines.append(f"{album['dir']}\n    -> {what}\n       from {source}")
    summary = (
        f"{len(albums)} album folders, {tracks} tracks\n"
        f"from MusicBrainz: {matched} folders, {matched_tracks} tracks\n"
        f"from folder names: {len(albums) - matched} folders, "
        f"{tracks - matched_tracks} tracks\n")
    out = STATE / "report.txt"
    out.write_text(summary + "\n" + "\n".join(lines) + "\n", encoding="utf-8")
    print(summary + f"each album: {out}")


# ---------------------------------------------------------------- write ----

def same(a, b):
    return (a or None) == (b or None)


def put(mf, tags):
    """Set tags on an open file; a field whose value is None is removed."""
    for k, v in tags.items():
        if v is None:
            delattr(mf, k)
        else:
            setattr(mf, k, v)
    mf.save()


def write(args):
    from mediafile import MediaFile
    albums = read_cache(args.folder)
    if not albums:
        sys.exit("nothing scanned yet: run `scan` first")
    if not args.dry_run and not os.access(ROOT / albums[0]["dir"], os.W_OK):
        sys.exit(
            f"{ROOT / albums[0]['dir']} is not writable by this user: the "
            "disk has to be mounted read-write for it first")
    undo = STATE / f"undo-{datetime.datetime.now():%Y%m%d-%H%M%S}.jsonl"
    changed, failed, fields = 0, 0, collections.Counter()
    log = None
    for album in albums:
        for path, tags in plan(album).items():
            try:
                mf = MediaFile(ROOT / path)
                old = {k: getattr(mf, k) for k in tags}
                new = {k: v for k, v in tags.items() if not same(old[k], v)}
                if not new:
                    continue
                if args.dry_run and changed < args.show:
                    print(path)
                    for k, v in new.items():
                        print(f"    {k}: {old[k]!r} -> {v!r}")
                if not args.dry_run:
                    # The old values are on disk before the file is touched.
                    log = log or undo.open("a", encoding="utf-8")
                    log.write(json.dumps(
                        dict(path=path, old={k: old[k] for k in new}),
                        ensure_ascii=False) + "\n")
                    log.flush()
                    # A file marked read-only, an attribute on exFAT, is
                    # opened up for the save and marked again after it.
                    mode = (ROOT / path).stat().st_mode
                    locked = not mode & stat.S_IWUSR
                    if locked:
                        (ROOT / path).chmod(mode | stat.S_IWUSR)
                    try:
                        put(mf, new)
                    finally:
                        if locked:
                            (ROOT / path).chmod(mode)
                changed += 1
                fields.update(new.keys())
            except Exception as e:
                failed += 1
                print(f"FAILED {path}: {e}", file=sys.stderr)
    verb = "would change" if args.dry_run else "changed"
    print(f"{verb} {changed} files, {failed} failed")
    for k, n in fields.most_common():
        print(f"    {k:18} {n}")
    if log:
        log.close()
        print(f"to put the old tags back: retag.sh undo {undo}")


def undo(args):
    from mediafile import MediaFile
    restored = failed = 0
    with open(args.file, encoding="utf-8") as f:
        lines = f.readlines()
    # Newest first, so a file written twice ends up as it first was.
    for line in reversed(lines):
        entry = json.loads(line)
        try:
            put(MediaFile(ROOT / entry["path"]), entry["old"])
            restored += 1
        except Exception as e:
            failed += 1
            print(f"FAILED {entry['path']}: {e}", file=sys.stderr)
    print(f"restored {restored} files, {failed} failed")


def main():
    parser = argparse.ArgumentParser(
        description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = parser.add_subparsers(dest="command", required=True)
    for name, func in (("scan", scan), ("report", report), ("write", write)):
        p = sub.add_parser(name)
        p.add_argument("folder", nargs="?", default="")
        p.set_defaults(func=func)
        if name == "write":
            p.add_argument("--dry-run", action="store_true")
            p.add_argument("--show", type=int, default=20,
                           help="with --dry-run, how many files to print")
    p = sub.add_parser("undo")
    p.add_argument("file")
    p.set_defaults(func=undo)
    args = parser.parse_args()
    STATE.mkdir(parents=True, exist_ok=True)
    args.func(args)


if __name__ == "__main__":
    main()
