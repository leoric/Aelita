<img width="170" src=".github/assets/DefaultAppIcon.png" alt="Aelita App Icon" align="left"/>

<div>
<h3>Aelita</h3>
<p>A music player for macOS</p>
</div>
<div align="center">
<img src=".github/assets/screenshot.avif" width="824" alt="Screenshot"/><br/>
</div>

---

## Summary

### ✨ Features

- Everything you'd expect from a music player!
- Supports over 40 audio file formats. See [Supported Formats](#supported-formats) for the complete list.
- Map your music folders and browse your library in an organized view.
- Connect a Navidrome or other Subsonic server and use its songs alongside your local music. See [Subsonic / Navidrome](#-subsonic--navidrome).
- Browse and play single-file album rips track by track with CUE sheets. See [CUE Sheets](#-cue-sheets).
- Stream Internet Radio and organize saved stations into collections.
- Synced lyrics of a playing track when available, including ability to download missing lyrics.
- Create, import or export playlists.
- Export the track files of a selection, or of a whole playlist with its folder structure, to a folder.
- Smart playlists with conditional, negative, and regular-expression rules.
- Manage the play queue interactively using drag and drop.
- Browse music using folder view when needed.
- Pin _anything_ (almost!) to the sidebar for quick access to your favorite music.
- Navigate easily: right-click a track to go to its album, artist, year, etc.
- Native macOS integration with menubar and dock playback controls, plus dark mode support.
- Miniplayer and immersive mode.
- Gapless playback, Crossfade, ReplayGain volume normalization, Equalizer, Spatial Audio, and AirPlay 2 output.
- ListenBrainz scrobbling support.
- Shortcuts and Automation API support along with Siri.
- Works well with large libraries containing thousands of songs.

💡 **Tip**: Aelita relies heavily on tracks having good metadata for all its features to work well.

### 🎵 Supported Formats

Aelita imports and plays the 46 file extensions below. The equivalent in-app list is generated from the playback engine itself, so it always reflects the build you are running.

| Format                  | Extensions                                          | Type                  |
| ----------------------- | --------------------------------------------------- | --------------------- |
| MP3 / MPEG Audio        | `.mp3` `.mp1` `.mp2` `.mpa` `.m1a` `.m2a` `.mpeg`   | Lossy                 |
| AAC                     | `.aac` `.m4a` `.m4r` `.adts` `.latm` `.loas` `.xhe` | Lossy                 |
| ALAC (Apple Lossless)   | `.alac` `.m4a`                                      | Lossless              |
| FLAC                    | `.flac`                                             | Lossless              |
| Ogg Vorbis              | `.ogg` `.oga` `.ogx`                                | Lossy                 |
| Opus                    | `.opus`                                             | Lossy                 |
| Speex                   | `.spx`                                              | Lossy                 |
| WAV                     | `.wav`                                              | Lossless              |
| Wave64                  | `.w64`                                              | Lossless              |
| AIFF                    | `.aiff` `.aif`                                      | Lossless              |
| APE (Monkey's Audio)    | `.ape`                                              | Lossless              |
| WavPack                 | `.wv`                                               | Lossless              |
| TTA (True Audio)        | `.tta`                                              | Lossless              |
| TAK                     | `.tak`                                              | Lossless              |
| Shorten                 | `.shn`                                              | Lossless              |
| Musepack                | `.mpc`                                              | Lossy                 |
| DSD                     | `.dsf` `.dff`                                       | Lossless              |
| WMA                     | `.wma`                                              | Lossy †               |
| AC-3                    | `.ac3`                                              | Lossy                 |
| E-AC-3                  | `.eac3` `.ec3`                                      | Lossy                 |
| DTS                     | `.dts`                                              | Lossy                 |
| AMR / AMR-WB            | `.amr` `.awb`                                       | Lossy                 |
| CAF (Core Audio Format) | `.caf` `.caff`                                      | Container<sup>1</sup> |
| Matroska Audio          | `.mka`                                              | Container<sup>1</sup> |
| AU / NeXT               | `.au` `.snd`                                        | Lossless              |
| Sound Designer II       | `.sd2`                                              | Lossless              |

<sup>1</sup> Containers hold whichever codec was used, and WMA exists in both lossy and lossless variants. Aelita reads the actual encoding from the file rather than guessing from the extension, so the Lossless badge on a track is always accurate.

**Not supported**: DRM-protected files (`.m4p`, `.aa`, `.aax`), audiobook containers (`.m4b`), tracker modules (`.mod`, `.it`, `.s3m`, `.xm`), RealAudio (`.ra`, `.ram`), and MIDI (`.mid`, `.midi`).

### 🌐 Subsonic / Navidrome

Aelita can add the songs of a [Navidrome](https://www.navidrome.org/) server, or another server that implements the
[OpenSubsonic](https://opensubsonic.netlify.app/) API, to your library.

To connect, open **Settings > Integrations > Subsonic / Navidrome**, enter the server address, username and password,
and click **Connect**. An address without `http://` or `https://` is treated as `http://`. Use HTTPS for any server
reached over a network you don't trust. One server can be connected at a time.

- **Syncing**: the server appears as a library folder. It is synced when you connect, edit the connection or refresh the
  library yourself. Automatic background refreshes skip it. Songs removed from the server are removed from the library
  at the next sync. A full re-scan re-imports the details of every song.
- **Playback**: Aelita requests the original file, without transcoding, and downloads it before playing. The next song
  is fetched in advance. Downloaded copies are kept in a cache of about 4 GB, where the least recently used are deleted
  first. Cached songs can be played while the server is unreachable.
- **Read-only**: server songs can't be tag-edited, consolidated or moved to the Bin. Exporting track files only works
  for songs that are currently cached.
- **Local statistics**: ratings, favorites and play counts are kept in Aelita's database. They are not sent to or
  imported from the server, and neither are server playlists.
- **Editing the connection**: **Edit** changes the address, username or password. If the new details would drop tracks
  from your library, Aelita asks first.
- **Disconnecting**: removes the server's tracks, cached songs and saved password from this Mac. Nothing is changed on
  the server.

### 💿 CUE Sheets

When a watched folder contains a `.cue` sheet that indexes several tracks inside one audio file, such as a whole-disc
FLAC or APE rip, Aelita lists each track separately. There is nothing to set up, and your files are not split or modified.

- **Matching the audio**: the sheet's `FILE` line is used. If it still names the original `.wav` of a rip that has since
  been compressed, the file with the same name and a different extension is found.
- **Duplicates**: the audio file itself is not listed next to its tracks. Any other `.ape`, `.wav`, `.flac`, `.wv` or
  `.tta` files in the same folder as a working sheet are hidden too, so keep unrelated tracks in another folder.
- **One file per track**: sheets like this are ignored, and the files are imported as normal tracks.
- **Several sheets for one rip**: the one named after the audio file is preferred.
- **Metadata**: titles, performers, songwriters and ISRCs come from the sheet, as do the album title, genre, date and
  disc numbers (`REM GENRE`, `DATE`, `DISCNUMBER`, `TOTALDISCS`). Where the sheet has no value, the audio file's tags are
  used in most cases. Artwork comes from the audio file or its folder.
- **Text encoding**: UTF-8, UTF-16, Shift-JIS (Japanese), Windows-1251 (Cyrillic) and Windows-1252 (Western) sheets are
  detected automatically.
- **Playback**: consecutive tracks of the same file play through without a break.
- **Read-only**: CUE tracks can't be tag-edited, consolidated, moved to the Bin or exported as separate files. Ratings,
  favorites and play counts are kept in Aelita's database.

Only external `.cue` files are read, not CUE sheets embedded in audio tags.

> **Note**: M3U playlists exported from Aelita point CUE and server tracks at paths that other players can't open.

###  Requirements

- macOS 15 or later (Apple Silicon)

### ⚙️ Installation

#### From the DMG

1. Go to [Releases](https://github.com/leoric/Aelita/releases/latest) and download `Aelita-<version>-AppleSilicon.dmg`.
2. Open the DMG, drag **Aelita** onto the Applications folder, then eject the DMG.
3. Open Aelita from Applications.

#### First launch

Aelita is **ad-hoc signed: it has no Apple Developer ID signature and is not notarized**. macOS therefore blocks
a downloaded copy the first time you open it. To allow it:

1. Try to open Aelita. When macOS says it was not opened, click **Done** (not **Move to Trash**).
2. Open **System Settings > Privacy & Security**, scroll down to **Security** and click **Open Anyway**.
   The button is only there for about an hour after the blocked attempt.
3. Confirm with **Open Anyway** and your password or Touch ID.

Alternatively, run this once in Terminal before opening the app:

```sh
xattr -dr com.apple.quarantine /Applications/Aelita.app
```

Only do this for a copy downloaded from this repository's Releases page.

#### Moving from Petrichor

To bring your Petrichor library over, quit Petrichor, open Aelita and choose **File > Library > Import from Petrichor...**.
Select Petrichor's data folder when asked, allow access to your music folders, then quit and reopen Aelita.

Folders, tracks, playlists, ratings, favorites, play counts, radio stations, pinned items and artist and album merges
are imported. App preferences are not. The import **replaces** your Aelita library rather than merging with it; the
previous one is kept as `library-before-import.db` next to the database. Petrichor's library is not changed.

#### Updating

To update by hand, quit Aelita, download the newer DMG and replace the app in Applications. Your library is stored
outside the app and is kept. macOS may ask you to allow the new version again, as above.

#### Verify the download (optional)

Download the matching `.sha256` file into the same folder as the DMG, then run:

```sh
cd ~/Downloads
shasum -a 256 -c Aelita-<version>-AppleSilicon.dmg.sha256
```

#### Homebrew

There is no Homebrew cask. The official cask repository does not accept apps that fail Gatekeeper checks.

### 🧭 Explore (with Explr)

[Explr](https://github.com/leoric/Explr) downloads ListenBrainz recommendations into folders at the root of a watched folder
(`Weekly-Exploration-2026-Week48`, `Weekly-Jams-…`, `Daily-Jams-…`, `On-Repeat-…`, `Fresh-Releases-…`). Aelita never talks
to it: once its hourly scan has picked the files up, the Home sidebar lists the newest folder of each kind below Internet Radio.
For Explr's library check and for keeping what you rate or love, Aelita's database exposes a stable read-only view,
`explr_library` (the Explr library schema: track id, title, artist, album artist, album, path, duration, the MusicBrainz
recording ID `recording_mbid`, the star rating `rating` and the `is_favorite` flag). Explr reads it directly; Aelita
doesn't manage or clean anything. The database is `aelita.db` in `~/Library/Containers/org.Aelita/Data/Library/Application Support/org.Aelita/`
(`org.Aelita.debug` and `aelita-debug.db` for debug builds), or under `~/Library/Application Support/org.Aelita/` for an unsandboxed build;
list these in Explr's `library.database_search`.

### 🔒 Privacy & Data Access

- Aelita is sandboxed and ad-hoc signed. It is not notarized by Apple.
- It has two permissions on macOS as follows;
  - **Read-write access** to the files and folders you select. Besides reading your music, Aelita changes files in these cases:
    - Writing statistics (ratings, favorites, play counts, last played date) into MP3, FLAC, M4A and Opus files.
      This is **on by default**; turn off **Write statistics to files while playing** in the Library settings to stop automatic writing.
    - Saving tag edits and track start and stop times into audio files.
    - Consolidating the library, which moves and renames files according to your filename template, moves cover and artist images
      along with them and removes folders left empty.
    - Deleting tracks, which moves their files to the Bin.
    - Exporting playlists (M3U, and TOML for smart playlist rules) and copying exported track files.
  - **Network access**
    - To check for and install app updates.
    - Fetch artist images from online sources (disabled by default)
    - Download track lyrics from the internet (disabled by default)
    - Stream Internet Radio stations (disabled by default)
    - Sync and stream from a Subsonic / Navidrome server (only once you connect one)
      - The password is stored in the macOS Keychain.
    - ListenBrainz scrobbling (disabled by default)
      - Your user token is stored in a plaintext file next to the library database, readable only by your user account (permissions 600).
      - Optionally, it can be stored in macOS Keychain instead.
    - Reporting issues from within the app (user opt-in only)
      - Users can report a problem from within the app by going to Menu > Help > Report a Problem..., this opens a form where user is asked to fill out a few details, including detailed app diagnostics, along with app's log file.
      - This is optional feature and uses network only when user manually initiates this action and sends the information over the internet to app's backend server securely.
- It doesn't (and never will) have any analytics on how you use the app.
- Your library data remains offline always.

## 🏗️ Development

### Origin

Aelita is a fork of [Petrichor](https://github.com/kushalpandya/Petrichor), used under the
MIT License. Petrichor's original author wrote it as a simple, feature-rich offline music player for a large
local music collection; Aelita continues from that codebase under a new name and icon to bring tags edit and granular ratings back.

### Implementation Overview

- Built with Swift and SwiftUI with some parts in AppKit for the best macOS integration.
- Once folders containing music files are added, the app scans them, extracts required metadata, and populates the SQLite database.
- Tracks searching is handled by a normalized text table in SQLite, matching text anywhere in a word.
- Playback and metadata reading are handled by [CrescendoKit](https://github.com/kushalpandya/CrescendoKit), which uses FFmpeg and TagLib for broad format support.

<details>
<summary>View Database Schema</summary>

```mermaid
erDiagram
    folders {
        INTEGER id PK "AUTO_INCREMENT"
        TEXT name "NOT NULL"
        TEXT path "NOT NULL UNIQUE"
        INTEGER track_count "NOT NULL DEFAULT 0"
        DATETIME date_added "NOT NULL"
        DATETIME date_updated "NOT NULL"
        BLOB bookmark_data "Security-scoped bookmark"
        TEXT shasum_hash "Folder content hash"
    }

    artists {
        INTEGER id PK "AUTO_INCREMENT"
        TEXT name "NOT NULL"
        TEXT normalized_name "NOT NULL UNIQUE"
        TEXT sort_name
        BLOB artwork_data
        TEXT bio
        TEXT bio_source
        DATETIME bio_updated_at
        TEXT image_url
        TEXT image_source
        DATETIME image_updated_at
        TEXT discogs_id
        TEXT musicbrainz_id
        TEXT spotify_id
        TEXT apple_music_id
        TEXT country
        INTEGER formed_year
        INTEGER disbanded_year
        TEXT genres "JSON array"
        TEXT websites "JSON array"
        TEXT members "JSON array"
        INTEGER total_tracks "NOT NULL DEFAULT 0 CHECK >= 0"
        INTEGER total_albums "NOT NULL DEFAULT 0 CHECK >= 0"
        DATETIME created_at "NOT NULL"
        DATETIME updated_at "NOT NULL"
    }

    albums {
        INTEGER id PK "AUTO_INCREMENT"
        TEXT title "NOT NULL"
        TEXT normalized_title "NOT NULL"
        TEXT sort_title
        BLOB artwork_data
        TEXT release_date
        INTEGER release_year "CHECK 1900-2100"
        TEXT album_type
        INTEGER total_tracks "CHECK >= 0"
        INTEGER total_discs "CHECK >= 0"
        TEXT description
        TEXT review
        TEXT review_source
        TEXT cover_art_url
        TEXT thumbnail_url
        TEXT discogs_id
        TEXT musicbrainz_id
        TEXT spotify_id
        TEXT apple_music_id
        TEXT label
        TEXT catalog_number
        TEXT barcode
        TEXT genres "JSON array"
        DATETIME created_at "NOT NULL"
        DATETIME updated_at "NOT NULL"
    }

    album_artists {
        INTEGER album_id FK "NOT NULL"
        INTEGER artist_id FK "NOT NULL"
        TEXT role "NOT NULL DEFAULT 'primary'"
        INTEGER position "NOT NULL DEFAULT 0"
    }

    genres {
        INTEGER id PK "AUTO_INCREMENT"
        TEXT name "NOT NULL UNIQUE"
    }

    tracks {
        INTEGER id PK "AUTO_INCREMENT"
        INTEGER folder_id FK "NOT NULL"
        INTEGER album_id FK
        TEXT path "NOT NULL UNIQUE"
        TEXT filename "NOT NULL"
        TEXT title
        TEXT artist
        TEXT album
        TEXT composer
        TEXT genre
        TEXT year
        REAL duration "CHECK >= 0"
        TEXT format
        INTEGER file_size
        DATETIME date_added "NOT NULL"
        DATETIME date_modified
        BLOB track_artwork_data
        BOOLEAN is_favorite "NOT NULL DEFAULT false"
        INTEGER play_count "NOT NULL DEFAULT 0"
        DATETIME last_played_date
        BOOLEAN is_duplicate "NOT NULL DEFAULT false"
        INTEGER primary_track_id FK
        TEXT duplicate_group_id
        TEXT album_artist
        INTEGER track_number
        INTEGER total_tracks
        INTEGER disc_number
        INTEGER total_discs
        INTEGER rating "CHECK 0-5"
        BOOLEAN compilation "DEFAULT false"
        TEXT release_date
        TEXT original_release_date
        INTEGER bpm
        TEXT media_type "Music/Audiobook/Podcast"
        INTEGER bitrate "CHECK > 0"
        INTEGER sample_rate
        INTEGER channels "1=mono, 2=stereo"
        TEXT codec
        INTEGER bit_depth
        TEXT sort_title
        TEXT sort_artist
        TEXT sort_album
        TEXT sort_album_artist
        TEXT extended_metadata "JSON"
        BOOLEAN lossless
    }

    playlists {
        TEXT id PK "UUID"
        TEXT name "NOT NULL"
        TEXT type "NOT NULL (regular/smart)"
        BOOLEAN is_user_editable "NOT NULL"
        BOOLEAN is_content_editable "NOT NULL"
        DATETIME date_created "NOT NULL"
        DATETIME date_modified "NOT NULL"
        BLOB cover_artwork_data
        TEXT smart_criteria "JSON"
        INTEGER sort_order "NOT NULL DEFAULT 0"
    }

    playlist_tracks {
        TEXT playlist_id FK "NOT NULL"
        INTEGER track_id FK "NOT NULL"
        INTEGER position "NOT NULL"
        DATETIME date_added "NOT NULL"
    }

    track_artists {
        INTEGER track_id FK "NOT NULL"
        INTEGER artist_id FK "NOT NULL"
        TEXT role "NOT NULL DEFAULT 'artist'"
        INTEGER position "NOT NULL DEFAULT 0"
    }

    track_genres {
        INTEGER track_id FK "NOT NULL"
        INTEGER genre_id FK "NOT NULL"
    }

    pinned_items {
        INTEGER id PK "AUTO_INCREMENT"
        TEXT item_type "NOT NULL (library/playlist)"
        TEXT filter_type "For library items"
        TEXT filter_value "Artist/album name"
        TEXT entity_id "UUID for entities"
        INTEGER artist_id "Database ID"
        INTEGER album_id "Database ID"
        TEXT playlist_id "For playlist items"
        TEXT display_name "NOT NULL"
        TEXT subtitle "For albums"
        INTEGER sort_order "NOT NULL DEFAULT 0"
        DATETIME date_added "NOT NULL"
    }

    artist_aliases {
        TEXT normalized_alias PK
        TEXT display_name "NOT NULL"
        INTEGER canonical_artist_id FK "NOT NULL"
        DATETIME created_at "NOT NULL"
    }

    album_aliases {
        TEXT normalized_key PK
        TEXT display_title "NOT NULL"
        INTEGER canonical_album_id FK "NOT NULL"
        DATETIME created_at "NOT NULL"
    }

    background_migrations {
        TEXT identifier PK
        DATETIME completed_at
        TEXT progress
        BOOLEAN resumable "DEFAULT true"
    }

    track_search {
        INTEGER track_id PK,FK
        TEXT text "normalized search fields"
    }

    folders ||--o{ tracks : contains
    albums ||--o{ album_artists : "has artists"
    artists ||--o{ album_artists : "appears on"
    albums ||--o{ tracks : contains
    artists ||--o{ track_artists : "appears in"
    tracks ||--o{ track_artists : "has artists"
    tracks ||--o{ tracks : "duplicate of"
    genres ||--o{ track_genres : "categorizes"
    tracks ||--o{ track_genres : "has genres"
    playlists ||--o{ playlist_tracks : contains
    tracks ||--o{ playlist_tracks : "appears in"
    tracks ||--|| track_search : "searchable in"
    artists ||--o{ artist_aliases : "merged into"
    albums ||--o{ album_aliases : "merged into"
```

</details>

### Credits

Aelita wouldn't be possible without [Petrichor](https://github.com/kushalpandya/Petrichor) and the following open source projects!

- [FFmpeg](https://ffmpeg.org/)
- [TagLib](https://taglib.org/)
- [GRDB.swift](https://github.com/groue/GRDB.swift/)
- [Sparkle](https://github.com/sparkle-project/Sparkle)

### Development Setup

- Install [Xcode](https://developer.apple.com/xcode/) 27.1, the version CI uses, on a macOS release that supports it.
- Clone the repository, copy `Configuration/Secrets.xcconfig.template` to `Configuration/Secrets.xcconfig`, and open `Aelita.xcodeproj`

#### Build & Release

You can build your own `.dmg` installer using the [`build-installer.sh`](Scripts/build-installer.sh) script,
which needs no Apple account: without `AELITA_DEVELOPER_ID` and `AELITA_TEAM_ID` set (or with `--adhoc`) it
produces an ad-hoc signed, non-notarized DMG. With a paid Developer ID it can sign and notarize instead.

```sh
cp Configuration/Secrets.xcconfig.template Configuration/Secrets.xcconfig  # once; blank values disable those features
Scripts/build-installer.sh --adhoc --version 2.1.2
```

The DMG and its `.sha256` file are written to `build/`; attach both to the GitHub release.

To publish a release, commit your work on `main` and run:

```bash
Scripts/release.sh 2.1.2
```

It sets the version in the Xcode project, picks the build number, commits, tags, builds the DMG, asks before publishing, creates the GitHub release and pushes `appcast.xml` to the
`gh-pages` branch (checked out in `../aelita-releases/`; set `AELITA_APPCAST_DIR` to change this). It needs
`gh` (`brew install gh`, then `gh auth login`), `create-dmg`, and the private half of `SUPublicEDKey` in your
login Keychain.

Two tools are optional: [xcpretty](https://github.com/xcpretty/xcpretty) for shorter build output, and
[create-dmg](https://github.com/create-dmg/create-dmg) (`brew install create-dmg`) for a styled DMG.
Without create-dmg the script uses `hdiutil`.

## 📝 License

- Aelita is licensed under [MIT](LICENSE). © 2026-2027 leoric. It is derived from [Petrichor](https://github.com/kushalpandya/Petrichor), © 2025-2026 Kushal Pandya, also MIT.
- GRDB.swift and Sparkle are licensed under MIT.
- The playback engine and metadata reader come from [CrescendoKit](https://github.com/kushalpandya/CrescendoKit) (proprietary, binary distribution), which dynamically links FFmpeg (LGPL-2.1-or-later) and statically embeds TagLib (MPL-1.1).

For complete third-party license information, see [Acknowledgements.md](Resources/Acknowledgements.md)
