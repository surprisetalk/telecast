# claude.md

## Development

```bash
deno task serve                                              # server.ts on 127.0.0.1:8047: public/, /search, and the proxies
npm run dev-client                                           # Elm watch/compile with debug mode
npx elm make src/Main.elm --optimize --output=public/elm.js  # Production build
deno run -A --env-file=.env scripts/refresh.ts               # Batch refresh feeds (pc timer, every 5 min)
deno run -A --env-file=.env scripts/seed.ts --dry-run        # Discover new channels (pc timer, weekly)
deno run -A --env-file=.env scripts/curate.ts --dry-run      # Assign tag:featured (pc timer, daily)
deno task status                                             # Production status; snitch runs it hourly on pc
```

Requires `.env` with `DATABASE_URL`, a postgres URL. postgres.js reads a unix socket only from `PGHOST`, so the socket form is
`DATABASE_URL=postgres:///telecast` plus `PGHOST`, `PGUSER`, and `PGPASSWORD`. Deno code (`server.ts`, `functions/`, `scripts/`) is
checked/linted/tested/formatted with `deno check|lint|test|fmt`. A jsr import goes in the `imports` map of deno.json, because `deno lint`
rejects an inline `jsr:` specifier. Tests run with `-A`; `server.harness.ts` starts the server with the flags of `deno task serve`, so a
missing permission fails the suite. `deno test --parallel` runs files at once and the tests in one file in turn, so a slow server test goes
in the file whose subject it tests: the memory budget's in `functions/_shared/budget.test.ts`.

Install with `npm ci`. package.json pins `elm` and `elm-test` exactly. A range like `^0.19.1-6` admits `0.19.1`, because semver ranks a
release above its prereleases. `elm@0.19.1` gets its binary from a postinstall script. An install that skips the script, like
`deno install`, which also ignores package-lock.json, leaves `bin/elm` as a wrapper that spawns itself without end.

### Checks

`.githooks/pre-commit` runs offline on committed files: fmt, lint, the type check, Elm, and Go run beside the deno tests, which set its wall
time. On a loaded pc the hook stays above its 10 s target, and no cheap cut remains: the floor is `server.test.ts`, a pgtemp cold boot and
then its tests in turn, one of which waits out `STOP_GRACE_S`. It gives each `.env` key a dead value and fails on a `.env` key it does not
list, so no test reaches pc's live database. Tests get a database from pgtemp, and `NO_DB` in `server.harness.ts` names a socket that no
host has. Check that the hook stays offline with `unshare -rn sh -c 'ip link set lo up && .githooks/pre-commit'`. `deno task status` checks
production in under 1 s: each probe gets 800 ms, and a slow check reads a result that an event stores, like the fence line under Production.

## Architecture

Telecasts is a podcast/video feed aggregator with:

