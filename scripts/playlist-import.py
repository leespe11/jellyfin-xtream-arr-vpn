"""playlist-import: turns YouTube Music playlists from Google Takeout into Jellyfin playlists.

Drop a playlist's CSV from Takeout (YouTube and YouTube Music -> playlists ->
"<name>-videos.csv") into PLAYLISTS_DIR. Every CHECK_EVERY seconds, for each CSV:

1. Each song not downloaded yet is fetched with yt-dlp, from YouTube Music, as M4A
   (YouTube's own AAC, not re-encoded) with its tags and cover, and saved in MUSIC_ROOT
   as Artist/Album/Title [video id].m4a. The video id in the name is how a song is
   found again, so it's never downloaded twice. Songs without YouTube Music tags (plain
   videos) take the artist from an "Artist - Title" video title, else the channel.
2. Jellyfin is told about the new files, and the Jellyfin playlist with the CSV's
   name (minus "-videos") is created or topped up with the songs it doesn't have yet,
   in the CSV's order. Songs are only ever added, never removed or moved.
3. "<name> - import status.txt" next to the CSV says how far it got and which
   songs failed (deleted, private or blocked videos); each is tried MAX_TRIES times.

Re-exporting a playlist later and replacing its CSV adds just the new songs. Delete
a CSV to stop following it (the songs and the Jellyfin playlist stay).

If YouTube asks to "sign in to confirm you're not a bot", put a cookies.txt from a
browser signed in to YouTube in STATE_DIR.
"""
import csv
import json
import os
import random
import re
import time
import urllib.error
import urllib.parse
import urllib.request

import yt_dlp
from yt_dlp.utils import sanitize_filename

PLAYLISTS_DIR = os.environ.get('PLAYLISTS_DIR', '/playlists')
MUSIC_ROOT = os.environ.get('MUSIC_ROOT', '/media/youtube')   # the same path in Jellyfin
STATE_DIR = os.environ.get('STATE_DIR', '/state')
JELLYFIN_URL = os.environ.get('JELLYFIN_URL', 'http://gluetun:8096').rstrip('/')
JELLYFIN_USER = os.environ.get('JELLYFIN_USER', '')
JELLYFIN_PASSWORD = os.environ.get('JELLYFIN_PASSWORD', '')
CHECK_EVERY = int(os.environ.get('CHECK_EVERY', '600'))
MAX_TRIES = int(os.environ.get('MAX_TRIES', '3'))

AUDIO_EXTS = {'.m4a', '.opus', '.mp3', '.ogg', '.flac', '.webm'}
ID_RE = re.compile(r'^[A-Za-z0-9_-]{11}$')
FILE_ID_RE = re.compile(r'\[([A-Za-z0-9_-]{11})\]\.[^.]+$')
STATE_FILE = os.path.join(STATE_DIR, 'state.json')
COOKIES = os.path.join(STATE_DIR, 'cookies.txt')


def log(*args):
    print(time.strftime('%Y-%m-%d %H:%M:%S'), *args, flush=True)


# ---- Takeout CSVs ----------------------------------------------------------------------

def read_playlist(path):
    """(name, [video ids in order]) from a Takeout CSV, or None if it isn't a song list.

    Takeout puts a space before ids starting with "-" (so spreadsheets don't read them
    as formulas); that's stripped."""
    with open(path, newline='', encoding='utf-8-sig') as f:
        rows = list(csv.reader(f))
    if not rows:
        return None
    header = [h.strip().lower() for h in rows[0]]
    if 'video id' not in header:
        return None
    col = header.index('video id')
    ids, seen = [], set()
    for row in rows[1:]:
        vid = row[col].strip() if len(row) > col else ''
        if ID_RE.match(vid) and vid not in seen:
            seen.add(vid)
            ids.append(vid)
    name = os.path.splitext(os.path.basename(path))[0]
    name = re.sub(r'-videos$', '', name).strip() or name
    return name, ids


def playlist_files():
    try:
        names = sorted(os.listdir(PLAYLISTS_DIR))
    except FileNotFoundError:
        return []
    return [os.path.join(PLAYLISTS_DIR, n) for n in names if n.lower().endswith('.csv')]


# ---- Downloads -------------------------------------------------------------------------

def downloaded():
    """{video id: path} of every song already in MUSIC_ROOT."""
    found = {}
    for root, dirs, files in os.walk(MUSIC_ROOT):
        dirs[:] = [d for d in dirs if not d.startswith('.')]
        for f in files:
            m = FILE_ID_RE.search(f)
            if m and os.path.splitext(f)[1].lower() in AUDIO_EXTS:
                found[m.group(1)] = os.path.join(root, f)
    return found


