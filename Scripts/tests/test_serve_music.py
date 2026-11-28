"""Local HTTP integration checks. Run: python3 -m unittest discover -s scripts/tests"""

import importlib.util
import json
import os
from pathlib import Path
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import threading
import unittest
import urllib.error
import urllib.parse
import urllib.request
import wave


SCRIPT = Path(__file__).resolve().parents[1] / "serve_music.py"
spec = importlib.util.spec_from_file_location("serve_music", SCRIPT)
music = importlib.util.module_from_spec(spec)
spec.loader.exec_module(music)
HTTP = urllib.request.build_opener(urllib.request.ProxyHandler({}))


class MovieSidecarNameTests(unittest.TestCase):
    def test_title_year_and_language_disambiguate_tracks(self):
        movie = "party.monster.2003.internal.web.h264-elevate.mkv"
        for candidate in ["Party Monster (2003).en.srt", "Party.Monster.2003.srt", "party.monster.2003.internal.web.h264-elevate.eng.srt", "Party Monster lyrics.en.srt"]:
            self.assertTrue(music.movie_sidecar_matches(movie, candidate), candidate)
        for candidate in ["Party Monster (1995).en.srt", "Party Monster 2.en.srt", "Monster (2003).srt"]:
            self.assertFalse(music.movie_sidecar_matches(movie, candidate), candidate)
        self.assertEqual(music.movie_signature("1917 (2019).eng.srt"), ("1917", 2019, "en"))
        self.assertTrue(music.movie_sidecar_matches("It (2017).mkv", "It (2017).en.srt"))
        self.assertTrue(music.movie_sidecar_matches("Let It.mkv", "Let It.en.srt"))
        self.assertTrue(music.movie_sidecar_matches("Let It.mkv", "Let It.srt"))


class HostingIdentityTests(unittest.TestCase):
    def test_key_survives_restart_and_is_private(self):
        with tempfile.TemporaryDirectory() as directory:
            state = Path(directory) / "state"
            first = music.persistent_api_key(state)
            self.assertGreaterEqual(len(first), 32)
            self.assertEqual(music.persistent_api_key(state), first)
            self.assertEqual((state / "api-key").stat().st_mode & 0o777, 0o600)

    def test_invalid_saved_key_is_not_silently_replaced(self):
        with tempfile.TemporaryDirectory() as directory:
            state = Path(directory)
            (state / "api-key").write_text("")
            with self.assertRaises(RuntimeError):
                music.persistent_api_key(state)
            self.assertEqual((state / "api-key").read_text(), "")


