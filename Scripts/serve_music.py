#!/usr/bin/env python3
"""Foreground, read-only Subsonic server for Medio on a LAN or Cloudflare Tunnel.

No dependencies beyond Python 3 and ffprobe/ffmpeg (for tags and cover art).
No background service, uploads, or changes to the music folder.
"""

import argparse
import hashlib
import json
import math
import mimetypes
import os
from pathlib import Path
import re
import secrets
import shutil
import signal
import socket
import stat
import subprocess
import sys
import tempfile
import threading
import unicodedata
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlsplit


AUDIO_TYPES = {
    ".mp3": "audio/mpeg", ".m4a": "audio/mp4", ".mp4": "audio/mp4",
    ".flac": "audio/flac", ".wav": "audio/wav", ".aac": "audio/aac",
    ".aif": "audio/aiff", ".aiff": "audio/aiff", ".alac": "audio/mp4",
    ".ogg": "audio/ogg", ".opus": "audio/ogg", ".wma": "audio/x-ms-wma",
}
VIDEO_TYPES = {".mkv": "video/x-matroska", ".mp4": "video/mp4", ".mov": "video/quicktime", ".m4v": "video/mp4", ".webm": "video/webm", ".avi": "video/x-msvideo", ".mpg": "video/mpeg", ".mpeg": "video/mpeg", ".ts": "video/mp2t", ".m2ts": "video/mp2t", ".mts": "video/mp2t", ".wmv": "video/x-ms-wmv", ".flv": "video/x-flv", ".ogv": "video/ogg", ".3gp": "video/3gpp", ".vob": "video/mpeg"}
MEDIA_TYPES = {**AUDIO_TYPES, **VIDEO_TYPES}
LYRIC_TYPES = {".lrc", ".txt", ".srt", ".vtt"}
MAX_LYRIC_BYTES = 8 * 1024 * 1024
TRACK_AUDIO_TYPES = {**AUDIO_TYPES, ".ac3": "audio/ac3", ".eac3": "audio/eac3", ".dts": "audio/vnd.dts"}
TRACK_LANGUAGES = {"eng": "en", "en": "en", "ces": "cs", "cze": "cs", "cs": "cs", "deu": "de", "ger": "de", "de": "de", "fra": "fr", "fre": "fr", "fr": "fr", "slk": "sk", "slo": "sk", "sk": "sk", "spa": "es", "es": "es", "ita": "it", "it": "it", "por": "pt", "pt": "pt", "jpn": "ja", "ja": "ja", "kor": "ko", "ko": "ko", "zho": "zh", "chi": "zh", "zh": "zh", "rus": "ru", "ru": "ru", "ukr": "uk", "uk": "uk", "bul": "bg", "bg": "bg", "ara": "ar", "ar": "ar", "hin": "hi", "hi": "hi", "pol": "pl", "pl": "pl", "nld": "nl", "dut": "nl", "nl": "nl"}


def movie_signature(filename):
    base = Path(filename).name
    if Path(base).suffix.lower() in set(MEDIA_TYPES) | LYRIC_TYPES | set(TRACK_AUDIO_TYPES):
        base = Path(base).stem
    words = lyric_key(base).split()
    release = {"internal", "web", "webdl", "webrip", "bluray", "brrip", "bdrip", "dvdrip", "hdtv", "hdrip", "remux", "x264", "h264", "x265", "h265", "hevc", "avc", "1080p", "720p", "2160p", "480p", "hdr", "dv", "proper", "repack", "aac", "ac3", "eac3", "dts"}
    end, year = len(words), None
    for index, word in enumerate(words):
        if index == 0:
            continue
        if len(word) == 4 and word.isdigit() and 1888 <= int(word) <= 2100:
            end, year = index, int(word)
            break
        if word in release:
            end = index
            break
    language = next((TRACK_LANGUAGES[word] for word in reversed(words[-3:]) if word in TRACK_LANGUAGES), None)
    title_words = words[:end]
    extra = {"lyrics", "lyric", "subtitles", "subtitle", "captions", "caption", "audio", "dub", "forced", "sdh", "cc"}
    if end == len(words):
        while len(title_words) > 1 and title_words[-1] in extra:
            title_words.pop()
        # Language markers are an explicit filename suffix. A title ending in
        # 'It', for example, is not an Italian language marker.
        if len(title_words) > 1 and re.search(r"[._-](?:" + "|".join(TRACK_LANGUAGES) + r")(?:[._-](?:forced|sdh|cc))?$", base, re.IGNORECASE):
            if title_words[-1] in TRACK_LANGUAGES:
                title_words.pop()
        while len(title_words) > 1 and title_words[-1] in extra:
            title_words.pop()
    words = title_words
    return " ".join(words), year, language