def tidy(info):
    """Artist, album and title for the file name and tags; also sets them in info,
    where yt-dlp's tagging reads them."""
    artists = info.get('artists') or ([info['artist']] if info.get('artist') else [])
    track = info.get('track')
    title = info.get('title') or info['id']
    channel = re.sub(r'\s*-\s*Topic$', '', info.get('uploader') or info.get('channel') or '')
    if not artists:
        m = re.match(r'^(.+?)\s+[-–—]\s+(.+)$', title)
        if m:
            artists, track = [m.group(1).strip()], track or m.group(2).strip()
        else:
            artists = [channel or 'Unknown Artist']
    track = track or title
    main = artists[0]
    # One string, so the tag reads "A; B" (Jellyfin splits artists on ";") whichever
    # field yt-dlp's tagging takes it from.
    joined = '; '.join(artists)
    info['artist'] = joined
    info['artists'] = [joined]
    info['album_artist'] = main
    info['album_artists'] = [main]
    info['track'] = track
    return main, info.get('album'), track


class QuietLogger:
    """yt-dlp's own messages are dropped; failures come back as exceptions and are
    logged once, with the song they belong to."""
    def debug(self, msg): pass
    def info(self, msg): pass
    def warning(self, msg): pass
    def error(self, msg): pass


def ydl_options():
    opts = {
        'format': 'bestaudio[ext=m4a]/bestaudio/best',
        'paths': {'home': MUSIC_ROOT, 'temp': os.path.join(STATE_DIR, 'tmp')},
        'writethumbnail': True,
        'postprocessors': [
            {'key': 'FFmpegExtractAudio', 'preferredcodec': 'm4a'},
            {'key': 'FFmpegThumbnailsConvertor', 'format': 'jpg', 'when': 'before_dl'},
            {'key': 'FFmpegMetadata', 'add_metadata': True},
            {'key': 'EmbedThumbnail'},
        ],
        # The cover is the video's 16:9 thumbnail: cut the middle square out, like an
        # album cover.
        'postprocessor_args': {'thumbnailsconvertor+ffmpeg_o': [
            '-c:v', 'mjpeg', '-vf', "crop='min(iw,ih)':'min(iw,ih)'"]},
        'overwrites': False,
        'retries': 5,
        'logger': QuietLogger(),
        'quiet': True,
        'no_warnings': True,
        'noprogress': True,
    }
    if os.path.exists(COOKIES):
        opts['cookiefile'] = COOKIES
    return opts


def download(vid):
    opts = ydl_options()
    with yt_dlp.YoutubeDL(opts) as ydl:
        info = ydl.extract_info(f'https://music.youtube.com/watch?v={vid}', download=False)
        artist, album, track = tidy(info)
        parts = [sanitize_filename(artist), sanitize_filename(album or 'Singles'),
                 sanitize_filename(f'{track} [{vid}]')]
        name = os.path.join(*[p.lstrip('.') or '_' for p in parts])
        opts['outtmpl'] = {'default': name.replace('%', '%%') + '.%(ext)s'}
    with yt_dlp.YoutubeDL(opts) as ydl:
        ydl.process_ie_result(info, download=True)
    return f'{artist} - {track}'


# ---- Jellyfin --------------------------------------------------------------------------

class Jellyfin:
    def __init__(self):
        self.token = None
        self.user = None

    def call(self, method, path, body=None, **query):
        auth = 'MediaBrowser Client="playlist-import", Device="server", ' \
               'DeviceId="playlist-import", Version="1.0"'
        if self.token:
            auth += f', Token="{self.token}"'
        url = JELLYFIN_URL + path + ('?' + urllib.parse.urlencode(query) if query else '')
        req = urllib.request.Request(url, method=method, headers={
            'Authorization': auth, 'Content-Type': 'application/json'},
            data=None if body is None else json.dumps(body).encode())
        with urllib.request.urlopen(req, timeout=120) as r:
            data = r.read()
        return json.loads(data) if data else None

    def login(self):
        r = self.call('POST', '/Users/AuthenticateByName',
                      {'Username': JELLYFIN_USER, 'Pw': JELLYFIN_PASSWORD})
        self.token, self.user = r['AccessToken'], r['User']['Id']

    def songs(self):
        """{video id: Jellyfin item id} of the songs Jellyfin has from MUSIC_ROOT."""
        r = self.call('GET', '/Items', userId=self.user, Recursive='true',
                      IncludeItemTypes='Audio', Fields='Path', EnableImages='false',
                      EnableUserData='false')
        found = {}
        for item in r.get('Items', []):
            path = item.get('Path') or ''
            m = FILE_ID_RE.search(path)
            if m and path.startswith(MUSIC_ROOT + '/'):
                found[m.group(1)] = item['Id']
        return found

    def tell(self, paths):
        for i in range(0, len(paths), 100):
            self.call('POST', '/Library/Media/Updated', {'Updates': [
                {'Path': p, 'UpdateType': 'Created'} for p in paths[i:i + 100]]})

    def sync_playlist(self, name, item_ids):
        """Creates the playlist or adds the items it doesn't have; returns its size."""
        r = self.call('GET', '/Items', userId=self.user, Recursive='true',
                      IncludeItemTypes='Playlist')
        pl = next((i for i in r.get('Items', []) if i.get('Name') == name), None)
        if pl is None:
            if not item_ids:
                return 0
            self.call('POST', '/Playlists', {'Name': name, 'Ids': item_ids[:100],
                                             'UserId': self.user, 'MediaType': 'Audio'})
            log(f'"{name}": created the Jellyfin playlist')
            return self.sync_playlist(name, item_ids)
        have = {i['Id'] for i in self.call('GET', f'/Playlists/{pl["Id"]}/Items',
                                           userId=self.user).get('Items', [])}
        missing = [i for i in item_ids if i not in have]
        for i in range(0, len(missing), 100):
            self.call('POST', f'/Playlists/{pl["Id"]}/Items',
                      ids=','.join(missing[i:i + 100]), userId=self.user)
        if missing:
            log(f'"{name}": added {len(missing)} songs to the Jellyfin playlist')
        return len(have) + len(missing)


