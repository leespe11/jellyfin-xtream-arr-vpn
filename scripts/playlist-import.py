"""playlist-import: turns playlist CSVs into Jellyfin playlists.

Drop a playlist's CSV into PLAYLISTS_DIR:
  - YouTube Music, from Google Takeout (YouTube and YouTube Music -> playlists ->
    "<name>-videos.csv"): a list of video ids.
  - Spotify, from Exportify (exportify.app): track, artists, album, duration and ISRC.
  - Any other CSV with artist and title columns (e.g. from TuneMyMusic).
Every CHECK_EVERY seconds, for each CSV:

1. Each song not saved yet is fetched one by one, the way a song kept from Finamp or
   Feishin is, but never through Lidarr (that would fetch its whole album):
   - From Deezer through Allstarr, when there's a Deezer account (DEEZER=on): the song
     is found on Deezer by its ISRC (Spotify) or its artist, title and length, and
     Allstarr keeps it in MUSIC_ROOT/Allstarr (MP3 320 with a paid account), exactly
     like a song favourited in Finamp.
   - Otherwise, or when Deezer doesn't have it, from YouTube Music with yt-dlp, as M4A
     (YouTube's own AAC, not re-encoded) with its tags and cover, saved in MUSIC_ROOT as
     Artist/Album/Title [video id].m4a. A Takeout song is its own video; a Spotify song
     is searched for on YouTube Music by artist and title (its length must match too).
   Which file belongs to which CSV row is kept in STATE_DIR/state.json (and a YouTube
   file's [video id] finds it again), so nothing is downloaded twice.
2. Jellyfin is told about the new files, and the Jellyfin playlist with the CSV's
   name (minus "-videos") is created or topped up with the songs it doesn't have yet,
   in the CSV's order. Songs are only ever added, never removed or moved.
3. "<name> - import status.txt" next to the CSV says how far it got, where the songs
   came from and which failed; each is tried MAX_TRIES times. A Takeout video YouTube
   no longer plays is looked for in another upload of the same song (labels re-upload
   releases); only a song gone everywhere fails.

Re-exporting a playlist later and replacing its CSV adds just the new songs. Delete
a CSV to stop following it (the songs and the Jellyfin playlist stay).

If YouTube asks to "sign in to confirm you're not a bot", put a cookies.txt from a
browser signed in to YouTube in STATE_DIR.
"""
import csv
import glob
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
ALLSTARR_URL = os.environ.get('ALLSTARR_URL', 'http://allstarr:8080').rstrip('/')
DEEZER = os.environ.get('DEEZER', '').lower() in ('on', 'yes', 'true', '1')
DEEZER_API = os.environ.get('DEEZER_API', 'https://api.deezer.com').rstrip('/')
CHECK_EVERY = int(os.environ.get('CHECK_EVERY', '600'))
MAX_TRIES = int(os.environ.get('MAX_TRIES', '3'))

AUDIO_EXTS = {'.m4a', '.opus', '.mp3', '.ogg', '.flac', '.webm'}
ID_RE = re.compile(r'^[A-Za-z0-9_-]{11}$')
FILE_ID_RE = re.compile(r'\[([A-Za-z0-9_-]{11})\]\.[^.]+$')
STATE_FILE = os.path.join(STATE_DIR, 'state.json')
COOKIES = os.path.join(STATE_DIR, 'cookies.txt')
KEPT_DIR = 'Allstarr'   # Allstarr's kept folder, inside MUSIC_ROOT


def log(*args):
    print(time.strftime('%Y-%m-%d %H:%M:%S'), *args, flush=True)


# ---- CSVs ------------------------------------------------------------------------------

def column(header, *names):
    return next((header.index(n) for n in names if n in header), None)