def movie_sidecar_matches(movie, candidate):
    title, year, _ = movie_signature(movie)
    other, other_year, _ = movie_signature(candidate)
    return bool(title) and title == other and (not year or not other_year or year == other_year)


def key(value):
    return unicodedata.normalize("NFKD", value).casefold()


def lyric_key(value):
    return " ".join("".join(character if character.isalnum() else " " for character in key(value)
                            if not unicodedata.combining(character)).split())


def read_lyric(path, root):
    """Read only a bounded regular lyric file within the original share."""
    root = root.resolve(strict=True)
    path = path.absolute()
    if path.is_symlink() or not path.is_file() or not path.resolve(strict=True).is_relative_to(root):
        raise FileNotFoundError
    # A renamed parent must not turn a known lyric path into an external symlink.
    for parent in path.parents:
        if parent.resolve() == root:
            break
        if parent.is_symlink():
            raise FileNotFoundError
    with path.open("rb") as source:
        data = source.read(MAX_LYRIC_BYTES + 1)
    if len(data) > MAX_LYRIC_BYTES:
        raise ValueError("Lyric file is too large")
    encodings = ("utf-16", "utf-8-sig", "latin-1") if data.startswith((b"\xff\xfe", b"\xfe\xff")) else ("utf-8-sig", "utf-16", "latin-1")
    for encoding in encodings:
        try:
            return data.decode(encoding).strip()
        except UnicodeError:
            pass
    return ""


def structured_lyric(text):
    """Translate common sidecar timing into the line-level Subsonic schema."""
    lines, offset = [], 0
    offset_match = re.search(r"^\[offset:([+-]?\d+)\]", text, re.MULTILINE | re.IGNORECASE)
    if offset_match:
        offset = max(-86400000, min(86400000, int(offset_match[1])))
    for raw in text.splitlines():
        stamps = list(re.finditer(r"\[(\d{1,4}):(\d{2})(?:[.:](\d{1,3}))?\]", raw))
        if not stamps:
            continue
        value = raw[stamps[-1].end():].strip()
        for stamp in stamps:
            ms = (int(stamp[1]) * 60 + int(stamp[2])) * 1000 + int((stamp[3] or "0").ljust(3, "0"))
            lines.append(dict(start=ms, value=value))
    if lines:
        return dict(synced=True, offset=offset, line=sorted(lines, key=lambda line: line["start"]))
    # SRT and WebVTT timing; ignore numeric cue identifiers and the WEBVTT header.
    cue_pattern = re.compile(r"(?m)^(\d{1,3}):(\d{2}):(\d{2})[,.](\d{3})\s*-->[^\n]*\n([^\n]*(?:\n(?!\s*\n)[^\n]+)*)")
    for cue in cue_pattern.finditer(text):
        start = (int(cue[1]) * 3600 + int(cue[2]) * 60 + int(cue[3])) * 1000 + int(cue[4])
        lines.append(dict(start=start, value=cue[5].strip()))
    if lines:
        return dict(synced=True, line=lines)
    plain = [line for line in text.splitlines() if not re.match(r"^\[(?:ti|ar|al|by|offset|length):", line, re.IGNORECASE)]
    return dict(synced=False, line=[dict(value=line) for line in plain])


def identity(prefix, value):
    return prefix + hashlib.sha256(value.encode()).hexdigest()[:24]


def number(value):
    match = re.match(r"\d+", str(value or ""))
    return int(match[0]) if match else 0