- **Frontend** (`src/Main.elm`): Elm 0.19.1 SPA.
- **Backend** (`server.ts`, handlers in `functions/`, the proxies' memory budget in `functions/_shared/budget.ts`): `deno serve`, with feed
  and thumb caches on disk in `cache/`
- **Database**: PostgreSQL (schema in `db.sql`)

### Endpoints

| Route                   | Handler                             | Purpose                                                       |
| ----------------------- | ----------------------------------- | ------------------------------------------------------------- |
| `/search`               | `functions/search.ts`               | Full-text search via PostgreSQL `websearch_to_tsquery`        |
| `/proxy/rss/[[path]]`   | `functions/proxy/rss/[[path]].ts`   | RSS/Atom/RDF fetch, parse, cache                              |
| `/proxy/thumb/[[path]]` | `functions/proxy/thumb/[[path]].ts` | Image proxy: sharp resize to 256 px webp                      |
| `/episodes/[[path]]`    | `server.ts`                         | The feed's episodes as JSON, for the TUI                      |
| `/feeds.json`           | `server.ts`                         | Every channel's rss URL as a JSON array, one reader at a time |

### Feed Formats

`functions/_shared/rss.ts` parses RSS 2.0, Atom, RDF, and YouTube channel feeds.

### Data Flow

1. The user subscribes to an RSS URL. The `librarySaving` port stores it in localStorage.
2. The frontend requests `/proxy/rss/{url}`. On a cache miss, `functions/proxy/rss/[[path]].ts` fetches the feed. It upserts the channel to
   PostgreSQL, then caches the feed.
3. The frontend shows episodes in a grid and tracks playback in the client.

### Caches and limits

`functions/_shared/cache.ts` keeps one file per key in `cache/rss` and `cache/thumb`: the name is the key's sha256, and the mtime is the
write time. The server deletes files older than 7 days at startup and each hour. Visitors choose the URLs, so every limit is a constant:
only http and https, 50 MB per feed (`MAX_FEED_MB` in `rss.ts`, which refresh and seed also use), 20 MB and 25 megapixels per image.

### Production

The home server pc runs `deno task serve` as the systemd unit `telecast-web` (config: `surprisetalk/pc`, `/etc/nixos/flake.nix`).
cloudflared serves `telecast.company` and `telecast.horse` from the unit's unix socket. systemd drops the unit's packets to loopback, LAN,
and tailnet, because the proxies fetch any URL. At each start the server fetches pc's loopback and logs `fence: holds` when the fetch times
out; `deno task status` reads that line from the journal of the running unit and fails without it. A pull of this repo on pc rebuilds
`public/elm.js` and restarts the unit. On SIGTERM the server waits `STOP_GRACE_S` (server.ts) for open responses, then exits and cuts the
rest, because Deno cannot end a response to a client that stops reading. Cloudflare replaces an origin's 502 or 504 with its own page, so a
handler answers a failure with 500, or with 503 when it is busy.

### HTTP caching

server.ts answers the page with `no-cache` and links `elm.js` and `style.css` as `?v=<hash of public/>`, which are immutable for a year.
Each other file in `public/` lasts an hour. One Cache Rule on each zone (`telecast.company`, `telecast.horse`) caches `/proxy/thumb/`,
because Cloudflare caches by file extension and many thumb URLs have none: eligible for cache, edge TTL `bypass_by_default`, browser TTL
`respect_origin`. `/search` stays uncached, because the status check grades it through Cloudflare.

### Search

Full-text search uses PostgreSQL `websearch_to_tsquery`. Special syntax: `tag:{tag_name}` filters channels by tag membership (channels have
a `tags text[]` column).

### Curation & Discovery

- **Tags** are inferred by `scripts/refresh.ts` (`KEYWORD_TAG_MAP` → coarse + fine-grained tags, language, content type, iTunes categories).
  The fine-grained tags match the `discoverTags` chips in `Main.elm`.
- **`tag:featured`** drives the homepage bar (`Main.elm` loads `/search?q=tag:featured`). It is human-curated: `scripts/curate.ts` syncs the
  `featured` tag to `scripts/curation.json` `priority`. The pass is idempotent and self-syncing, so hand-picks must live in `priority` to
  survive. `search.ts` also shows `tag:featured` by recent content (not gated/ordered by the broken `quality` score, unlike other tag
  pages).
- **Seeding** new channels: `scripts/seed.ts` mines YouTube channel links from Hacker News (Algolia API), samples a pinned GitHub dataset of
  channel ids, indexes the archive.org collection feeds in `ARCHIVE_FEEDS`, and reads `scripts/lectures.json` (curated lecture channels,
  tagged `lectures`). It resolves YouTube links via `functions/_shared/youtube.ts` and inserts rows; a row that exists only gains tags.
  `refresh.ts` then fills in episodes/tags/quality.

### Scripts & timers

`scripts/refresh.ts` (feeds, every 5 min), `scripts/seed.ts` (discovery, weekly), `scripts/curate.ts` (featured, daily) — each runs as a
systemd timer on pc (`telecast-refresh`, `telecast-seed`, `telecast-curate`; config in `surprisetalk/pc`). On pc they reach Postgres on its
socket, which Deno's permissions treat as a file: `--allow-read` and `--allow-write=/run/postgresql`. GitHub Actions runs only `ci.yml`, the
checks. Shared helpers: `scripts/pool.ts` (concurrency), `functions/_shared/rss.ts` (parsing), `functions/_shared/body.ts` (capped body
reads), `functions/_shared/youtube.ts` (channel-URL → feed-URL resolution, shared with the RSS proxy).

## Elm Frontend

### Ports

The library arrives from localStorage as the init flags. `librarySaving` persists it on change, and `libraryChanged` brings in another tab's
save.
