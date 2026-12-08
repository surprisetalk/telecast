- [ ] The GitHub seed source reads a licensed dataset.
  - `chen-zhitao/Youtube-Channels-Dataset` has no license. Seed reads only its channel IDs, which are facts, and stores no descriptions.
  - Ruled out (2026-11-20): `PleIAs/YouTube-Commons` (CC-BY 4.0, but transcript parquet, over seed's cap); Common Pile `youtube_filtered`
    (its 2,000 curated channels live in a SQLite DB, not a published file); `jwywoo/Korean-Youtuber-Channel-ID-Handles` (MIT, Korean only).
  1. Search again for a channel-ID dataset under an open license (CC0, CC-BY, ODbL), and swap `GITHUB_URL` when one turns up.

## Blocked on you

- [ ] You see the app icon in white on black, like the favicon, when you install the app.
  1. Redraw `public/icon-192.png`, `public/icon-512.png`, and `public/apple-touch-icon.png`: they still carry the old amber on warm black.
  2. Keep each size, because `server.test.ts` checks the sizes that `manifest.json` declares.
- [ ] Each lecture is transcribed and searchable.
  - Parked: Taylor decides how whisper.cpp shares pc's GPU with llama.cpp: a nightly window that stops llama.cpp, or CPU only.
  1. Download audio with yt-dlp and run whisper.cpp on pc's GPU. Store text in a `transcript` table with a tsvector. Blocked: a run of days
     on pc's GPU, which llama.cpp also uses.
- [ ] 85 channel rows whose `rss` holds the website, with no feed found, leave the database or stay.
  - Old `parse()` stored the `<link>` page as `channel.rss`. A repair found and stored the feed URL for the rest: YouTube rows from their
    channel id, others by feed autodiscovery checked against `channel_id`. For these 85 the site is dead or none of its feeds has a matching
    `<link>`, so refresh fails them each run. The rows before the repair are in `.claude/channel-rss-backup.csv`.
  1. Decide: delete them (`delete from channel where rss = website and rss not like '%youtube.com/feeds/%' and last_error is not null`,
     which cascades to their episodes), or keep them failing.