class Catalog:
    def __init__(self, root, ffprobe):
        self.root = root.resolve(strict=True)
        self.files, self.songs, self.albums, self.artists = {}, {}, {}, {}
        self.album_songs, self.artist_albums = {}, {}
        self.directories, self.directory_children = {}, {}
        self.lyric_files = []
        self.track_files = {}
        self.sidecar_audio_files = []
        self.root_directory_id = self.add_directory(self.root)
        for directory, dirs, names in os.walk(self.root, followlinks=False):
            dirs[:] = sorted(d for d in dirs if not d.startswith(".") and not (Path(directory) / d).is_symlink())
            self.add_directory(Path(directory))
            for name in sorted(names):
                path = Path(directory) / name
                if name.startswith(".") or path.is_symlink():
                    continue
                try:
                    if path.suffix.lower() in LYRIC_TYPES:
                        text = read_lyric(path, self.root)
                        tags = {match[1].lower(): match[2] for match in re.finditer(r"^\[(ti|ar|al):([^\]\n]*)\]", text, re.MULTILINE | re.IGNORECASE)}
                        self.lyric_files.append(dict(path=path, title=lyric_key(tags.get("ti", "")),
                                                    artist=lyric_key(tags.get("ar", "")), album=lyric_key(tags.get("al", "")),
                                                    filename=lyric_key(path.stem)))
                    elif path.suffix.lower() in MEDIA_TYPES:
                        self.add(path, ffprobe)
                        added = self.songs.get(identity("s-", path.relative_to(self.root).as_posix()))
                        if path.suffix.lower() in TRACK_AUDIO_TYPES and added and not added.get("isVideo"):
                            self.sidecar_audio_files.append(path)
                    elif path.suffix.lower() in TRACK_AUDIO_TYPES:
                        self.sidecar_audio_files.append(path)
                except (OSError, ValueError, subprocess.SubprocessError):
                    print("Skipped an unreadable media or lyric file.", file=sys.stderr)
        # Index neighbouring sidecars once. Browsing huge libraries must not
        # compare every movie with every file for each request.
        captions_by_title, audio_by_title = {}, {}
        for lyric in self.lyric_files:
            captions_by_title.setdefault(movie_signature(lyric["path"].name)[0], []).append(lyric["path"])
        for audio in self.sidecar_audio_files:
            audio_by_title.setdefault(movie_signature(audio.name)[0], []).append(audio)
        for song_id, song in self.songs.items():
            if not song.get("isVideo"):
                continue
            movie = self.files[song_id]
            title = movie_signature(movie.name)[0]
            tracks = []
            for kind, candidates in (("captions", captions_by_title.get(title, [])), ("audio", audio_by_title.get(title, []))):
                for candidate in candidates:
                    if candidate.parent != movie.parent or not movie_sidecar_matches(movie.name, candidate.name):
                        continue
                    track_id = identity("track-", candidate.relative_to(self.root).as_posix())
                    self.track_files[track_id] = candidate
                    tracks.append(dict(id=track_id, name=candidate.name, kind=kind, suffix=candidate.suffix[1:].lower(), language=movie_signature(candidate.name)[2]))
            if tracks:
                song["medioPlaybackTracks"] = sorted(tracks, key=lambda track: (track["kind"], track["name"]))
        self.song_list = sorted(self.songs.values(), key=lambda s: (key(s["title"]), key(s["artist"]), s["id"]))
        self.album_list = sorted(self.albums.values(), key=lambda a: (key(a["name"]), key(a["artist"]), a["id"]))
        self.artist_list = sorted(self.artists.values(), key=lambda a: (key(a["name"]), a["id"]))
        for album_id, songs in self.album_songs.items():
            songs.sort(key=lambda s: (s["discNumber"], s["track"], key(s["title"])))
            self.albums[album_id].update(songCount=len(songs), duration=sum(s["duration"] for s in songs))
        for artist_id, albums in self.artist_albums.items():
            albums.sort(key=lambda a: (key(a["name"]), a["id"]))
            self.artists[artist_id]["albumCount"] = len(albums)
        for children in self.directory_children.values():
            children.sort(key=lambda entry: (not entry["isDir"], key(entry["title"]), entry["id"]))

    def add_directory(self, path):
        relative = path.relative_to(self.root).as_posix()
        directory_id = identity("d-", relative)
        if directory_id not in self.directories:
            record = dict(id=directory_id, title=path.name, isDir=True)
            self.directories[directory_id] = record
            self.directory_children[directory_id] = []
            if path != self.root:
                parent_id = self.add_directory(path.parent)
                record["parent"] = parent_id
                self.directory_children[parent_id].append(record)
        return directory_id

    def add(self, path, ffprobe):
        result = subprocess.run([
            ffprobe, "-v", "error", "-show_entries",
            "format=duration:format_tags=title,artist,album,album_artist,albumartist,track,disc,genre,date,year,bpm,TBPM,tempo,isrc,TSRC,mood:stream=codec_type,duration:stream_disposition=attached_pic:stream_tags=title,artist,album",
            "-of", "json", "-protocol_whitelist", "file,pipe", "-i", str(path),
        ], check=True, capture_output=True, timeout=15)
        info = json.loads(result.stdout)
        streams = [s for s in info.get("streams", []) if s.get("codec_type") == "audio"]
        is_video = any(s.get("codec_type") == "video" and not s.get("disposition", {}).get("attached_pic") for s in info.get("streams", [])) and not path.name.lower().endswith(".stem.mp4")
        if not streams and not is_video:
            return
        tags = {k.lower(): str(v) for s in streams for k, v in s.get("tags", {}).items()}
        tags.update({k.lower(): str(v) for k, v in info.get("format", {}).get("tags", {}).items()})
        title = tags.get("title") or (path.stem[:-5] if path.name.lower().endswith(".stem.mp4") else path.stem)
        artist = tags.get("artist") or "Unknown Artist"
        album_artist = tags.get("album_artist") or tags.get("albumartist") or artist
        album = tags.get("album") or (path.parent.name if path.parent != self.root else "Unknown Album")
        artist_id = identity("ar-", key(album_artist))
        album_id = identity("al-", key(album_artist) + "\0" + key(album))
        song_id = identity("s-", path.relative_to(self.root).as_posix())
        raw_duration = info.get("format", {}).get("duration") or (streams[0].get("duration", 0) if streams else 0)
        duration = float(raw_duration)
        duration = max(0, round(duration)) if math.isfinite(duration) else 0
        directory_id = self.add_directory(path.parent)
        song = dict(id=song_id, parent=directory_id, title=title, artist=artist, album=album, path=path.relative_to(self.root).as_posix(),
                    artistId=artist_id, albumId=album_id, coverArt=song_id,
                    duration=duration, track=number(tags.get("track")), discNumber=number(tags.get("disc")),
                    size=path.stat().st_size, contentType=MEDIA_TYPES[path.suffix.lower()] if is_video else AUDIO_TYPES.get(path.suffix.lower(), "audio/mp4"),
                    suffix=path.suffix[1:].lower(), isDir=False, isVideo=is_video,
                    type="video" if is_video else "music", genre=tags.get("genre", ""))
        year = number(tags.get("date") or tags.get("year"))
        if 1 <= year <= 9999:
            song["year"] = year
        try:
            bpm = float(tags.get("bpm") or tags.get("tbpm") or tags.get("tempo") or "0")
            if math.isfinite(bpm) and 20 <= bpm <= 300:
                song["bpm"] = bpm
        except ValueError:
            pass
        isrc = re.sub(r"[-\s]", "", tags.get("isrc") or tags.get("tsrc") or "").upper()
        if re.fullmatch(r"[A-Z]{2}[A-Z0-9]{3}\d{7}", isrc):
            song["isrc"] = [isrc]
        if tags.get("mood"):
            song["moods"] = [tags["mood"][:1000]]
        self.files[song_id] = path
        self.songs[song_id] = song
        self.directory_children[directory_id].append(song)
        if is_video:
            return
        if artist_id not in self.artists:
            self.artists[artist_id] = dict(id=artist_id, name=album_artist, coverArt=song_id)
            self.artist_albums[artist_id] = []
        if album_id not in self.albums:
            record = dict(id=album_id, name=album, artist=album_artist, artistId=artist_id, coverArt=song_id)
            if "year" in song:
                record["year"] = song["year"]
            self.albums[album_id] = record
            self.artist_albums[artist_id].append(record)
            self.album_songs[album_id] = []
        self.album_songs[album_id].append(song)

    def safe_file(self, song_id):
        path = self.files.get(song_id)
        if path is None or path.is_symlink():
            raise FileNotFoundError
        resolved = path.resolve(strict=True)
        if not resolved.is_relative_to(self.root) or not resolved.is_file():
            raise FileNotFoundError
        return resolved

    def safe_track(self, song_id, track_id):
        song = self.songs[song_id]
        if not any(track["id"] == track_id for track in song.get("medioPlaybackTracks", [])):
            raise FileNotFoundError
        path = self.track_files.get(track_id)
        if path is None or path.is_symlink() or not path.is_file() or not path.resolve(strict=True).is_relative_to(self.root):
            raise FileNotFoundError
        return path.resolve(strict=True)

    def lyrics_for(self, song_id):
        song = self.songs[song_id]
        path = self.safe_file(song_id)
        title, artist, album = (lyric_key(song.get(field, "")) for field in ("title", "artist", "album"))
        names = {title, lyric_key(path.stem), lyric_key(song["artist"] + " - " + song["title"]),
                 lyric_key(song["title"] + " - " + song["artist"])}
        ranked = []
        for lyric in self.lyric_files:
            tagged = lyric["title"] == title and bool(title)
            named = lyric["filename"] in names
            sidecar = lyric["path"].parent == path.parent and (lyric["filename"] == lyric_key(path.stem)
                or (song.get("isVideo") and movie_sidecar_matches(path.name, lyric["path"].name)))
            if not (tagged or named or sidecar):
                continue
            if lyric["artist"] and artist and lyric["artist"] != artist:
                continue
            if lyric["album"] and album and lyric["album"] != album:
                continue
            score = 100 * sidecar + 20 * tagged + 10 * (lyric["artist"] == artist and bool(artist)) + 5 * (lyric["album"] == album and bool(album))
            # Prefer synchronized files when identity quality is otherwise equal.
            score += lyric["path"].suffix.lower() == ".lrc"
            ranked.append((score, lyric["path"]))
        if not ranked:
            return None
        ranked.sort(key=lambda item: (-item[0], str(item[1])))
        if len(ranked) > 1 and ranked[0][0] == ranked[1][0]:
            return None
        try:
            return read_lyric(ranked[0][1], self.root) or None
        except (OSError, ValueError):
            return None

    def lookup(self, endpoint, params):
        item_id = params.get("id", "")
        if endpoint == "ping":
            return {}
        if endpoint == "getOpenSubsonicExtensions":
            return {"openSubsonicExtensions": [{"name": "songLyrics", "versions": [1]}]}
        if endpoint == "getLyricsBySongId":
            if item_id not in self.songs:
                raise FileNotFoundError
            text = self.lyrics_for(item_id)
            entries = []
            if text:
                entries.append({**structured_lyric(text), "displayTitle": self.songs[item_id]["title"],
                                "displayArtist": self.songs[item_id]["artist"], "lang": "und"})
            return {"lyricsList": {"structuredLyrics": entries}}
        if endpoint == "getLyrics":
            title, artist = lyric_key(params.get("title", "")), lyric_key(params.get("artist", ""))
            songs = [song for song in self.song_list if lyric_key(song["title"]) == title
                     and (not artist or lyric_key(song["artist"]) == artist)]
            text = self.lyrics_for(songs[0]["id"]) if len(songs) == 1 else None
            return {"lyrics": {"value": text or ""}}
        if endpoint == "getMusicFolders":
            return {"musicFolders": {"musicFolder": [{"id": 1, "name": self.root.name}]}}
        if endpoint == "getIndexes":
            if params.get("musicFolderId", "1") != "1":
                raise FileNotFoundError
            children = self.directory_children[self.root_directory_id]
            folders = [dict(id=child["id"], name=child["title"]) for child in children if child["isDir"]]
            return {"indexes": {"lastModified": 0, "ignoredArticles": "",
                                "index": [{"name": "Folders", "artist": folders}] if folders else [],
                                "child": [child for child in children if not child["isDir"]]}}
        if endpoint == "getMusicDirectory" and item_id in self.directories:
            return {"directory": {**self.directories[item_id], "name": self.directories[item_id]["title"],
                                  "child": self.directory_children[item_id]}}
        if endpoint == "getAlbumList2":
            return {"albumList2": {"album": page(self.album_list, params, "size", "offset", 10)}}
        if endpoint == "getRandomSongs":
            import random
            count = min(500, max(0, int(params.get("size", 10))))
            pool = [song for song in self.song_list if not song.get("isVideo")]
            return {"randomSongs": {"song": random.sample(pool, min(count, len(pool)))}}
        if endpoint == "search3":
            query = key(params.get("query", "")).strip().strip('"')
            terms = query.split()
            result = {}
            for kind, records in [("song", self.song_list), ("album", self.album_list), ("artist", self.artist_list)]:
                matches = (r for r in records if all(t in key(" ".join(str(r.get(f, "")) for f in ("title", "name", "artist", "album"))) for t in terms))
                result[kind] = page(matches, params, kind + "Count", kind + "Offset", 20)
            return {"searchResult3": result}
        if endpoint == "getAlbum" and item_id in self.albums:
            return {"album": {**self.albums[item_id], "song": self.album_songs[item_id]}}
        if endpoint == "getArtist" and item_id in self.artists:
            return {"artist": {**self.artists[item_id], "album": self.artist_albums[item_id]}}
        if endpoint == "getSong" and item_id in self.songs:
            return {"song": self.songs[item_id]}
        if endpoint in {"getAlbum", "getArtist", "getSong", "getMusicDirectory"}:
            raise FileNotFoundError
        raise NotImplementedError


