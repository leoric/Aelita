# Build & Release

## Development Setup

- Install [Xcode](https://developer.apple.com/xcode/) 27.1, the version CI uses, on a macOS release that supports it.
- Clone the repository, copy `Configuration/Secrets.xcconfig.template` to `Configuration/Secrets.xcconfig`, and open
  `Aelita.xcodeproj`:

```sh
cp Configuration/Secrets.xcconfig.template Configuration/Secrets.xcconfig  # once; blank values disable those features
```

All commands below are run from the repository root.

## Local build: `build-local.sh`

[`Scripts/build-local.sh`](Scripts/build-local.sh) makes an ad-hoc signed Release build without a DMG, in
`build/local/Aelita.app`.

```sh
Scripts/build-local.sh [--install] [-v|--verbose]
```

| Option | Effect |
| --- | --- |
| `--install` | Move the app to `/Applications`. An installed `Aelita.app` is kept, renamed to `Aelita <commit>.app` (`Aelita Old.app` if it has no commit hash), and numbered if that name is taken. |
| `-v`, `--verbose` | Show full `xcodebuild` output instead of only warnings and errors. |

## DMG installer: `build-installer.sh`

[`Scripts/build-installer.sh`](Scripts/build-installer.sh) builds a `.dmg` installer. It needs no Apple account:
without both `AELITA_DEVELOPER_ID` and `AELITA_TEAM_ID` set (or with `--adhoc`) it produces an ad-hoc signed,
non-notarized DMG. With a paid Developer ID it signs and notarizes instead, using the `notarytool` keychain profile
`Aelita`, and every key in the secrets template must then have a value.

```sh
Scripts/build-installer.sh --adhoc --version 2.1.2
```

| Option | Effect |
| --- | --- |
| `--version <version>` | Version number. Default: the last tag if `HEAD` is on it, otherwise `dev-<commit>`. |
| `--build <number>` | Build number. Default: the highest one in the appcast feed, or 1 if there is none. Required with `--appcast`. |
| `--adhoc` | Ad-hoc sign and skip notarization, even if a Developer ID is set. |
| `--bypass-notary` | Sign with the Developer ID but skip notarization. |
| `--dev` | Build `Aelita Dev` (`org.Aelita.debug`): separate library, no auto-updates. |
| `--appcast` | Also add the DMG to `appcast.xml`. Needs a release version (not with `--dev`), `--build`, and the private half of `SUPublicEDKey` in your login Keychain. |
| `-v`, `--verbose` | Show full build output. |
| `-h`, `--help` | Show the options. |

The DMG and its `.sha256` file are written to `build/`. Everything else in `build/` except `DerivedData` is deleted
at the start of a run, including the result of `build-local.sh`.

Two tools are optional here: [xcpretty](https://github.com/xcpretty/xcpretty) (`gem install xcpretty`) to show a
progress animation while building, and [create-dmg](https://github.com/create-dmg/create-dmg)
(`brew install create-dmg`) for a styled DMG. Without create-dmg the script uses `hdiutil`.

## Publishing a release: `release.sh`

Commit your work on `main` and run:

```sh
Scripts/release.sh <version> [--yes] [--first-build=N]    # e.g. Scripts/release.sh 2.1.2
```

It sets the version in the Xcode project, picks the build number, commits, tags, builds the DMG, asks before
publishing, creates the GitHub release with the DMG and `.sha256` file, and pushes `appcast.xml` to the `gh-pages`
branch (checked out in `../aelita-releases/`; set `AELITA_APPCAST_DIR` to change this).

| Option | Effect |
| --- | --- |
| `--yes`, `-y` | Publish without asking. |
| `--first-build=N` | Build number for the first release, when the feed has no builds yet. Not allowed otherwise. |

It needs `gh` (`brew install gh`, then `gh auth login`), `create-dmg`, and the private half of `SUPublicEDKey` in
your login Keychain.

## Build number: `next-build.sh`

[`Scripts/next-build.sh`](Scripts/next-build.sh) prints the build number of the next release. `release.sh` calls it,
and you can run it yourself to see the number in advance.

The number is the highest `sparkle:version` in `appcast.xml` plus the number of commits since the last `v[0-9]*`
tag, not counting `build` and `chore` commits. It is always at least one higher than the feed's.

The script changes nothing and fetches nothing. For an up-to-date result, first fetch the tags and update the
`gh-pages` checkout:

```sh
git fetch --tags origin
git -C ../aelita-releases pull --ff-only
Scripts/next-build.sh --verbose
```

| Option | Effect |
| --- | --- |
| `--exclude-tag=<tag>` | Ignore this tag when looking for the last release. `release.sh` passes the tag being released. |
| `--first-build=N` | Number to use when the feed has no builds. Without it the script fails in that case; with it, it fails if the feed has builds. |
| `--porcelain` | Print `<build> <commit count> <last tag>` on one line for scripts; the tag is empty if there is none. Not with `--verbose`. |
| `--published` | Print only the highest build in the feed (0 if none). `build-installer.sh` uses it. |
| `-v`, `--verbose` | Also explain the result on stderr. |
| `-h`, `--help` | Show usage. |

`AELITA_APPCAST_DIR` sets where `appcast.xml` is read from (default `../aelita-releases`).
