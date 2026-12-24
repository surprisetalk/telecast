import db from "postgres";
import { encodeHex } from "@std/encoding/hex";
import { eTag, ifNoneMatch } from "@std/http/etag";
import { serveDir } from "@std/http/file-server";
import { diskCache, sweep } from "./functions/_shared/cache.ts";
import * as rss from "./functions/_shared/rss.ts";
import { handleSearch } from "./functions/search.ts";
import { handleRssProxy } from "./functions/proxy/rss/[[path]].ts";
import { handleThumbProxy } from "./functions/proxy/thumb/[[path]].ts";
import { FEED_FACTOR, THUMB_FACTOR, withSlot } from "./functions/_shared/budget.ts";

const url = Deno.env.get("DATABASE_URL");
if (!url) {
  throw new Error(
    "DATABASE_URL is missing. Expected a postgres:// URL in .env, or postgres:///telecast with PGHOST, PGUSER, and PGPASSWORD for a socket. Received undefined.",
  );
}
const sql = db(url);
// deno serve exits on SIGTERM when the event loop drains. postgres.js keeps an idle connection open for its max_lifetime, 30 to 60
// min, so systemd waited its 90 s and killed the unit on each deploy. end() lets running queries finish for up to STOP_GRACE_S.
// deno serve also waits for every open response. A response to a client that stops reading never ends, because Deno cannot interrupt a
// write to a full socket, and erroring the body stream leaves that write blocked.
// REVIEW: Exit 1 STOP_GRACE_S after SIGTERM and cut the responses still open, so systemd records the cut. Alternative: TimeoutStopSec
// in the unit on pc. systemd then kills the unit after that time and records the stop as a timeout.
const STOP_GRACE_S = 2;
Deno.addSignalListener("SIGTERM", () => {
  sql.end({ timeout: STOP_GRACE_S });
  Deno.unrefTimer(setTimeout(() => {
    console.error(`Expected every response to finish within ${STOP_GRACE_S} s of SIGTERM, received some still open. Exiting cuts them.`);
    Deno.exit(1);
  }, STOP_GRACE_S * 1000));
});
const rssCache = await diskCache("cache/rss");
const thumbCache = await diskCache("cache/thumb");
// Visitors choose the cached URLs, so old files go, and status watches their total size.
const CACHE_MAX_AGE_MS = 7 * 86_400_000;
const sweepCaches = () => Promise.all(["cache/rss", "cache/thumb"].map((d) => sweep(d, CACHE_MAX_AGE_MS)));
await sweepCaches();
// A rejected sweep is unhandled, so the server crashes and systemd restarts it. unrefTimer lets SIGTERM's graceful shutdown
// finish: deno serve waits for the event loop to drain, and a ref'd interval never drains.
Deno.unrefTimer(setInterval(sweepCaches, 3_600_000));
// telecast-web on pc may not reach pc's own loopback or LAN, because the proxies fetch any URL. The systemd fence drops the packets, so a
// fenced fetch times out. Nothing listens on port 2, so an unfenced fetch is refused at once. fetch itself refuses port 1.
// NOTE: The server probes its fence once at start, and status reads the line from the journal of this run. Alternative: status asks
// /proxy/rss/ for port 2 through the tunnel. The proxy waits 15 s on the dropped connection, so status took 15 s. Cost: a fence lifted
// without a restart goes unseen until the next start. The fence lives in the unit, and NixOS restarts a unit whose config changes.
const FENCE_TARGET = "http://127.0.0.1:2/";
// A refused loopback connection fails in under 1 ms.
const FENCE_TIMEOUT_MS = 2_000;
// scripts/status.ts reads "fence: holds" from the journal. stderr, so the test harness reads the line too.
fetch(FENCE_TARGET, { signal: AbortSignal.timeout(FENCE_TIMEOUT_MS) }).then(
  async (res) => {
    await res.body?.cancel();
    console.error(`fence: open. Expected no answer from ${FENCE_TARGET}, received ${res.status}.`);
  },
  (e) =>
    console.error(
      e instanceof DOMException && e.name === "TimeoutError"
        ? "fence: holds"
        : `fence: open. Expected ${FENCE_TARGET} to time out, received at once: ${e instanceof Error ? e.message : e}`,
    ),
);
let feedsOpen = false;
const PUBLIC = `${import.meta.dirname}/public`;
// NOTE: One version covers every file in public/, and the page links elm.js and style.css with it, so a deploy never pairs a new page with
// an old elm.js. Cloudflare raised their browser lifetime to 4 hours. Alternative: a hash per file. It keeps style.css cached when only
// elm.js changes, but costs a manifest.
// NOTE: The live version answers from the bytes it hashed. Alternative: read the file on each request. The server runs from a working
// clone, so an edit to public/ would then reach browsers as immutable under a version that a revert brings back.
const files = [...Deno.readDirSync(PUBLIC)].map((f) => f.name).sort().map((f) => [`/${f}`, Deno.readFileSync(`${PUBLIC}/${f}`)] as const);
const LINKED = { "/elm.js": "text/javascript; charset=UTF-8", "/style.css": "text/css; charset=UTF-8" };
const VERSION = encodeHex(
  await crypto.subtle.digest("SHA-256", await new Blob(files.map(([, bytes]) => bytes)).arrayBuffer()),
).slice(0, 16);
const INDEX = Deno.readTextFileSync(`${PUBLIC}/index.html`).replace(/"(\/(?:elm\.js|style\.css))"/g, `"$1?v=${VERSION}"`);
// no-cache: a browser asks on each visit, so it always gets the page that names the live version.
const INDEX_TAG = await eTag(INDEX, { weak: true });
const page = (req: Request) => {
  if (req.method !== "GET" && req.method !== "HEAD") {
    return new Response("Method Not Allowed", { status: 405, headers: { allow: "GET, HEAD" } });
  }
  const headers = { "content-type": "text/html; charset=UTF-8", "cache-control": "no-cache", etag: INDEX_TAG };
  return ifNoneMatch(req.headers.get("if-none-match"), INDEX_TAG)
    ? new Response(INDEX, { headers })
    : new Response(null, { status: 304, headers });
};