def page(records, params, count_key, offset_key, default_count):
    import itertools
    count = min(500, max(0, int(params.get(count_key, default_count))))
    offset = max(0, int(params.get(offset_key, 0)))
    return list(itertools.islice(records, offset, offset + count))


def byte_range(header, size):
    """Return inclusive endpoints; reject malformed and unsatisfiable ranges."""
    if not header:
        return 0, size - 1
    match = re.fullmatch(r"bytes=(\d*)-(\d*)", header.strip())
    if not match or not any(match.groups()) or size == 0:
        raise ValueError
    first, last = match.groups()
    if first:
        start, end = int(first), min(int(last), size - 1) if last else size - 1
    else:
        length = int(last)
        if length == 0:
            raise ValueError
        start, end = max(0, size - length), size - 1
    if start >= size or end < start:
        raise ValueError
    return start, end


class MusicServer(ThreadingHTTPServer):
    daemon_threads = True
    allow_reuse_address = True

    def __init__(self, address, catalog, ffmpeg, cache_dir, api_key=None):
        self.catalog, self.ffmpeg, self.cache_dir = catalog, ffmpeg, Path(cache_dir)
        self.api_key = api_key
        self.cover_lock = threading.Lock()
        self.cover_misses = set()
        super().__init__(address, Handler)

    def cover(self, song_id, pixels=1024):
        source = self.catalog.safe_file(song_id)
        pixels = next((n for n in (160, 320, 640, 1024, 1536) if n >= pixels), 1536)
        destination = self.cache_dir / (song_id + f"-{pixels}.jpg")
        with self.cover_lock:
            if song_id in self.cover_misses:
                raise FileNotFoundError
            if not destination.is_file():
                result = subprocess.run([
                    self.ffmpeg, "-nostdin", "-v", "error", "-protocol_whitelist", "file,pipe", "-i", str(source),
                    "-map", "0:v:0", "-frames:v", "1", "-vf", f"scale='min({pixels},iw)':'min({pixels},ih)':force_original_aspect_ratio=decrease",
                    "-q:v", "2", "-y", str(destination),
                ], capture_output=True, timeout=15)
                if result.returncode or not destination.is_file():
                    destination.unlink(missing_ok=True)
                    # Common folder artwork fallback; never expose a symlink target.
                    for name in ("cover.jpg", "folder.jpg", "front.jpg", "cover.png", "folder.png"):
                        candidate = source.parent / name
                        if (not candidate.is_symlink() and candidate.is_file()
                                and candidate.resolve().is_relative_to(self.catalog.root)
                                and candidate.stat().st_size <= 2 * 1024 * 1024):
                            return candidate
                    self.cover_misses.add(song_id)
                    raise FileNotFoundError
        return destination


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    server_version = "MedioLocal/1.0"
    sys_version = ""

    def setup(self):
        super().setup()
        self.connection.settimeout(120)

    def log_message(self, fmt, *args):
        # Do not print query parameters, song paths or credentials.
        pass

    def do_HEAD(self):
        self.do_GET()

    def do_GET(self):
        try:
            url = urlsplit(self.path)
            if len(self.path) > 8192:
                self.send_error(414)
                return
            if url.path == "/":
                catalog = self.server.catalog
                text = ("Medio Music sharing is running.\n\n"
                        + ("In Medio: choose API Key authentication and use the key shown in the hosting Terminal.\n"
                           if self.server.api_key else "In Medio: choose No Login. Enable Allow Unencrypted HTTP only for an http:// address.\n")
                        + "Use the public HTTPS URL shown by cloudflared when connecting over the internet.\n"
                        "Stop with Control-C or close the hosting Terminal.\n")
                self.send_bytes(text.encode(), "text/plain; charset=utf-8")
                return
            match = re.fullmatch(r"/rest/([A-Za-z0-9]+)(?:\.view)?", url.path)
            if not match:
                self.send_error(404)
                return
            endpoint = match[1]
            params = {k: v[0] for k, v in parse_qs(url.query, keep_blank_values=True, max_num_fields=40).items()}
            if self.server.api_key and not secrets.compare_digest(params.get("apiKey", "").encode(), self.server.api_key.encode()):
                self.send_json({"error": {"code": 40, "message": "Choose API Key authentication and enter the key shown in the hosting Terminal."}}, failed=True)
                return
            if endpoint in {"stream", "download"}:
                song_id = params.get("id", "")
                self.send_file(self.server.catalog.safe_file(song_id), self.server.catalog.songs[song_id]["contentType"])
            elif endpoint == "getPlaybackTrack":
                path = self.server.catalog.safe_track(params.get("id", ""), params.get("trackId", ""))
                self.send_file(path, TRACK_AUDIO_TYPES.get(path.suffix.lower()) or mimetypes.guess_type(path.name)[0] or "text/plain")
            elif endpoint == "getCoverArt":
                path = self.server.cover(params.get("id", ""), max(1, int(params.get("size", "1024"))))
                self.send_file(path, mimetypes.guess_type(path.name)[0] or "image/jpeg")
            else:
                self.send_json(self.server.catalog.lookup(endpoint, params))
        except (BrokenPipeError, ConnectionResetError, TimeoutError):
            pass
        except (FileNotFoundError, KeyError):
            self.send_json({"error": {"code": 70, "message": "Item not found."}}, failed=True)
        except NotImplementedError:
            self.send_json({"error": {"code": 20, "message": "This test server does not support that operation."}}, failed=True)
        except (ValueError, OverflowError):
            self.send_json({"error": {"code": 10, "message": "Invalid request parameter."}}, failed=True)
        except (OSError, subprocess.SubprocessError):
            self.send_error(503, "File is unavailable")

    def send_json(self, payload, failed=False):
        result = {"status": "failed" if failed else "ok", "version": "1.16.1",
                  "type": "MedioLocal", "serverVersion": "1.0", **payload}
        self.send_bytes(json.dumps({"subsonic-response": result}, ensure_ascii=False).encode(), "application/json; charset=utf-8")

    def send_bytes(self, data, content_type):
        self.send_response(200)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(data)

    def send_file(self, path, content_type):
        with path.open("rb") as source:
            size = os.fstat(source.fileno()).st_size
            try:
                start, end = byte_range(self.headers.get("Range"), size)
            except ValueError:
                self.send_response(416)
                self.send_header("Content-Range", f"bytes */{size}")
                self.send_header("Content-Length", "0")
                self.end_headers()
                return
            partial = self.headers.get("Range") is not None
            self.send_response(206 if partial else 200)
            self.send_header("Content-Type", content_type)
            self.send_header("Accept-Ranges", "bytes")
            self.send_header("Cache-Control", "private, no-store, no-transform")
            self.send_header("Content-Length", str(max(0, end - start + 1)))
            if partial:
                self.send_header("Content-Range", f"bytes {start}-{end}/{size}")
            self.end_headers()
            if self.command == "HEAD":
                return
            source.seek(start)
            remaining = end - start + 1
            while remaining > 0:
                chunk = source.read(min(256 * 1024, remaining))
                if not chunk:
                    break
                self.wfile.write(chunk)
                remaining -= len(chunk)


