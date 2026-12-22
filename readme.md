# telecast

a minimalist & free youtube alternative

## api

```bash
GET /search                # search video
GET /proxy/rss/*           # fetch rss feeds
GET /proxy/thumb/*         # cache thumbnails
GET /episodes/*            # a feed's episodes as JSON
GET /feeds.json            # every channel's rss URL
/remix?src=<episode src>&t=90,150&filter=grayscale&note=95:Look%20here   # app route: the player clips, filters, and annotates
```

## Run your own

prereqs: `postgresql` with `postgresql-contrib`, `deno`, `node`

```bash
git clone https://github.com/surprisetalk/telecast && cd telecast
cp .env.example .env    # set DATABASE_URL
createdb telecast && psql telecast -f db.sql
npm ci
npx elm make src/Main.elm --optimize --output=public/elm.js
deno task serve         # http://127.0.0.1:8047
```

The database starts empty, and `scripts/curation.json` lists telecast.company's picks. `curate.ts` fails on an id with no channel row, so
after you seed, replace `priority` with `channel_id` values from your `channel` table. Then feature them and refresh feeds every 5 minutes,
e.g. from cron:

```bash
deno run --env-file=.env --allow-net --allow-env --allow-read scripts/seed.ts
deno run --env-file=.env --allow-net --allow-env --allow-read scripts/curate.ts
*/5 * * * * cd ~/telecast && deno run --env-file=.env --allow-net --allow-env --allow-read --allow-sys scripts/refresh.ts
```

The feed and thumb proxies fetch any URL a visitor names. Before you expose the server, block its packets to loopback and your LAN. pc does
it with systemd `IPAddressDeny`; claude.md describes the fence.

## local dev

prereqs: `postgresql`, `postgresql-client`, `postgresql-contrib`, `deno`, `node`, `go`, `jq`

`.env`: `.env.example`

`jj ci` and `jj push` run `.githooks/pre-commit`. In a git-only clone, run `git config core.hooksPath .githooks` once.

```bash
npm ci
psql $DATABASE_URL -f db.sql
deno task serve      # http://127.0.0.1:8047
npm run dev-client
```

## batch scripts

```bash
# refresh feeds: fetch episodes, infer tags, recompute quality (every 5 min on pc: telecast-refresh.timer)
deno run --env-file=.env --allow-net --allow-env --allow-read --allow-sys scripts/refresh.ts

# seed new channels from HN, GitHub, archive.org, and scripts/lectures.json (Mondays 09:30 UTC on pc, after YouTube's nightly block: telecast-seed.timer)
deno run --env-file=.env --allow-net --allow-env --allow-read scripts/seed.ts --dry-run

# curate: sync tag:featured to scripts/curation.json priority (06:30 UTC on pc: telecast-curate.timer)
deno run --env-file=.env --allow-net --allow-env --allow-read scripts/curate.ts --dry-run

# production status in under 1 s (conditions: grade() in scripts/status.ts); exits 1 when any score is below 1.0
deno task status
```

Drop `--dry-run` to write. `scripts/curation.json` is the hand-editable curation surface: `priority` lists the featured human picks. To
unfeature a channel, remove it from `priority`. `scripts/lectures.json` holds curated MOOC/lecture channel https URLs for the seeder.

## tui

The TUI browses `tag:featured` and plays episodes with `mpv`, which must be on PATH. It reads `/episodes/{url}`, which gives the first 50
episodes of the feed as JSON. `functions/_shared/rss.ts` parses the feed.

```bash
cd tui && go run .
```