def read_playlist(path):
    """(name, [songs in order]) from a CSV, or None if it isn't a song list. A song is a
    dict: key (what it's known by in state.json), and vid (Takeout) or artist, title,
    album, isrc, duration (seconds).

    Takeout puts a space before ids starting with "-" (so spreadsheets don't read them
    as formulas); that's stripped."""
    with open(path, newline='', encoding='utf-8-sig') as f:
        rows = list(csv.reader(f))
    if not rows:
        return None
    header = [h.strip().lower() for h in rows[0]]
    cell = lambda row, c: row[c].strip() if c is not None and len(row) > c else ''
    songs, seen = [], set()
    vid_col = column(header, 'video id')
    title_col = column(header, 'track name', 'title', 'song', 'name', 'track')
    artist_col = column(header, 'artist name(s)', 'artist names', 'artist name', 'artists', 'artist')
    if vid_col is not None:
        for row in rows[1:]:
            vid = cell(row, vid_col)
            if ID_RE.match(vid) and vid not in seen:
                seen.add(vid)
                songs.append({'key': vid, 'vid': vid})
    elif title_col is not None and artist_col is not None:
        uri_col = column(header, 'track uri', 'spotify id', 'track id', 'uri')
        album_col = column(header, 'album name', 'album')
        isrc_col = column(header, 'isrc')
        ms_col = column(header, 'duration (ms)', 'track duration (ms)', 'duration_ms')
        for row in rows[1:]:
            title, artists = cell(row, title_col), cell(row, artist_col)
            if not title or not artists:
                continue
            key = cell(row, uri_col) or f'{artists} - {title}'
            if key in seen:
                continue
            seen.add(key)
            ms = cell(row, ms_col)
            songs.append({'key': key, 'title': title, 'artists': artists,
                          'artist': re.split(r'\s*[;,]\s*', artists)[0],
                          'album': cell(row, album_col), 'isrc': cell(row, isrc_col).upper(),
                          'duration': int(ms) / 1000 if ms.isdigit() else None})
    else:
        return None
    name = os.path.splitext(os.path.basename(path))[0]
    name = re.sub(r'-videos$', '', name).strip() or name
    if ' ' not in name and '_' in name:   # Exportify names files like_this
        name = name.replace('_', ' ')
    return name, songs


def playlist_files():
    try:
        names = sorted(os.listdir(PLAYLISTS_DIR))
    except FileNotFoundError:
        return []
    return [os.path.join(PLAYLISTS_DIR, n) for n in names if n.lower().endswith('.csv')]


# ---- Matching --------------------------------------------------------------------------

def plain(s):
    """A title or name for comparing: lower case, no "(feat. ...)", no punctuation."""
    s = re.sub(r'[(\[](feat|ft|with)\.?\s[^)\]]*[)\]]', ' ', (s or '').lower())
    return ' '.join(re.findall(r'\w+', s))


def bare(s):
    """A title without anything in brackets or after " - " ("Song (Remastered 2011)",
    "Song - Radio Edit" -> "Song"), as text."""
    s = re.sub(r'\s*[(\[][^)\]]*[)\]]', '', s or '')
    return re.sub(r'\s+[-–—]\s+.*$', '', s).strip() or (s or '').strip()


def same_title(a, b):
    return plain(a) == plain(b) or plain(bare(a)) == plain(bare(b))


def same_artist(want, names):
    w = plain(want)
    for n in names:
        p = plain(n)
        if p and (p == w or (min(len(p), len(w)) >= 3 and (p in w or w in p))):
            return True
    return False


def same_length(a, b, slack=8):
    return not a or not b or abs(float(a) - float(b)) <= slack


# ---- Deezer, through Allstarr ----------------------------------------------------------

def get_json(url, timeout=30):
    req = urllib.request.Request(url, headers={'User-Agent': 'playlist-import'})
    with urllib.request.urlopen(req, timeout=timeout) as r:
        return json.load(r)


def deezer(path):
    """Deezer's public API (no account); waits once when it says it's too busy."""
    for attempt in range(2):
        r = get_json(DEEZER_API + path)
        if isinstance(r, dict) and (r.get('error') or {}).get('code') == 4 and attempt == 0:
            time.sleep(6)
            continue
        return r
    return r


def deezer_match(song):
    """The Deezer track id of the song, or None: by ISRC when the CSV has one (exact),
    else by searching artist and title, where a hit counts only if its title, artist
    and length match (an exact title before one that matches without its brackets)."""
    if song.get('isrc'):
        r = deezer('/track/isrc:' + urllib.parse.quote(song['isrc']))
        if isinstance(r, dict) and r.get('id') and not r.get('error'):
            return r['id']
    artist, title = song['artist'], song['title']
    names = [artist] + ([song['artists']] if song.get('artists') else [])
    hits = []
    for q in (f'artist:"{artist}" track:"{bare(title)}"', f'{artist} {bare(title)}'):
        r = deezer('/search?limit=15&q=' + urllib.parse.quote(q))
        hits += (r.get('data') or []) if isinstance(r, dict) else []
        ok = [h for h in hits
              if same_title(h.get('title'), title)
              and any(same_artist(h.get('artist', {}).get('name'), [n]) for n in names)
              and same_length(h.get('duration'), song.get('duration'))]
        exact = [h for h in ok if plain(h.get('title')) == plain(title)]
        if exact or ok:
            return (exact or ok)[0]['id']
    return None