def lan_address():
    if sys.platform == "darwin":
        # Prefer the Mac's Wi-Fi address over a VPN's default route.
        try:
            ports = subprocess.check_output(["/usr/sbin/networksetup", "-listallhardwareports"], text=True, timeout=5)
            match = re.search(r"Hardware Port: (?:Wi-Fi|AirPort)\nDevice: (\S+)", ports)
            if match:
                ip = subprocess.check_output(["/usr/sbin/ipconfig", "getifaddr", match[1]], text=True, timeout=5).strip()
                if ip:
                    return ip
        except (OSError, subprocess.SubprocessError):
            pass
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as sock:
        try:
            sock.connect(("192.0.2.1", 9))  # Select an interface; UDP connect sends no data.
            return sock.getsockname()[0]
        except OSError:
            return "127.0.0.1"


def tunnel_origin(server):
    host = server.server_address[0]
    if host == "0.0.0.0":
        host = "127.0.0.1"
    return f"http://{host}:{server.server_port}"


def cloudflared_command(binary, origin, protocol):
    # An existing named-tunnel config must not silently override this quick tunnel.
    return [binary, "tunnel", "--config", os.devnull, "--no-autoupdate",
            "--protocol", protocol, "--url", origin]


def run_cloudflared(server, binary, protocol, api_key):
    """One foreground lifetime owns both origin and tunnel, including early failures."""
    origin = tunnel_origin(server)
    thread = threading.Thread(target=server.serve_forever, kwargs={"poll_interval": 0.1}, daemon=True)
    thread.start()
    process = None
    try:
        print(f"Starting Cloudflare Tunnel → {origin}\nWaiting for a public HTTPS connection…", flush=True)
        environment = {name: value for name, value in os.environ.items() if name != "MEDIO_SERVER_API_KEY"}
        process = subprocess.Popen(cloudflared_command(binary, origin, protocol), stdout=subprocess.PIPE,
                                   stderr=subprocess.STDOUT, text=True, bufsize=1, env=environment)
        public_url, registered, announced = None, False, False
        for line in process.stdout:
            match = re.search(r"https://[a-z0-9-]+\.trycloudflare\.com\b", line)
            if match:
                public_url = match[0]
            if "Registered tunnel connection" in line:
                registered = True
            if public_url and registered and not announced:
                announced = True
                print(f"\nPASTE INTO MEDIO:  {public_url}\nAuthentication: API Key\nAPI KEY: {api_key}\n"
                      "Allow Unencrypted HTTP: Off (the public address is HTTPS)\n"
                      "Keep this Terminal open. Control-C stops the server and tunnel.\n"
                      "A new quick-tunnel session gets a new public URL.\n", flush=True)
            if re.search(r"\b(?:ERR|WRN)\b", line):
                # cloudflared can log request URLs; never echo authentication query values.
                safe = re.sub(r"(?i)(apiKey|token|password|p|t)=[^&\s\"]+", r"\1=[redacted]", line)
                print(safe.replace(api_key, "[redacted]").rstrip(), flush=True)
        code = process.wait()
        if code:
            raise RuntimeError(f"cloudflared exited with code {code}. Check the tunnel messages above.")
    finally:
        if process is not None:
            if process.poll() is None:
                process.terminate()
                try:
                    process.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    process.kill()
                    process.wait(timeout=5)
            process.stdout.close()
        server.shutdown()
        thread.join(timeout=5)


