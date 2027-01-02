# License & Acknowledgements

Aelita's own source code is licensed under the [MIT License](https://github.com/leoric/Aelita/blob/main/LICENSE). The app also relies on open source software and third-party services; this document contains the required notices and license information for those components.

[View this document on GitHub](https://github.com/leoric/Aelita/blob/main/Resources/Acknowledgements.md)

---

## Origin

Aelita is derived from [Petrichor](https://github.com/kushalpandya/Petrichor), used under the MIT License. © 2025-2026 Kushal Pandya.

---

## Core Dependencies

### CrescendoKit

Aelita's playback engine and its scan-time metadata reader are provided by Crescendo, distributed as dynamically linked, embedded frameworks. Core Crescendo is proprietary software.

- [CrescendoKit](https://github.com/kushalpandya/CrescendoKit) - Proprietary (binary distribution)
- © Kushal Pandya

CrescendoKit ships two open source components. Neither extends to Aelita's MIT-licensed source code, since Aelita links both frameworks dynamically and compiles neither into its own binary.

- [FFmpeg](https://ffmpeg.org/) (via CFFmpeg) - LGPL-2.1-or-later, its own dynamically linked framework, built LGPL-only and replaceable per LGPL section 6. Copyright (c) The FFmpeg developers.
- [TagLib](https://taglib.org/) - MPL-1.1 (elected from dual MPL-1.1 / LGPL-2.1), used to read audio file metadata. Linked statically into `Crescendo.xcframework`, so that framework is a mixed-license artifact: the MPL's file-level copyleft covers TagLib's own unmodified sources, not the proprietary Crescendo code beside them. `COPYING.MPL` and `TagLib-NOTICE.txt` ship inside the framework, and each CrescendoKit release attaches the TagLib source archive. Copyright (c) Scott Wheeler and contributors.

### libebur128

- [libebur128](https://github.com/jiixyj/libebur128) - MIT, version 1.2.6, vendored in Aelita's source. Measures loudness for the ReplayGain tags Aelita writes.
- © 2011 Jan Kokemüller

### MIT-Licensed Dependencies

Petrichor, libebur128, GRDB.swift and Sparkle are each licensed under the MIT License, reproduced once below:

Permission is hereby granted, free of charge, to any person obtaining a copy of this software and associated documentation files (the "Software"), to deal in the Software without restriction, including without limitation the rights to use, copy, modify, merge, publish, distribute, sublicense, and/or sell copies of the Software, and to permit persons to whom the Software is furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.

#### GRDB.swift

- [GRDB.swift](https://github.com/groue/GRDB.swift) - MIT
- © 2015-2025 Gwendal Roué

#### Sparkle

- [Sparkle](https://github.com/sparkle-project/Sparkle) - MIT
- © 2006-2025 Andy Matuschak, Kornel Lesiński, and contributors

---

## Integrations & Data Sources

### Integrations

- [ListenBrainz](https://listenbrainz.org/) - scrobble listening history
- [Sluice](https://github.com/kushalpandya/Sluice) - report-triage backend powering Report a Problem (MIT)

### Data sources

- [LRCLIB](https://lrclib.net/) - song lyrics when not available locally
- [MusicBrainz](https://musicbrainz.org/) - artist identifiers, Wikidata links and release lookup (CC0)
- [Cover Art Archive](https://coverartarchive.org/) - album covers
- [Wikidata / Wikimedia Commons](https://www.wikidata.org/) - artist images from Wikidata entities (CC0)
- [TMDB](https://www.themoviedb.org/) - fallback source for artist images. This product uses the TMDB API but is not endorsed or certified by TMDB.

---

_Last Updated: December 2026_