def allstarr_keep(deezer_id, jf):
    """Has Allstarr keep the Deezer song; its path inside MUSIC_ROOT."""
    req = urllib.request.Request(
        f'{ALLSTARR_URL}/Allstarr/Keep/ext-deezer-song-{deezer_id}', method='POST',
        headers={'Authorization': jf.auth()}, data=b'')
    try:
        with urllib.request.urlopen(req, timeout=600) as r:
            path = json.load(r)['Path']
    except urllib.error.HTTPError as e:
        raise RuntimeError(f'Allstarr: {e.code} {e.read()[:200].decode(errors="replace")}')
    return f'{KEPT_DIR}/{path}'


# ---- YouTube ---------------------------------------------------------------------------

def youtube_files():
    """{video id: path inside MUSIC_ROOT} of every song saved from YouTube."""
    found = {}
    for root, dirs, files in os.walk(MUSIC_ROOT):
        dirs[:] = [d for d in dirs if not d.startswith('.')]
        for f in files:
            m = FILE_ID_RE.search(f)
            if m and not m.group(1).startswith('deezer-') and os.path.splitext(f)[1].lower() in AUDIO_EXTS:
                found[m.group(1)] = os.path.relpath(os.path.join(root, f), MUSIC_ROOT)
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


def search_youtube_music(ydl, artist, title, duration=None, skip=None):
    """The first of YouTube Music's top 5 songs for "artist title" whose title, artist
    and length match, fully extracted; None if none does."""
    search = ydl.extract_info('https://music.youtube.com/search?q='
                              + urllib.parse.quote(f'{artist} {bare(title)}') + '#songs',
                              download=False, process=False)
    for n, hit in enumerate(search.get('entries') or []):
        if n >= 5:
            break
        if hit.get('id') == skip or not same_title(hit.get('title') or '', title):
            continue
        try:
            info = ydl.extract_info(f'https://music.youtube.com/watch?v={hit["id"]}', download=False)
        except yt_dlp.utils.DownloadError:
            continue
        names = info.get('artists') or [re.sub(r'\s*-\s*Topic$', '', info.get('uploader') or '')]
        if (same_artist(artist, names) or plain(artist) == plain(' '.join(names))) \
                and same_length(info.get('duration'), duration, 10):
            return info
    return None


def replacement(vid, ydl):
    """The same song in another upload, for a video YouTube no longer plays: labels
    often pull a release and put it up again under new ids, and YouTube Music quietly
    plays the new one. YouTube still gives the dead video's title and channel, so
    YouTube Music is searched for them. Only for official "Artist - Topic" uploads and
    "Artist - Title" videos, where the artist is known. None when there's no match."""
    url = 'https://www.youtube.com/oembed?format=json&url=' + urllib.parse.quote(
        f'https://www.youtube.com/watch?v={vid}')
    try:
        o = get_json(url, timeout=20)
    except (urllib.error.URLError, OSError, ValueError):
        return None   # gone entirely (removed, private)
    title, channel = o.get('title') or '', o.get('author_name') or ''
    if channel.endswith(' - Topic'):
        artist = channel[:-len(' - Topic')].strip()
    else:
        m = re.match(r'^(.+?)\s+[-–—]\s+(.+)$', title)
        if not m:
            return None
        artist, title = m.group(1).strip(), m.group(2).strip()
    return search_youtube_music(ydl, artist, title, skip=vid)


def youtube_info(vid, ydl):
    """(info, note) for a Takeout video, from another upload when it's gone."""
    try:
        return ydl.extract_info(f'https://music.youtube.com/watch?v={vid}', download=False), ''
    except yt_dlp.utils.DownloadError as e:
        if 'not available' not in str(e) and 'unavailable' not in str(e):
            raise
        info = replacement(vid, ydl)
        if not info:
            raise
        return info, f' (from {info["id"]}, the same song in another upload)'


