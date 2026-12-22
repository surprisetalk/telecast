import * as rss from "../../_shared/rss.ts";
import type { Cache } from "../../_shared/cache.ts";
import { readCapped } from "../../_shared/body.ts";
import type { Sql } from "../../search.ts";
import { resolveYoutubeFeedUrl } from "../../_shared/youtube.ts";
import { BUSY } from "../../_shared/budget.ts";

const CACHE_TTL_MS = 60 * 60 * 1000;
const FETCH_TIMEOUT_MS = 15_000;
// NOTE: A failed upstream feed answers 500, not 502. Cloudflare replaces an origin's 502 or 504 with its own page, "error code: 502",
// so the visitor loses the message. Alternative: answer 502. It keeps the HTTP meaning, but every visitor reads Cloudflare's page.

export async function handleRssProxy(
  deps: { sql: Sql; cache: Cache; fetcher: typeof fetch },
  input: { rssUrl: string },
): Promise<Response> {
  const { sql, cache, fetcher } = deps;
  const rawUrl = input.rssUrl;
  // Deno's fetch reads file: and data: URLs, so anything but http and https could leak local files.
  if (!/^https?:$/.test(URL.parse(rawUrl)?.protocol ?? "")) {
    return new Response(`Expected an http or https URL, received ${rawUrl}. Encode the URL with encodeURIComponent.`, { status: 400 });
  }
  const resolvedKey = `resolved2:${rawUrl}`;
  const cachedResolved = await cache.get(resolvedKey);
  let rssUrl: string;
  if (cachedResolved) {
    rssUrl = new TextDecoder().decode(cachedResolved.bytes);
  } else {
    let resolved: { url: string } | { error: string };
    try {
      resolved = await resolveYoutubeFeedUrl(rawUrl, fetcher);
    } catch (err) {
      const msg = err instanceof Error ? err.message : String(err);
      return new Response(`Resolver threw for ${rawUrl}: ${msg}`, { status: 500 });
    }
    if ("error" in resolved) return new Response(resolved.error, { status: 400 });
    rssUrl = resolved.url;
  }
  const cached = await cache.get(rssUrl);
  const cachedText = cached ? new TextDecoder().decode(cached.bytes) : null;
  const cachedAge = cached ? Date.now() - cached.at.getTime() : Infinity;
  if (cachedText && cachedAge < CACHE_TTL_MS) {
    return new Response(cachedText, { headers: { "content-type": "application/xml" } });
  }
  const stale = (reason: string): Response => {
    console.error(`rss proxy: serving stale ${JSON.stringify(rssUrl)}: ${JSON.stringify(reason)}`);
    return new Response(cachedText!, { headers: { "content-type": "application/xml" } });
  };
  const networkError = (err: unknown): Response => {
    // withSlot answers 503 and logs one busy: line, so a stale copy is neither served nor logged.
    if (err === BUSY) throw err;
    const msg = err instanceof DOMException && err.name === "TimeoutError"
      ? `Timed out after ${FETCH_TIMEOUT_MS} ms fetching ${rssUrl}`
      : err instanceof Error
      ? err.message
      : String(err);
    if (cachedText) return stale(msg);
    return new Response(`Network error fetching ${rssUrl} (raw input: ${rawUrl}): ${msg}`, { status: 500 });
  };
  let fetchResponse: Response;
  try {
    fetchResponse = await fetcher(rssUrl, { signal: AbortSignal.timeout(FETCH_TIMEOUT_MS) });
  } catch (err) {
    return networkError(err);
  }
  if (!fetchResponse.ok) {
    const status = `HTTP ${fetchResponse.status} ${fetchResponse.statusText}`.trim();
    if (cachedText) return stale(status);
    return new Response(`Upstream feed fetch failed for ${rssUrl} (raw input: ${rawUrl}): ${status}`, { status: 500 });
  }
  let bytes: Uint8Array | null;
  try {
    bytes = await readCapped(fetchResponse, rss.MAX_FEED_MB * 1e6);
  } catch (err) {
    return networkError(err);
  }
  if (!bytes) {
    const tooBig = `Feed at ${rssUrl} is larger than ${rss.MAX_FEED_MB} MB. Expected a feed under ${rss.MAX_FEED_MB} MB.`;
    if (cachedText) return stale(tooBig);
    return new Response(tooBig, { status: 500 });
  }
  const text = new TextDecoder().decode(bytes);
  // RSS 1.0 roots carry a prefix: <rdf:RDF>.
  if (!/<(feed|rss|RDF|rdf:RDF)[\s>]/.test(text)) {
    if (cachedText) return stale("missing <rss>, <feed>, or <RDF> root element");
    const snippet = text.slice(0, 200).replace(/\s+/g, " ").trim();
    return new Response(
      `Not a valid feed at ${rssUrl} (raw input: ${rawUrl}): missing <rss>, <feed>, or <RDF> root element. First 200 chars: ${snippet}`,
      { status: 400 },
    );
  }
  let channel: ReturnType<typeof rss.parse>;
  try {
    channel = rss.parse(text, rssUrl);
  } catch (err) {
    return new Response(
      `Expected a parseable feed at ${rssUrl} (raw input: ${rawUrl}), received a parse error: ${err instanceof Error ? err.message : err}`,
      { status: 500 },
    );
  }
  // channel_id comes from <link>, and the channel table needs title. A feed without an https <link> or a <title> parses to null for
  // website or title. Without this check, every link-less feed shares one channel_id.
  for (const [column, element] of [["website", "<link>"], ["title", "<title>"]] as const) {
    if (!channel[column]) {
      return new Response(
        `Expected feed at ${rssUrl} (raw input: ${rawUrl}) to have a channel ${element}, received none. Fix the feed, or skip this URL.`,
        { status: 500 },
      );
    }
  }
  // NOTE: Only the stored feed URL updates a row, because channel_id comes from the feed's own <link>, which any feed can copy.
  // Alternative: update from any URL. A visitor's feed could then rewrite another channel's title and thumb.
  await sql`
    insert into channel ${sql(channel)}
    on conflict (channel_id) do update
    set
      title = excluded.title,
      description = excluded.description,
      thumb = excluded.thumb,
      tags = CASE
        WHEN excluded.tags IS NOT NULL
        THEN (SELECT array_agg(DISTINCT t) FROM unnest(coalesce(channel.tags, '{}') || excluded.tags) AS t)
        ELSE channel.tags
      END
    where channel.rss = excluded.rss
  `;
  await cache.put(rssUrl, text);
  if (rssUrl !== rawUrl) await cache.put(resolvedKey, rssUrl);
  return new Response(text, {
    headers: { "content-type": "application/xml" },
  });
}