# ---- The loop --------------------------------------------------------------------------

def load_state():
    try:
        with open(STATE_FILE) as f:
            return json.load(f)
    except (FileNotFoundError, ValueError):
        return {'failed': {}}


def save_state(state):
    tmp = STATE_FILE + '.new'
    with open(tmp, 'w') as f:
        json.dump(state, f, indent=1)
    os.replace(tmp, STATE_FILE)


def write_status(path, name, ids, have, in_playlist, failed):
    lines = [f'Playlist "{name}": {len(ids)} songs in the CSV',
             f'  downloaded:               {sum(1 for v in ids if v in have)}',
             f'  in the Jellyfin playlist: {in_playlist}',
             f'  checked: {time.strftime("%Y-%m-%d %H:%M")}', '']
    bad = [(v, failed[v]) for v in ids if v in failed and v not in have]
    if bad:
        lines.append(f'Not downloaded ({len(bad)}; each is tried {MAX_TRIES} times):')
        lines += [f'  https://music.youtube.com/watch?v={v}  {f["error"]}' for v, f in bad]
    status = os.path.join(PLAYLISTS_DIR, f'{name} - import status.txt')
    try:
        with open(status, 'w') as f:
            f.write('\n'.join(lines) + '\n')
    except OSError as e:
        log(f'could not write {status}: {e}')


def run_once(state, jf):
    lists = [(p, read_playlist(p)) for p in playlist_files()]
    lists = [(p, pl) for p, pl in lists if pl]
    if not lists:
        return
    have = downloaded()
    new_files = []
    for path, (name, ids) in lists:
        todo = [v for v in ids if v not in have
                and state['failed'].get(v, {}).get('tries', 0) < MAX_TRIES]
        if todo:
            log(f'"{name}": {len(ids)} songs, {len(todo)} to download')
        for n, vid in enumerate(todo, 1):
            try:
                song = download(vid)
                state['failed'].pop(vid, None)
                log(f'  {n}/{len(todo)} {song}')
            except Exception as e:   # yt-dlp raises many kinds; each song stands alone
                msg = re.sub(r'\x1b\[[0-9;]*m', '', str(e)).replace('ERROR: ', '')
                f = state['failed'].setdefault(vid, {'tries': 0})
                f['tries'] += 1
                f['error'] = msg.splitlines()[0][:200] if msg else type(e).__name__
                log(f'  {n}/{len(todo)} {vid} failed: {f["error"]}')
            save_state(state)
            time.sleep(random.uniform(2, 6))   # gentle on YouTube
        if todo:
            have = downloaded()
            new_files += [have[v] for v in todo if v in have]

    try:
        jf.login()
        if new_files:
            jf.tell(new_files)
            # Give Jellyfin a few minutes to add them; what isn't in yet is added next time.
            new_ids = {FILE_ID_RE.search(p).group(1) for p in new_files}
            for _ in range(20):
                time.sleep(15)
                if new_ids <= jf.songs().keys():
                    break
        songs = jf.songs()
        for path, (name, ids) in lists:
            items = [songs[v] for v in ids if v in songs]
            size = jf.sync_playlist(name, items)
            write_status(path, name, ids, have, size, state['failed'])
    except (urllib.error.URLError, OSError, KeyError, ValueError) as e:
        log(f'Jellyfin: {e} (trying again in {CHECK_EVERY} s)')
        for path, (name, ids) in lists:
            write_status(path, name, ids, have, '? (Jellyfin unreachable)', state['failed'])


def main():
    os.makedirs(os.path.join(STATE_DIR, 'tmp'), exist_ok=True)
    os.makedirs(MUSIC_ROOT, exist_ok=True)
    log(f'watching {PLAYLISTS_DIR} for Takeout playlist CSVs, every {CHECK_EVERY} s; '
        f'yt-dlp {yt_dlp.version.__version__}')
    state = load_state()
    jf = Jellyfin()
    while True:
        try:
            run_once(state, jf)
        except Exception as e:   # keep the service up; the next round tries again
            log(f'error: {e!r}')
        time.sleep(CHECK_EVERY)


if __name__ == '__main__':
    main()