def save_youtube(info, vid):
    """Downloads it as Artist/Album/Title [vid].m4a; its path inside MUSIC_ROOT."""
    opts = ydl_options()
    artist, album, track = tidy(info)
    parts = [sanitize_filename(artist), sanitize_filename(album or 'Singles'),
             sanitize_filename(f'{track} [{vid}]')]
    name = os.path.join(*[p.lstrip('.') or '_' for p in parts])
    opts['outtmpl'] = {'default': name.replace('%', '%%') + '.%(ext)s'}
    with yt_dlp.YoutubeDL(opts) as ydl:
        ydl.process_ie_result(info, download=True)
    files = [f for f in glob.glob(glob.escape(os.path.join(MUSIC_ROOT, name)) + '.*')
             if os.path.splitext(f)[1].lower() in AUDIO_EXTS]
    if not files:
        raise RuntimeError('yt-dlp finished but left no audio file')
    return os.path.relpath(files[0], MUSIC_ROOT)


def fetch(song, jf):
    """Saves one song: Deezer through Allstarr first, YouTube Music otherwise. Returns
    (path inside MUSIC_ROOT, what to log)."""
    info, note = None, ''
    with yt_dlp.YoutubeDL(ydl_options()) as ydl:
        if song.get('vid'):
            info, note = youtube_info(song['vid'], ydl)
            artist, album, track = tidy(dict(info))
            song = dict(song, artist=artist, title=track, album=album or '',
                        duration=info.get('duration'))
        label = f'{song["artist"]} - {song["title"]}'
        if DEEZER:
            try:
                did = deezer_match(song)
                if did:
                    return allstarr_keep(did, jf), f'{label} (Deezer)'
            except (urllib.error.URLError, OSError, ValueError, KeyError, RuntimeError) as e:
                log(f'    Deezer: {e}; trying YouTube')
        if info is None:
            info = search_youtube_music(ydl, song['artist'], song['title'], song.get('duration'))
            if not info:
                raise RuntimeError('not on Deezer or YouTube Music (no match by title, artist and length)')
    vid = song.get('vid') or info['id']
    return save_youtube(info, vid), f'{label} (YouTube{note})'


# ---- Jellyfin --------------------------------------------------------------------------

class Jellyfin:
    def __init__(self):
        self.token = None
        self.user = None

    def auth(self):
        auth = 'MediaBrowser Client="playlist-import", Device="server", ' \
               'DeviceId="playlist-import", Version="1.0"'
        return auth + (f', Token="{self.token}"' if self.token else '')

    def call(self, method, path, body=None, **query):
        url = JELLYFIN_URL + path + ('?' + urllib.parse.urlencode(query) if query else '')
        req = urllib.request.Request(url, method=method, headers={
            'Authorization': self.auth(), 'Content-Type': 'application/json'},
            data=None if body is None else json.dumps(body).encode())
        with urllib.request.urlopen(req, timeout=120) as r:
            data = r.read()
        return json.loads(data) if data else None

    def login(self):
        self.token = None
        r = self.call('POST', '/Users/AuthenticateByName',
                      {'Username': JELLYFIN_USER, 'Pw': JELLYFIN_PASSWORD})
        self.token, self.user = r['AccessToken'], r['User']['Id']

    def songs(self):
        """{path inside MUSIC_ROOT: Jellyfin item id} of the songs Jellyfin has there."""
        r = self.call('GET', '/Items', userId=self.user, Recursive='true',
                      IncludeItemTypes='Audio', Fields='Path', EnableImages='false',
                      EnableUserData='false')
        found = {}
        for item in r.get('Items', []):
            path = item.get('Path') or ''
            if path.startswith(MUSIC_ROOT + '/'):
                found[path[len(MUSIC_ROOT) + 1:]] = item['Id']
        return found

    def tell(self, paths):
        for i in range(0, len(paths), 100):
            self.call('POST', '/Library/Media/Updated', {'Updates': [
                {'Path': os.path.join(MUSIC_ROOT, p), 'UpdateType': 'Created'}
                for p in paths[i:i + 100]]})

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

# Raised when a change here can rescue songs that failed before: they get MAX_TRIES again.
STATE_VERSION = 3


def load_state():
    try:
        with open(STATE_FILE) as f:
            state = json.load(f)
    except (FileNotFoundError, ValueError):
        state = {}
    if state.get('version') != STATE_VERSION:
        state = {'version': STATE_VERSION, 'failed': {}, 'saved': state.get('saved', {})}
    state.setdefault('saved', {})
    return state