def persistent_api_key(state_dir):
    """Keep the hosting identity across foreground sessions; never store it in the repo."""
    state_dir.mkdir(parents=True, exist_ok=True, mode=0o700)
    path = state_dir / "api-key"
    try:
        descriptor = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    except FileExistsError:
        descriptor = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
        with os.fdopen(descriptor, "rb") as source:
            attributes = os.fstat(source.fileno())
            if not stat.S_ISREG(attributes.st_mode) or attributes.st_uid != os.getuid() or attributes.st_nlink != 1:
                raise RuntimeError("The saved hosting API key must be a private regular file.")
            os.fchmod(source.fileno(), 0o600)
            raw = source.read(1024).strip()
        if not raw or len(raw) > 512 or not raw.isascii() or any(character in raw for character in b" \t\r\n"):
            raise RuntimeError("The saved hosting API key is invalid.")
        return raw.decode("ascii")
    value = secrets.token_urlsafe(32)
    with os.fdopen(descriptor, "w") as output:
        output.write(value + "\n")
    return value


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("folder", nargs="?", type=Path, default=Path.home() / "Documents/Music")
    parser.add_argument("--port", type=int, default=4533)
    parser.add_argument("--bind", help="Override automatic Wi-Fi IP detection")
    parser.add_argument("--cloudflared", action="store_true", help="Host through a temporary public Cloudflare HTTPS tunnel")
    parser.add_argument("--allow-anonymous", action="store_true", help="Share the selected library without a login on a trusted local network")
    parser.add_argument("--tunnel-protocol", choices=("http2", "quic", "auto"), default="http2", help="Cloudflare transport (default: http2, works without outbound UDP)")
    args = parser.parse_args()
    if not args.folder.is_dir():
        parser.error("Music folder not found. Pass the folder to share as the first argument.")
    if not 0 <= args.port <= 65535:
        parser.error("Port must be between 0 and 65535.")
    if args.cloudflared and (args.allow_anonymous or args.bind not in (None, "127.0.0.1")):
        parser.error("A public tunnel requires authentication and an origin bound to 127.0.0.1.")
    ffprobe, ffmpeg = shutil.which("ffprobe"), shutil.which("ffmpeg")
    if not ffprobe or not ffmpeg:
        parser.error("ffprobe and ffmpeg are required. On this Mac: brew install ffmpeg")
    cloudflared = shutil.which("cloudflared") if args.cloudflared else None
    if args.cloudflared and not cloudflared:
        parser.error("cloudflared is required for internet hosting. On this Mac: brew install cloudflared")
    host = args.bind or ("127.0.0.1" if args.cloudflared else lan_address())
    try:
        state_dir = Path(os.environ.get("MEDIO_SERVER_STATE_DIR", Path.home() / ".local/share/medio-local-server"))
        api_key = os.environ.get("MEDIO_SERVER_API_KEY")
        if not api_key and not args.allow_anonymous:
            api_key = persistent_api_key(state_dir) if args.cloudflared else secrets.token_urlsafe(32)
    except (OSError, RuntimeError) as error:
        parser.exit(1, f"Could not load the hosting API key ({type(error).__name__}).\n")
    print("Reading music tags (your files are never changed)…", flush=True)
    try:
        catalog = Catalog(args.folder, ffprobe)
        with tempfile.TemporaryDirectory(prefix="medio-music-art-") as cache:
            try:
                server = MusicServer((host, args.port), catalog, ffmpeg, cache, api_key=api_key)
            except OSError as error:
                parser.error(f"Could not listen on {host}:{args.port}: {error}. Try --port 4534.")
            with server:
                url = f"http://{host}:{server.server_port}"
                print(f"\nSharing {len(catalog.songs)} songs · {len(catalog.albums)} albums · {len(catalog.artists)} artists\n", flush=True)
                if not args.cloudflared:
                    print(f"PASTE INTO MEDIO:  {url}\n", flush=True)
                    if api_key:
                        print(f"Authentication: API Key\nAPI KEY: {api_key}\n"
                              "Allow Unencrypted HTTP: On (use only on a trusted local network).\n", flush=True)
                else:
                    print(f"LOCAL ORIGIN: {tunnel_origin(server)}\n", flush=True)
                if not args.cloudflared and not api_key:
                    print("Settings → Library & Lyrics → Device Library & External Servers → Add Server\n"
                      "Authentication: No Login\nAllow Unencrypted HTTP: On\n"
                      "Enable Internet Access in Medio if prompted.\n\n"
                      "Keep your Mac and iPhone on the same Wi-Fi.\n"
                      "Sharing is read-only and available to devices on that network.\n", flush=True)
                if host == "127.0.0.1" and not args.cloudflared and not args.bind:
                    print("No LAN address found. Connect this Mac to Wi-Fi, then restart.", flush=True)

                def stop(_signal, _frame):
                    raise KeyboardInterrupt

                for sig in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
                    signal.signal(sig, stop)
                try:
                    if args.cloudflared:
                        run_cloudflared(server, cloudflared, args.tunnel_protocol, api_key)
                    else:
                        print("Control-C or closing this Terminal stops sharing. Restart to pick up added files.", flush=True)
                        server.serve_forever(poll_interval=0.25)
                except KeyboardInterrupt:
                    pass
                print("\nSharing stopped. Nothing is running in the background.", flush=True)
    except KeyboardInterrupt:
        print("\nSharing stopped.", flush=True)
    except (OSError, RuntimeError) as error:
        parser.exit(1, f"Hosting stopped: {error}\n")


if __name__ == "__main__":
    main()