export default {
  async fetch(req) {
    const { pathname, searchParams } = new URL(req.url);
    let path: string;
    try {
      path = decodeURIComponent(pathname);
    } catch {
      return new Response(`Expected a valid percent-encoded path, received ${pathname}. Encode the URL with encodeURIComponent.`, {
        status: 400,
      });
    }
    // Deno's file APIs throw on a NUL byte.
    if (path.includes("\0")) return new Response(`Expected a path with no %00, received ${pathname}.`, { status: 400 });
    if (pathname === "/search") return handleSearch({ sql }, { query: searchParams.get("q") });
    // REVIEW: /feeds.json is public, like /search. Alternative: a bearer token that shelob sends. It hides the list of feed URLs
    // from scrapers but costs a secret on both hosts and a 401 path. The list is no more private than /search, which returns
    // channels with their rss URLs.
    // REVIEW: No ETag or Last-Modified. A correct validator needs a hash over every row, which is the full scan, and max(updated_at)
    // misses deleted channels. Shelob checksums the body, so a changed list is the only cost. Alternative: a version counter
    // kept by a trigger.
    if (pathname === "/feeds.json") {
      // REVIEW: One reader at a time, a second answers 503 Busy. The cursor holds one of postgres.js's 10 connections and a sort of every
      // channel for as long as the client reads, so 10 stalled public clients would block /search. Alternative: a per-IP limit. It
      // needs a table of IPs and trusts a proxy header. Cost: shelob and a curl check cannot read at once.
      if (feedsOpen) return new Response("Busy. Expected one /feeds.json reader at a time. Retry in a minute.", { status: 503 });
      feedsOpen = true;
      // "C" collation sorts by bytes, so the same set gives the same bytes on any locale. distinct drops a URL that two channels share.
      // The cursor reads 5,000 rows per round trip, and the stream pulls only as fast as the client reads.
      const batches = sql`select distinct rss collate "C" as rss from channel order by rss`.values().cursor(5000)[Symbol.asyncIterator]();
      let head: IteratorResult<string[][]>;
      // The first batch is read before the response starts, so a database failure answers 500 and not a cut-off 200.
      try {
        head = await batches.next();
      } catch (e) {
        feedsOpen = false;
        console.error(`feeds.json failed: ${e}`);
        return new Response("Feeds failed. Expected the channel table to answer. Check that postgres is up.", { status: 500 });
      }
      const enc = new TextEncoder();
      // The finally opens the guard on every way out: the last batch, a failed read, and a cancel, which calls the generator's return().
      return new Response(
        ReadableStream.from((async function* () {
          try {
            let sep = "[";
            for (let batch = head; !batch.done; batch = await batches.next()) {
              let text = "";
              for (const [rss] of batch.value) {
                text += sep + JSON.stringify(rss);
                sep = ",";
              }
              yield enc.encode(text);
            }
            yield enc.encode(sep === "[" ? "[]" : "]");
          } finally {
            feedsOpen = false;
            await batches.return?.();
          }
        })()),
        { headers: { "content-type": "application/json" } },
      );
    }
    if (pathname.startsWith("/proxy/rss/")) {
      return withSlot(
        FEED_FACTOR,
        ({ fetcher }) => handleRssProxy({ sql, cache: rssCache, fetcher }, { rssUrl: path.slice("/proxy/rss/".length) }),
      );
    }
    // The TUI reads this, so feeds parse once, in rss.ts, and not again in Go.
    if (pathname.startsWith("/episodes/")) {
      const rssUrl = path.slice("/episodes/".length);
      return withSlot(FEED_FACTOR, async ({ fetcher, holdAtLeast }) => {
        const feed = await handleRssProxy({ sql, cache: rssCache, fetcher }, { rssUrl });
        if (!feed.ok) return feed;
        const bytes = new Uint8Array(await feed.arrayBuffer());
        // A cache hit fetches nothing, so it holds no reservation, and /proxy/rss/ does not parse on a hit.
        await holdAtLeast(bytes.length * FEED_FACTOR);
        const text = new TextDecoder().decode(bytes);
        try {
          return Response.json(rss.parseEpisodes(text, rss.parse(text, rssUrl).channel_id));
        } catch (e) {
          const msg = `Expected the feed at ${rssUrl} to parse to episodes, received: ${e instanceof Error ? e.message : e}`;
          console.error(`episodes: ${JSON.stringify(msg)}`);
          return new Response(msg, { status: 500 });
        }
      });
    }
    if (pathname.startsWith("/proxy/thumb/")) {
      return withSlot(THUMB_FACTOR, ({ fetcher, reservePixels }) =>
        handleThumbProxy({ cache: thumbCache, fetcher, reservePixels }, {
          thumbUrl: path.slice("/proxy/thumb/".length),
        }));
    }
    // A channel page is /{percent-encoded feed URL}. serveDir would answer it 301, because the decoded path holds "//".
    if (pathname === "/" || pathname === "/index.html" || /^\/https?(%3A|:)/i.test(pathname)) return page(req);
    // No file name in public/ passes 255 bytes, and a longer one makes Deno's stat throw, which serveDir turns into a 500.
    if (path.split("/").some((seg) => new TextEncoder().encode(seg).length > 255)) return new Response("Not Found", { status: 404 });
    const linked = files.find(([name]) => name === pathname);
    if (linked && pathname in LINKED && searchParams.get("v") === VERSION && (req.method === "GET" || req.method === "HEAD")) {
      return new Response(linked[1], {
        headers: { "content-type": LINKED[pathname as keyof typeof LINKED], "cache-control": "public, max-age=31536000, immutable" },
      });
    }
    const res = await serveDir(req, { fsRoot: PUBLIC, quiet: true });
    if (res.ok || res.status === 304) res.headers.set("cache-control", "public, max-age=3600");
    // Elm pushes paths like /remix and /history, so a missing path without a file extension is an app route.
    if (res.status === 404 && !pathname.split("/").pop()!.includes(".")) return page(req);
    return res;
  },
} satisfies Deno.ServeDefaultExport;