def save_state(state):
    tmp = STATE_FILE + '.new'
    with open(tmp, 'w') as f:
        json.dump(state, f, indent=1)
    os.replace(tmp, STATE_FILE)


def saved_path(song, state, yt):
    """Where the song is saved inside MUSIC_ROOT, or None."""
    path = state['saved'].get(song['key'])
    if path and os.path.exists(os.path.join(MUSIC_ROOT, path)):
        return path
    return yt.get(song.get('vid')) if song.get('vid') else None


def label(song):
    if song.get('vid'):
        return f'https://music.youtube.com/watch?v={song["vid"]}'
    return f'{song["artists"]} - {song["title"]}'


def write_status(path, name, songs, paths, in_playlist, failed):
    got = [p for p in paths if p]
    from_deezer = sum(1 for p in got if p.startswith(KEPT_DIR + '/'))
    lines = [f'Playlist "{name}": {len(songs)} songs in the CSV',
             f'  saved:                    {len(got)} ({from_deezer} from Deezer, '
             f'{len(got) - from_deezer} from YouTube)',
             f'  in the Jellyfin playlist: {in_playlist}',
             f'  checked: {time.strftime("%Y-%m-%d %H:%M")}', '']
    bad = [(s, failed[s['key']]) for s, p in zip(songs, paths) if not p and s['key'] in failed]
    if bad:
        lines.append(f'Not saved ({len(bad)}; each is tried {MAX_TRIES} times):')
        lines += [f'  {label(s)}  {f["error"]}' for s, f in bad]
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
    try:
        jf.login()
    except (urllib.error.URLError, OSError, KeyError, ValueError) as e:
        log(f'Jellyfin: {e} (trying again in {CHECK_EVERY} s)')
        return
    yt = youtube_files()
    new_files = []
    for path, (name, songs) in lists:
        todo = [s for s in songs if not saved_path(s, state, yt)
                and state['failed'].get(s['key'], {}).get('tries', 0) < MAX_TRIES]
        if todo:
            log(f'"{name}": {len(songs)} songs, {len(todo)} to save')
        for n, song in enumerate(todo, 1):
            try:
                rel, what = fetch(song, jf)
                state['saved'][song['key']] = rel
                state['failed'].pop(song['key'], None)
                new_files.append(rel)
                log(f'  {n}/{len(todo)} {what}')
            except Exception as e:   # yt-dlp raises many kinds; each song stands alone
                msg = re.sub(r'\x1b\[[0-9;]*m', '', str(e)).replace('ERROR: ', '')
                f = state['failed'].setdefault(song['key'], {'tries': 0})
                f['tries'] += 1
                f['error'] = msg.splitlines()[0][:200] if msg else type(e).__name__
                log(f'  {n}/{len(todo)} {label(song)} failed: {f["error"]}')
            save_state(state)
            time.sleep(random.uniform(2, 6))   # gentle on YouTube and Deezer
        if todo:
            yt = youtube_files()

    try:
        if new_files:
            jf.tell(new_files)
            # Give Jellyfin a few minutes to add them; what isn't in yet is added next time.
            for _ in range(20):
                time.sleep(15)
                if set(new_files) <= jf.songs().keys():
                    break
        items = jf.songs()
        for path, (name, songs) in lists:
            paths = [saved_path(s, state, yt) for s in songs]
            size = jf.sync_playlist(name, [items[p] for p in paths if p in items])
            write_status(path, name, songs, paths, size, state['failed'])
    except (urllib.error.URLError, OSError, KeyError, ValueError) as e:
        log(f'Jellyfin: {e} (trying again in {CHECK_EVERY} s)')
        for path, (name, songs) in lists:
            write_status(path, name, songs, [saved_path(s, state, yt) for s in songs],
                         '? (Jellyfin unreachable)', state['failed'])


def main():
    os.makedirs(os.path.join(STATE_DIR, 'tmp'), exist_ok=True)
    os.makedirs(MUSIC_ROOT, exist_ok=True)
    log(f'watching {PLAYLISTS_DIR} for playlist CSVs, every {CHECK_EVERY} s; songs from '
        f'{"Deezer (through Allstarr), then " if DEEZER else ""}YouTube Music; '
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