@unittest.skipUnless(shutil.which("ffprobe") and shutil.which("ffmpeg"), "Requires ffmpeg")
class MusicServerTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.temp = tempfile.TemporaryDirectory()
        cls.root = Path(cls.temp.name) / "Music"
        album = cls.root / "An Album"
        album.mkdir(parents=True)
        for title in ("First Song", "Second Song"):
            with wave.open(str(album / (title + ".wav")), "wb") as audio:
                audio.setparams((1, 2, 8000, 0, "NONE", "not compressed"))
                audio.writeframes(b"\0\0" * 8000)
        cls.outside = Path(cls.temp.name) / "private.wav"
        shutil.copyfile(album / "First Song.wav", cls.outside)
        (album / "outside.wav").symlink_to(cls.outside)
        (album / "notes.txt").write_text("This is not music.")
        lyrics = cls.root / "Lyrics"
        lyrics.mkdir()
        (lyrics / "first-song.lrc").write_text("[ti:First Song]\n[ar:Unknown Artist]\n[offset:100]\n[00:01.200]First line\n[00:02.345]Second line", encoding="utf-8")
        (album / "Second Song.lrc").write_text("Second song lyrics\nAnother line", encoding="utf-8")
        (lyrics / "unsafe.lrc").symlink_to(cls.outside)
        (album / "Disc Two").mkdir()
        (album / ".Hidden Folder").mkdir()
        (cls.root / "Linked Folder").symlink_to(album, target_is_directory=True)
        cls.catalog = music.Catalog(cls.root, shutil.which("ffprobe"))
        cls.server = music.MusicServer(("127.0.0.1", 0), cls.catalog, shutil.which("ffmpeg"), cls.temp.name)
        cls.thread = threading.Thread(target=cls.server.serve_forever, daemon=True)
        cls.thread.start()
        cls.base = f"http://127.0.0.1:{cls.server.server_port}"
        cls.song = cls.catalog.song_list[0]

    @classmethod
    def tearDownClass(cls):
        cls.server.shutdown()
        cls.server.server_close()
        cls.thread.join()
        cls.temp.cleanup()

    def request(self, endpoint, params=None, headers=None, method="GET"):
        query = urllib.parse.urlencode(params or {})
        req = urllib.request.Request(self.base + "/rest/" + endpoint + ".view?" + query, headers=headers or {}, method=method)
        return HTTP.open(req, timeout=3)

    def api(self, endpoint, params=None):
        with self.request(endpoint, params) as response:
            return json.load(response)["subsonic-response"]

    def test_mkv_movies_are_browsable_without_polluting_music_albums(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            movie = root / "Movie.mkv"
            subprocess.run([shutil.which("ffmpeg"), "-v", "error", "-f", "lavfi", "-i", "color=size=32x32:rate=1", "-t", "1", "-c:v", "libx264", str(movie)], check=True)
            catalog = music.Catalog(root, shutil.which("ffprobe"))
            self.assertEqual(len(catalog.songs), 1)
            record = next(iter(catalog.songs.values()))
            self.assertTrue(record["isVideo"])
            self.assertEqual(record["contentType"], "video/x-matroska")
            self.assertEqual(record["path"], "Movie.mkv")
            self.assertEqual(catalog.albums, {})
            self.assertEqual(catalog.safe_file(record["id"]), movie.resolve())

    def test_movie_sidecars_match_language_and_release_names_and_stream_without_copy(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            movie = root / "party.monster.2003.internal.web.h264-elevate.mkv"
            subprocess.run([shutil.which("ffmpeg"), "-v", "error", "-f", "lavfi", "-i", "color=size=32x32:rate=1", "-t", "1", "-c:v", "libx264", str(movie)], check=True)
            names = ["party.monster.2003.internal.web.h264-elevate.en.srt", "party.monster.2003.internal.web.h264-elevate.eng.srt", "Party Monster (2003).en.srt", "Party.Monster.2003.srt"]
            for name in names:
                (root / name).write_text("1\n00:00:01,000 --> 00:00:03,000\nMovie dialogue\n")
            (root / "Party Monster (1995).en.srt").write_text("Wrong remake")
            shutil.copyfile(self.outside, root / "Party Monster (2003).cs.wav")
            catalog = music.Catalog(root, shutil.which("ffprobe"))
            record = next(song for song in catalog.songs.values() if song.get("isVideo"))
            tracks = record["medioPlaybackTracks"]
            self.assertEqual(len(tracks), 5)
            self.assertEqual(sum(track["kind"] == "audio" for track in tracks), 1)
            self.assertTrue(all("1995" not in track["name"] for track in tracks))
            self.assertEqual({track["language"] for track in tracks}, {"en", "cs", None})
            for track in tracks:
                self.assertEqual(catalog.safe_track(record["id"], track["id"]), (root / track["name"]).resolve())
            remote = music.MusicServer(("127.0.0.1", 0), catalog, shutil.which("ffmpeg"), directory, api_key="track-secret")
            worker = threading.Thread(target=remote.serve_forever, daemon=True)
            worker.start()
            try:
                audio = next(track for track in tracks if track["kind"] == "audio")
                query = urllib.parse.urlencode({"id": record["id"], "trackId": audio["id"], "apiKey": "track-secret"})
                url = f"http://127.0.0.1:{remote.server_port}/rest/getPlaybackTrack.view?{query}"
                with HTTP.open(urllib.request.Request(url, headers={"Range": "bytes=0-31"}), timeout=3) as response:
                    self.assertEqual(response.status, 206)
                    self.assertEqual(response.read(), self.outside.read_bytes()[:32])
                with HTTP.open(url.replace("track-secret", "wrong"), timeout=3) as response:
                    self.assertEqual(json.load(response)["subsonic-response"]["error"]["code"], 40)
            finally:
                remote.shutdown(); remote.server_close(); worker.join()
            with self.assertRaises(FileNotFoundError):
                catalog.safe_track(record["id"], "../private.wav")
            (root / names[0]).unlink()
            (root / names[0]).symlink_to(self.outside)
            selected = next(track for track in tracks if track["name"] == names[0])
            with self.assertRaises(FileNotFoundError):
                catalog.safe_track(record["id"], selected["id"])

    def test_catalog_ignores_non_audio_and_symlinks(self):
        self.assertEqual(len(self.catalog.songs), 2)
        self.assertEqual(len(self.catalog.albums), 1)
        self.assertEqual(self.song["duration"], 1)
        self.assertEqual(self.api("ping")["status"], "ok")

    def test_radio_random_pool_is_bounded_unique_and_uses_catalog_ids(self):
        pool = self.catalog.lookup("getRandomSongs", {"size": "5000"})["randomSongs"]["song"]
        ids = [song["id"] for song in pool]
        self.assertEqual(len(ids), len(set(ids)))
        self.assertEqual(set(ids), set(self.catalog.songs))
        self.assertEqual(self.catalog.lookup("getRandomSongs", {"size": "0"})["randomSongs"]["song"], [])

    def test_browse_search_and_pagination(self):
        albums = self.api("getAlbumList2", {"size": 101})["albumList2"]["album"]
        album = self.api("getAlbum", {"id": albums[0]["id"]})["album"]
        self.assertEqual(album["songCount"], 2)
        self.assertEqual(len(album["song"]), 2)
        artist = self.api("getArtist", {"id": albums[0]["artistId"]})["artist"]
        self.assertEqual(artist["album"][0]["id"], album["id"])
        songs = self.api("search3", {"query": "second", "artistCount": 0, "albumCount": 0})["searchResult3"]
        self.assertEqual([s["title"] for s in songs["song"]], ["Second Song"])
        self.assertEqual(songs["artist"], [])
        songs = self.api("search3", {"query": "", "songOffset": 1, "songCount": 1})["searchResult3"]["song"]
        self.assertEqual([s["title"] for s in songs], ["Second Song"])

    def test_directory_browsing_preserves_real_folder_hierarchy_and_song_ids(self):
        folders = self.api("getMusicFolders")["musicFolders"]["musicFolder"]
        self.assertEqual(folders, [{"id": 1, "name": "Music"}])
        indexes = self.api("getIndexes", {"musicFolderId": 1})["indexes"]
        directories = indexes["index"][0]["artist"]
        self.assertEqual([entry["name"] for entry in directories], ["An Album", "Lyrics"])
        self.assertEqual(indexes["child"], [])
        directory = self.api("getMusicDirectory", {"id": directories[0]["id"]})["directory"]
        self.assertEqual(directory["name"], "An Album")
        self.assertEqual([entry["title"] for entry in directory["child"]], ["Disc Two", "First Song", "Second Song"])
        nested = directory["child"][0]
        self.assertTrue(nested["isDir"])
        self.assertEqual(self.api("getMusicDirectory", {"id": nested["id"]})["directory"]["child"], [])
        tracks = [entry for entry in directory["child"] if not entry["isDir"]]
        self.assertEqual([entry["id"] for entry in tracks], [song["id"] for song in self.catalog.song_list])
        self.assertTrue(all(entry["parent"] == directory["id"] for entry in tracks))
        with self.request("stream", {"id": tracks[0]["id"]}) as response:
            self.assertEqual(response.read(), self.catalog.safe_file(tracks[0]["id"]).read_bytes())

    def test_lyrics_folder_and_sidecar_are_available_by_song_identity(self):
        first = self.catalog.song_list[0]
        response = self.api("getLyricsBySongId", {"id": first["id"]})["lyricsList"]["structuredLyrics"]
        self.assertEqual(len(response), 1)
        self.assertTrue(response[0]["synced"])
        self.assertEqual(response[0]["offset"], 100)
        self.assertEqual(response[0]["line"], [{"start": 1200, "value": "First line"}, {"start": 2345, "value": "Second line"}])
        second = self.catalog.song_list[1]
        response = self.api("getLyricsBySongId", {"id": second["id"]})["lyricsList"]["structuredLyrics"]
        self.assertFalse(response[0]["synced"])
        self.assertEqual(response[0]["line"][0]["value"], "Second song lyrics")
        legacy = self.api("getLyrics", {"title": first["title"], "artist": first["artist"]})["lyrics"]["value"]
        self.assertIn("[00:01.200]First line", legacy)
        self.assertEqual(self.api("getLyrics", {"title": "missing"})["lyrics"]["value"], "")
        self.assertEqual(self.api("getLyricsBySongId", {"id": "../private.wav"})["error"]["code"], 70)

    def test_lyrics_symlink_replacement_and_ambiguous_matches_are_ignored(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            shutil.copyfile(self.outside, root / "song.wav")
            lyrics = root / "Lyrics"
            lyrics.mkdir()
            lyric = lyrics / "song.lrc"
            lyric.write_text("[00:01.00]Private replacement")
            catalog = music.Catalog(root, shutil.which("ffprobe"))
            song_id = catalog.song_list[0]["id"]
            self.assertIsNotNone(catalog.lyrics_for(song_id))
            lyric.unlink()
            lyric.symlink_to(self.outside)
            self.assertIsNone(catalog.lyrics_for(song_id))
            lyric.unlink()
            lyric.write_text("[00:01.00]First")
            other = root / "Other Lyrics"
            other.mkdir()
            (other / "song.lrc").write_text("[00:01.00]Second")
            catalog = music.Catalog(root, shutil.which("ffprobe"))
            self.assertIsNone(catalog.lyrics_for(song_id), "Identical title-only matches must not attach arbitrary lyrics")

    def test_oversized_lyrics_and_non_regular_files_are_not_read(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            path = root / "song.lrc"
            path.write_bytes(b"x" * (music.MAX_LYRIC_BYTES + 1))
            with self.assertRaises(ValueError):
                music.read_lyric(path, root)
            with self.assertRaises(FileNotFoundError):
                music.read_lyric(root, root)

    def test_directory_browsing_rejects_unknown_and_filesystem_ids(self):
        for value in ("../private.wav", str(self.root), "unknown"):
            self.assertEqual(self.api("getMusicDirectory", {"id": value})["error"]["code"], 70)
        self.assertEqual(self.api("getIndexes", {"musicFolderId": "2"})["error"]["code"], 70)

    def test_stream_and_byte_seeking(self):
        expected = self.catalog.safe_file(self.song["id"]).read_bytes()
        with self.request("stream", {"id": self.song["id"]}) as response:
            self.assertEqual(response.read(), expected)
            self.assertEqual(response.headers["Accept-Ranges"], "bytes")
        for header, data in [("bytes=0-1", expected[:2]), ("bytes=44-99", expected[44:100]),
                             ("bytes=-20", expected[-20:]), ("bytes=100-", expected[100:])]:
            with self.subTest(header=header), self.request("stream", {"id": self.song["id"]}, {"Range": header}) as response:
                self.assertEqual(response.status, 206)
                self.assertEqual(response.read(), data)
        with self.request("stream", {"id": self.song["id"]}, method="HEAD") as response:
            self.assertEqual(int(response.headers["Content-Length"]), len(expected))
            self.assertEqual(response.read(), b"")

    def test_invalid_ranges_are_rejected(self):
        for value in ("bytes=999999-", "bytes=10-4", "bytes=-0", "bytes=0-1,3-4", "wrong"):
            with self.subTest(value=value), self.assertRaises(urllib.error.HTTPError) as error:
                self.request("stream", {"id": self.song["id"]}, {"Range": value})
            self.assertEqual(error.exception.code, 416)
            error.exception.close()

    def test_paths_and_missing_items_are_not_exposed(self):
        for value in ("../private.wav", str(self.outside), "unknown"):
            response = self.api("getSong", {"id": value})
            self.assertEqual(response["error"]["code"], 70)
            response = self.api("stream", {"id": value})
            self.assertEqual(response["error"]["code"], 70)
        with self.assertRaises(urllib.error.HTTPError) as error:
            HTTP.open(self.base + "/../private.wav", timeout=3)
        self.assertEqual(error.exception.code, 404)
        error.exception.close()

    def test_replaced_file_cannot_escape_shared_folder(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            path = root / "song.wav"
            shutil.copyfile(self.outside, path)
            catalog = music.Catalog(root, shutil.which("ffprobe"))
            song_id = catalog.song_list[0]["id"]
            path.unlink()
            path.symlink_to(self.outside)
            with self.assertRaises(FileNotFoundError):
                catalog.safe_file(song_id)

    def test_missing_artwork_returns_protocol_error(self):
        result = self.api("getCoverArt", {"id": self.song["id"]})
        self.assertEqual(result["error"]["code"], 70)

    def test_public_origin_requires_api_key_for_catalog_lyrics_and_audio(self):
        server = music.MusicServer(("127.0.0.1", 0), self.catalog, shutil.which("ffmpeg"), self.temp.name, api_key="fixture-private-key")
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        base = music.tunnel_origin(server)
        try:
            for endpoint in ("ping", "search3", "stream", "download", "getCoverArt", "getLyricsBySongId"):
                for key in ("", "wrong"):
                    query = urllib.parse.urlencode({"id": self.song["id"], "apiKey": key})
                    with HTTP.open(base + "/rest/" + endpoint + ".view?" + query, timeout=3) as response:
                        self.assertEqual(json.load(response)["subsonic-response"]["error"]["code"], 40)
            query = urllib.parse.urlencode({"id": self.song["id"], "apiKey": "fixture-private-key"})
            request = urllib.request.Request(base + "/rest/stream.view?" + query, headers={"Range": "bytes=0-31"})
            with HTTP.open(request, timeout=3) as response:
                self.assertEqual(response.status, 206)
                self.assertEqual(len(response.read()), 32)
                self.assertIn("no-store", response.headers["Cache-Control"])
        finally:
            server.shutdown(); server.server_close(); thread.join()

    def test_cloudflare_command_uses_the_actual_origin_and_ignores_other_tunnel_configs(self):
        with music.MusicServer(("0.0.0.0", 0), self.catalog, shutil.which("ffmpeg"), self.temp.name) as server:
            origin = music.tunnel_origin(server)
            self.assertEqual(origin, f"http://127.0.0.1:{server.server_port}")
            command = music.cloudflared_command("cloudflared", origin, "http2")
            self.assertEqual(command[command.index("--url") + 1], origin)
            self.assertEqual(command[command.index("--protocol") + 1], "http2")
            self.assertEqual(command[command.index("--config") + 1], os.devnull)

    def test_cloudflare_launcher_owns_both_processes_and_signal_closes_both(self):
        with tempfile.TemporaryDirectory() as directory:
            directory = Path(directory)
            executable = directory / "cloudflared"
            pid_file, args_file = directory / "pid", directory / "args.json"
            executable.write_text("#!/usr/bin/env python3\nimport os,sys,time,json\n"
                                  "from pathlib import Path\n"
                                  "Path(os.environ['MEDIO_TEST_PID']).write_text(str(os.getpid()))\n"
                                  "Path(os.environ['MEDIO_TEST_ARGS']).write_text(json.dumps(sys.argv))\n"
                                  "print('https://medio-fixture.trycloudflare.com',flush=True)\n"
                                  "print('Registered tunnel connection',flush=True)\n"
                                  "while True: time.sleep(1)\n")
            executable.chmod(0o755)
            environment = {**os.environ, "PATH": str(directory) + os.pathsep + os.environ["PATH"],
                           "MEDIO_TEST_PID": str(pid_file), "MEDIO_TEST_ARGS": str(args_file),
                           "MEDIO_SERVER_STATE_DIR": str(directory / "state")}
            process = subprocess.Popen([sys.executable, "-u", str(SCRIPT), str(self.root), "--cloudflared", "--port", "0"],
                                       env=environment, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
            child = None
            try:
                lines = []
                for line in process.stdout:
                    lines.append(line)
                    if "Control-C stops the server and tunnel" in line:
                        break
                child = int(pid_file.read_text())
                args = json.loads(args_file.read_text())
                origin = args[args.index("--url") + 1]
                self.assertTrue(origin.startswith("http://127.0.0.1:"))
                key = next(line.split("API KEY: ")[1].strip() for line in lines if line.startswith("API KEY: "))
                with HTTP.open(origin + "/rest/ping.view?" + urllib.parse.urlencode({"apiKey": key}), timeout=3) as response:
                    self.assertEqual(json.load(response)["subsonic-response"]["status"], "ok")
                process.send_signal(signal.SIGHUP)
                process.communicate(timeout=8)
                self.assertEqual(process.returncode, 0)
                with self.assertRaises(ProcessLookupError): os.kill(child, 0)
                with socket.socket() as sock:
                    self.assertNotEqual(sock.connect_ex(("127.0.0.1", urllib.parse.urlsplit(origin).port)), 0)
            finally:
                if process.poll() is None:
                    process.kill(); process.communicate()
                if child:
                    try: os.kill(child, signal.SIGTERM)
                    except ProcessLookupError: pass

    def test_cloudflare_startup_failure_closes_origin_and_redacts_request_keys(self):
        with tempfile.TemporaryDirectory() as directory:
            executable = Path(directory) / "cloudflared"
            executable.write_text("#!/usr/bin/env python3\nimport os,sys\n"
                                  "if 'MEDIO_SERVER_API_KEY' in os.environ: sys.exit(3)\n"
                                  "print('ERR Failed request apiKey=simulated-request-key',flush=True)\n"
                                  "sys.exit(2)\n")
            executable.chmod(0o755)
            secret = "fixture-secret-must-not-appear-in-diagnostics"
            environment = {**os.environ, "PATH": directory + os.pathsep + os.environ["PATH"], "MEDIO_SERVER_API_KEY": secret}
            result = subprocess.run([sys.executable, "-u", str(SCRIPT), str(self.root), "--cloudflared", "--port", "0"],
                                    env=environment, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, timeout=8)
            self.assertEqual(result.returncode, 1)
            self.assertNotIn(secret, result.stdout)
            self.assertNotIn("simulated-request-key", result.stdout)
            self.assertIn("[redacted]", result.stdout)
            self.assertIn("cloudflared exited with code 2", result.stdout)
            origin = next(line.split("LOCAL ORIGIN: ")[1] for line in result.stdout.splitlines() if line.startswith("LOCAL ORIGIN: "))
            with socket.socket() as sock:
                self.assertNotEqual(sock.connect_ex(("127.0.0.1", urllib.parse.urlsplit(origin).port)), 0)

    def test_terminal_signals_stop_the_listener(self):
        session_keys = set()
        environment = {name: value for name, value in os.environ.items() if name != "MEDIO_SERVER_API_KEY"}
        for sig in (signal.SIGINT, signal.SIGHUP):
            with self.subTest(signal=sig):
                process = subprocess.Popen([sys.executable, "-u", str(SCRIPT), str(self.root), "--bind", "127.0.0.1", "--port", "0"], stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, env=environment)
                try:
                    lines = []
                    for line in process.stdout:
                        lines.append(line)
                        if "Control-C or closing" in line:
                            break
                    address = next(line.split("PASTE INTO MEDIO:  ")[1].strip() for line in lines if "PASTE INTO MEDIO:" in line)
                    key = next(line.split("API KEY: ", 1)[1].strip() for line in lines if line.startswith("API KEY: "))
                    self.assertNotIn(key, session_keys)
                    session_keys.add(key)
                    port = urllib.parse.urlsplit(address).port
                    with HTTP.open(address + "/rest/ping.view", timeout=3) as response:
                        self.assertEqual(json.load(response)["subsonic-response"]["status"], "failed")
                    query = urllib.parse.urlencode({"apiKey": key})
                    with HTTP.open(address + "/rest/ping.view?" + query, timeout=3) as response:
                        self.assertEqual(json.load(response)["subsonic-response"]["status"], "ok")
                    process.send_signal(sig)
                    output, _ = process.communicate(timeout=5)
                    self.assertEqual(process.returncode, 0)
                    self.assertIn("Sharing stopped", output)
                    with socket.socket() as sock:
                        sock.settimeout(1)
                        self.assertNotEqual(sock.connect_ex(("127.0.0.1", port)), 0)
                finally:
                    if process.poll() is None:
                        process.kill()
                        process.communicate()


if __name__ == "__main__":
    unittest.main()
