- [ ] The GitHub seed source reads a licensed dataset.
  - `chen-zhitao/Youtube-Channels-Dataset` has no license. Seed reads only its channel IDs, which are facts, and stores no descriptions.
  - Ruled out (2026-11-20): `PleIAs/YouTube-Commons` (CC-BY 4.0, but transcript parquet, over seed's cap); Common Pile `youtube_filtered`
    (its 2,000 curated channels live in a SQLite DB, not a published file); `jwywoo/Korean-Youtuber-Channel-ID-Handles` (MIT, Korean only).
  1. Search again for a channel-ID dataset under an open license (CC0, CC-BY, ODbL), and swap `GITHUB_URL` when one turns up.

## Blocked on you

- [ ] Each lecture is transcribed and searchable.
  - Parked: Taylor decides how whisper.cpp shares pc's GPU with llama.cpp: a nightly window that stops llama.cpp, or CPU only.
  1. Download audio with yt-dlp and run whisper.cpp on pc's GPU. Store text in a `transcript` table with a tsvector. Blocked: a run of days
     on pc's GPU, which llama.cpp also uses.
- [ ] Each stored channel's `rss` is its feed URL, not its website.
  - Before this change, `parse()` stored the `<link>` page in `channel.rss` for RSS 2.0, Atom, and RDF feeds. Search cards then subscribe to
    a page that is not a feed, and refresh fetches that page. New rows now store the fetched URL. Old rows keep the website.
  - Blocked: the `taylor` role cannot read `channel`, and an agent may not touch the production database.
  1. Count the bad rows: `select count(*) from channel where rss = website and rss not like '%youtube.com/feeds/%'`.
  2. Repair them from the proxy log or from feeds that clients fetched, or delete the rows and let the next proxy fetch recreate them.
- [ ] Production drops the unused episode index that db.sql no longer creates.
  - Every `published_at` order also filters by `channel_id`, so `episode_channel_id_published_at_idx` serves it. The dropped index only
    costs a write per episode insert or update. db.sql reaches production only by hand (`psql -f db.sql`), so the drop is manual.
  - Blocked: an agent may not touch the production database.
  1. On pc, run `psql telecast -c 'drop index concurrently if exists episode_published_at_idx;'` as a role that owns the index.
