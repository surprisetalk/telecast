// Integration tests for the feed parser and the server's handlers.
// Run: deno test -A functions/test.ts
//
// Includes a fake fetch and a real Postgres from pgtemp. Caches are real temp dirs.

import { assert, assertEquals, assertExists, assertNotEquals, assertRejects, assertStringIncludes, assertThrows } from "@std/assert";

import {
  findEpisodeThumbnail,
  generateEpisodeId,
  httpsUrl,
  parse,
  parseCategories,
  parseDate,
  parseDuration,
  parseEpisodes,
  parseExplicit,
  sanitizeText,
} from "./_shared/rss.ts";
import { handleSearch } from "./search.ts";
import { handleRssProxy } from "./proxy/rss/[[path]].ts";
import { handleThumbProxy, transformYouTubeThumb } from "./proxy/thumb/[[path]].ts";
import { type Cache, diskCache, sweep } from "./_shared/cache.ts";
import sharp from "sharp";
import { pgtemp } from "@surprisetalk/pgtemp";
import { pg_trgm } from "@electric-sql/pglite/contrib/pg_trgm";

// ==================================================================
// Fixtures
// ==================================================================

// REVIEW: One pgtemp boots once for the file. Each test empties the tables with delete (episodes cascade). Alternative: pg.reset() restores the db.sql schema exactly, but one call takes about 2 s here (delete from channel takes about 50 ms).
const pg = await pgtemp({ extensions: { pg_trgm }, setup: await Deno.readTextFile(new URL("../db.sql", import.meta.url)) });

// REVIEW: The last finished dbTest closes pgtemp, so any test order works (--shuffle). Deno has no afterAll, and a top-level `await using` disposes before any test runs. Alternative: wrap all tests in one parent test with steps. It re-indents the file and loses per-test names in the summary. A --filter run never closes pgtemp, and Deno reports the leak.
let dbTestsLeft = 0;
function dbTest(name: string, fn: () => Promise<void>) {
  dbTestsLeft++;
  Deno.test(name, async () => {
    try {
      await fn();
    } finally {
      if (--dbTestsLeft === 0) await pg.close();
    }
  });
}

async function freshSql() {
  await pg.sql`delete from channel`;
  return pg.sql;
}

async function insertChannel(sql: typeof pg.sql, c: { id: string; title: string; quality: number; tags?: string[]; latest?: string }) {
  await sql`
    insert into channel (channel_id, rss, title, quality, tags, latest_episode_at)
    values (${c.id}, ${"https://" + c.id}, ${c.title}, ${c.quality}, ${c.tags ?? null}, ${c.latest ?? null})
  `;
}

// Each cache nests under one root per run, and the root goes at exit, pass or fail. Deno has no afterAll.
const tmpRoot = await Deno.makeTempDir({ prefix: "telecast-test-" });
globalThis.addEventListener("unload", () => Deno.removeSync(tmpRoot, { recursive: true }));

async function tempCache(): Promise<Cache & { dir: string }> {
  const dir = await Deno.makeTempDir({ dir: tmpRoot });
  return { ...(await diskCache(dir)), dir };
}

// Back-dates every cached file, so the handler sees it as written `ms` ago.
async function age(dir: string, ms: number) {
  const t = new Date(Date.now() - ms);
  for await (const e of Deno.readDir(dir)) await Deno.utime(`${dir}/${e.name}`, t, t);
}

async function captureConsoleError<T>(fn: () => Promise<T>): Promise<{ result: T; logs: string[] }> {
  const logs: string[] = [];
  const orig = console.error;
  console.error = (...args: unknown[]) => {
    logs.push(args.map(String).join(" "));
  };
  try {
    const result = await fn();
    return { result, logs };
  } finally {
    console.error = orig;
  }
}

type MockFetchRoute = Response | (() => Response) | (() => Promise<Response>);
type TaggedFetch = typeof fetch & { calls: string[] };

function mockFetch(routes: Record<string, MockFetchRoute>): TaggedFetch {
  const calls: string[] = [];
  const fn = async (input: Request | URL | string): Promise<Response> => {
    const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
    calls.push(url);
    const route = routes[url];
    if (route === undefined) {
      throw new Error(`mockFetch: no mock route for URL ${url}. known routes: ${Object.keys(routes).join(", ")}`);
    }
    if (typeof route === "function") {
      return await route();
    }
    return route.clone();
  };
  const tagged = fn as unknown as TaggedFetch;
  tagged.calls = calls;
  return tagged;
}

// ==================================================================
// Fixtures (inlined XML/HTML)
// ==================================================================

const PODCAST_ITUNES_XML = `<?xml version="1.0" encoding="UTF-8"?>
<rss version="2.0" xmlns:itunes="http://www.itunes.com/dtds/podcast-1.0.dtd">
  <channel>
    <title>Test Podcast &amp; Friends</title>
    <link>https://example.com/podcast</link>
    <description>A test podcast with &lt;b&gt;HTML&lt;/b&gt; tags</description>
    <language>en-us</language>
    <itunes:author>Jane Doe</itunes:author>
    <itunes:explicit>yes</itunes:explicit>
    <itunes:category text="Technology">
      <itunes:category text="Podcasting"/>
    </itunes:category>
    <itunes:image href="https://example.com/podcast.jpg"/>
    <itunes:image href="https://example.com/second.jpg"/>
    <item>
      <title>Episode 1: The Beginning</title>
      <guid>ep1-guid</guid>
      <description>First episode description</description>
      <pubDate>Mon, 01 Jan 2024 12:00:00 GMT</pubDate>
      <itunes:duration>01:02:03</itunes:duration>
      <itunes:season>1</itunes:season>
      <itunes:episode>1</itunes:episode>
      <itunes:explicit>no</itunes:explicit>
      <enclosure url="https://example.com/ep1.mp3" length="12345" type="audio/mpeg"/>
    </item>
    <item>
      <title>Episode 2</title>
      <guid>ep2-guid</guid>
      <pubDate>Tue, 02 Jan 2024 12:00:00 GMT</pubDate>
      <itunes:duration>45:30</itunes:duration>
      <enclosure url="https://example.com/ep2.mp3" length="54321" type="audio/mpeg"/>
      <enclosure url="https://example.com/ep2.ogg" length="1" type="audio/ogg"/>
    </item>
  </channel>
</rss>`;

const ATOM_XML = `<?xml version="1.0" encoding="UTF-8"?>
<feed xmlns="http://www.w3.org/2005/Atom" xmlns:media="http://search.yahoo.com/mrss/">
  <title>Atom Test Feed</title>
  <subtitle>A sample Atom feed</subtitle>
  <link rel="alternate" href="https://atom.example.com/"/>
  <link rel="self" href="https://atom.example.com/feed.xml"/>
  <author><name>Atom Author</name></author>
  <icon>https://atom.example.com/icon.png</icon>
  <entry>
    <title>First Atom Entry</title>
    <id>atom-entry-1</id>
    <published>2024-01-01T00:00:00Z</published>
    <link href="https://atom.example.com/1"/>
    <summary>Summary of first entry</summary>
    <media:thumbnail url="https://atom.example.com/thumb1.jpg"/>
  </entry>
  <entry>
    <title>Second Atom Entry</title>
    <id>atom-entry-2</id>
    <published>2024-01-02T00:00:00Z</published>
    <link href="https://atom.example.com/2"/>
  </entry>
</feed>`;

const YOUTUBE_XML = `<?xml version="1.0" encoding="UTF-8"?>
<feed xmlns:yt="http://www.youtube.com/xml/schemas/2015" xmlns:media="http://search.yahoo.com/mrss/" xmlns="http://www.w3.org/2005/Atom">
  <title>Test YouTube Channel</title>
  <yt:channelId>UCtestchannelid12345</yt:channelId>
  <author>
    <name>YT Author</name>
    <uri>https://www.youtube.com/channel/UCtestchannelid12345</uri>
  </author>
  <entry>
    <id>yt:video:abc123</id>
    <yt:videoId>abc123</yt:videoId>
    <title>YouTube Video 1</title>
    <published>2024-01-01T00:00:00Z</published>
    <link rel="alternate" href="https://www.youtube.com/watch?v=abc123"/>
    <media:group>
      <media:description>First YT video</media:description>
      <media:thumbnail url="https://i.ytimg.com/vi/abc123/hqdefault.jpg"/>
    </media:group>
  </entry>
  <entry>
    <id>yt:video:def456</id>
    <yt:videoId>def456</yt:videoId>
    <title>YouTube Video 2</title>
    <published>2024-01-02T00:00:00Z</published>
    <link rel="alternate" href="https://www.youtube.com/watch?v=def456"/>
    <media:group>
      <media:description>Second YT video</media:description>
      <media:thumbnail url="https://i.ytimg.com/vi/def456/hqdefault.jpg"/>
    </media:group>
  </entry>
</feed>`;

const RDF_XML = `<?xml version="1.0" encoding="UTF-8"?>
<RDF xmlns="http://purl.org/rss/1.0/" xmlns:dc="http://purl.org/dc/elements/1.1/">
  <channel>
    <title>RDF Test Feed</title>
    <link>https://rdf.example.com/</link>
    <description>Old school RSS 1.0</description>
    <dc:creator>RDF Author</dc:creator>
    <dc:language>en</dc:language>
  </channel>
  <item>
    <title>RDF Item 1</title>
    <link>https://rdf.example.com/1</link>
    <description>First RDF item</description>
  </item>
  <item>
    <title>RDF Item 2</title>
    <link>https://rdf.example.com/2</link>
    <description>Second RDF item</description>
  </item>
</RDF>`;

const HTML_NOT_A_FEED = `<!DOCTYPE html>
<html>
  <head><title>Not a feed</title></head>
  <body><h1>This is an HTML page, not RSS.</h1></body>
</html>`;

// ==================================================================
// Parser unit tests (functions/_shared/rss.ts)
// ==================================================================

Deno.test("sanitizeText", () => {
  const rows: { name: string; input: unknown; expected: string | null }[] = [
    { name: "strips tags", input: "<p>Hello <b>world</b></p>", expected: "Hello world" },
    { name: "basic named entities", input: "A &amp; B &lt;C&gt; &quot;D&quot; &#39;E&#39;", expected: `A & B <C> "D" 'E'` },
    { name: "nbsp and dashes", input: "&nbsp;&ndash;&mdash;", expected: "–—" },
    { name: "curly quotes", input: "&lsquo;x&rsquo; &ldquo;y&rdquo;", expected: "‘x’ “y”" },
    { name: "symbols", input: "&hellip;&copy;&reg;&trade;", expected: "…©®™" },
    { name: "numeric and hex entities", input: "&#123;&#x41;", expected: "{A" },
    { name: "names without semicolon stay literal", input: "?a=1&section=2&para=1&copy 2020", expected: "?a=1&section=2&para=1&copy 2020" },
    { name: "CDATA-shaped object", input: { "#text": "hello from CDATA" }, expected: "hello from CDATA" },
    { name: "first element of array", input: ["one", "two"], expected: "one" },
    { name: "collapses whitespace", input: "  a\t\tb\n\nc  ", expected: "a b c" },
    { name: "null", input: null, expected: null },
    { name: "undefined", input: undefined, expected: null },
    { name: "empty string", input: "", expected: null },
    { name: "blank string", input: "   ", expected: null },
    { name: "attributes and no text", input: { "@_type": "html" }, expected: null },
  ];
  for (const { name, input, expected } of rows) assertEquals(sanitizeText(input), expected, name);
  assertThrows(() => sanitizeText("a &#99999999; b"), Error, "Numeric entity &#99999999; is out of range");
  assertThrows(() => sanitizeText("&#x110000;"), Error, "Numeric entity &#x110000; is out of range");
  assertThrows(() => sanitizeText("&#12<b></b>3456789;"), Error, "Numeric entity &#123456789; is out of range");
});

Deno.test("parseDuration", () => {
  const rows: { name: string; input: unknown; expected: number | null }[] = [
    { name: "HH:MM:SS", input: "01:02:03", expected: 3723 },
    { name: "MM:SS", input: "45:30", expected: 2730 },
    { name: "seconds only", input: "90", expected: 90 },
    { name: "garbage", input: "garbage", expected: null },
    { name: "non-numeric part", input: "1:XX:3", expected: null },
    { name: "4 parts (adversarial)", input: "1:2:3:4", expected: null },
    { name: "null", input: null, expected: null },
    { name: "undefined", input: undefined, expected: null },
  ];
  for (const { name, input, expected } of rows) assertEquals(parseDuration(input), expected, name);
});

Deno.test("parseExplicit", () => {
  const rows: { name: string; input: unknown; expected: boolean | null }[] = [
    { name: "yes", input: "yes", expected: true },
    { name: "Yes", input: "Yes", expected: true },
    { name: "true", input: "true", expected: true },
    { name: "True", input: "True", expected: true },
    { name: "explicit", input: "explicit", expected: true },
    { name: "no", input: "no", expected: false },
    { name: "false", input: "false", expected: false },
    { name: "empty string", input: "", expected: false },
    { name: "undefined", input: undefined, expected: null },
    { name: "null", input: null, expected: null },
  ];
  for (const { name, input, expected } of rows) assertEquals(parseExplicit(input), expected, name);
});

Deno.test("parseCategories", () => {
  const rows: { name: string; input: unknown; expected: string[] | null }[] = [
    { name: "single category", input: { "@_text": "Technology" }, expected: ["Technology"] },
    { name: "array of categories", input: [{ "@_text": "News" }, { "@_text": "Politics" }], expected: ["News", "Politics"] },
    {
      name: "nested itunes:category subcategories",
      input: { "@_text": "Technology", "itunes:category": { "@_text": "Podcasting" } },
      expected: ["Technology", "Podcasting"],
    },
    { name: "null", input: null, expected: null },
    { name: "undefined", input: undefined, expected: null },
  ];
  for (const { name, input, expected } of rows) assertEquals(parseCategories(input), expected, name);
});

Deno.test("parseDate", () => {
  const rows: { name: string; input: unknown; expected: string | null }[] = [
    { name: "ISO string", input: "2024-01-15T12:30:45Z", expected: "2024-01-15T12:30:45.000Z" },
    { name: "RFC 2822 string", input: "Mon, 15 Jan 2024 12:30:45 GMT", expected: "2024-01-15T12:30:45.000Z" },
    { name: "invalid string does not throw", input: "not a date", expected: null },
    { name: "bare digits are no date", input: "0", expected: null },
    { name: "null", input: null, expected: null },
    { name: "undefined", input: undefined, expected: null },
  ];
  for (const { name, input, expected } of rows) assertEquals(parseDate(input)?.toISOString() ?? null, expected, name);
});

Deno.test("generateEpisodeId", () => {
  const rows: { name: string; input: object; other: object; equal: boolean }[] = [
    { name: "different guids differ", input: { guid: "one" }, other: { guid: "two" }, equal: false },
    { name: "guid preferred over id and link", input: { guid: "g" }, other: { guid: "g", id: "i", link: "l" }, equal: true },
  ];
  for (const { name, input, other, equal } of rows) {
    assertEquals(generateEpisodeId(input) === generateEpisodeId(other), equal, name);
  }
  assertEquals(
    generateEpisodeId({ guid: { "#text": "g", "@_isPermaLink": "false" } }),
    generateEpisodeId({ guid: "g" }),
    "guid #text is the key",
  );
});

Deno.test("findEpisodeThumbnail", () => {
  const rows: { name: string; input: object; expected: string | null }[] = [
    { name: "itunes:image", input: { "itunes:image": { "@_href": "https://x/1.jpg" } }, expected: "https://x/1.jpg" },
    { name: "media:thumbnail", input: { "media:thumbnail": { "@_url": "https://x/2.jpg" } }, expected: "https://x/2.jpg" },
    {
      name: "repeated itunes:image",
      input: { "itunes:image": [{ "@_href": "https://x/5.jpg" }, { "@_href": "https://x/6.jpg" }] },
      expected: "https://x/5.jpg",
    },
    {
      name: "repeated media:thumbnail",
      input: { "media:thumbnail": [{ "@_url": "https://x/7.jpg" }, { "@_url": "https://x/8.jpg" }] },
      expected: "https://x/7.jpg",
    },
    {
      name: "media:content with medium=image",
      input: { "media:content": [{ "@_medium": "image", "@_url": "https://x/3.jpg" }] },
      expected: "https://x/3.jpg",
    },
    {
      name: "image enclosure",
      input: { enclosure: { "@_type": "image/jpeg", "@_url": "https://x/4.jpg" } },
      expected: "https://x/4.jpg",
    },
    { name: "none", input: { title: "no image" }, expected: null },
  ];
  for (const { name, input, expected } of rows) assertEquals(findEpisodeThumbnail(input), expected, name);
});

Deno.test("httpsUrl", () => {
  const rows: { name: string; input: string | null | undefined; expected: string | null }[] = [
    { name: "https passes through", input: "https://example.com/x", expected: "https://example.com/x" },
    { name: "http rewritten", input: "http://example.com/x", expected: "https://example.com/x" },
    { name: "protocol-relative", input: "//example.com/x", expected: "https://example.com/x" },
    { name: "garbage", input: "not-a-url", expected: null },
    { name: "empty", input: "", expected: null },
    { name: "null", input: null, expected: null },
    { name: "undefined", input: undefined, expected: null },
    { name: "uppercase HTTPS", input: "HTTPS://memorizing.libsyn.com/rss", expected: "https://memorizing.libsyn.com/rss" },
    { name: "mixed-case Http", input: "Http://example.com/feed", expected: "https://example.com/feed" },
    { name: "surrounding whitespace", input: "  https://example.com ", expected: "https://example.com" },
  ];
  for (const { name, input, expected } of rows) assertEquals(httpsUrl(input), expected, name);
});

Deno.test("parse: RSS 2.0 podcast", () => {
  // The channel has two <itunes:image>s. The first one wins.
  const channel = parse(PODCAST_ITUNES_XML, "https://feed.example.com/");
  assertEquals(channel.title, "Test Podcast & Friends");
  assertEquals(channel.description, "A test podcast with HTML tags");
  assertEquals(channel.author, "Jane Doe");
  assertEquals(channel.language, "en-us");
  assertEquals(channel.explicit, true);
  assertEquals(channel.thumb, "https://example.com/podcast.jpg");
  const thumbs = `<media:thumbnail url="https://x/7.jpg"/><media:thumbnail url="https://x/8.jpg"/>`;
  const rows = [
    ["rss, repeated media:thumbnail", `<rss><channel><link>https://a.example/</link>${thumbs}</channel></rss>`],
    ["atom, repeated media:thumbnail", `<feed><link href="https://a.example/"/>${thumbs}</feed>`],
    [
      "rss, repeated image",
      `<rss><channel><link>https://a.example/</link><image><url>https://x/7.jpg</url></image><image><url>https://x/8.jpg</url></image></channel></rss>`,
    ],
  ];
  for (const [name, xml] of rows) assertEquals(parse(xml, "https://feed.example.com/").thumb, "https://x/7.jpg", name);
  assertEquals(channel.categories, ["Technology", "Podcasting"]);
  assertEquals(channel.website, "https://example.com/podcast");
});

Deno.test("parse: Atom feed", () => {
  const channel = parse(ATOM_XML, "https://feed.example.com/");
  assertEquals(channel.title, "Atom Test Feed");
  assertEquals(channel.description, "A sample Atom feed");
  assertEquals(channel.author, "Atom Author");
  assertEquals(channel.website, "https://atom.example.com/");
  assertEquals(channel.thumb, "https://atom.example.com/icon.png");
});

Deno.test("parse: YouTube feed", () => {
  const channel = parse(YOUTUBE_XML, "https://feed.example.com/");
  assertEquals(channel.title, "Test YouTube Channel");
  assertEquals(channel.author, "YT Author");
  assertEquals(channel.tags, ["youtube"]);
  assertEquals(channel.thumb, "https://i.ytimg.com/vi/abc123/hqdefault.jpg");
});

Deno.test("parse: channel-form, playlist-form, and entry-level yt:channelId give one channel_id", () => {
  const rows = [
    { name: "channel-form", xml: YOUTUBE_XML },
    {
      name: "playlist-form",
      xml: YOUTUBE_XML.replace(
        "<yt:channelId>UCtestchannelid12345</yt:channelId>",
        "<yt:playlistId>UULFtestchannelid12345</yt:playlistId>",
      ),
    },
    {
      name: "entry-level",
      xml:
        `<?xml version="1.0"?><feed xmlns:yt="http://www.youtube.com/xml/schemas/2015" xmlns="http://www.w3.org/2005/Atom"><title>x</title><entry><id>1</id><yt:videoId>v</yt:videoId><yt:channelId>UCtestchannelid12345</yt:channelId><title>t</title><link rel="alternate" href="https://y"/><published>2026-01-01T00:00:00Z</published></entry></feed>`,
    },
  ];
  for (const { name, xml } of rows) {
    assertEquals(parse(xml, "https://feed.example.com/").channel_id, "youtube.com/channel/UCtestchannelid12345", name);
  }
});

Deno.test("parse: RDF / RSS 1.0 feed", () => {
  const channel = parse(RDF_XML, "https://feed.example.com/");
  assertEquals(channel.title, "RDF Test Feed");
  assertEquals(channel.author, "RDF Author");
  assertEquals(channel.language, "en");
  assertEquals(channel.website, "https://rdf.example.com/");
});

Deno.test("parse: a channel with two <link>s takes the page link and keeps the one-link channel_id", () => {
  const page = "https://a.example/show";
  const self = `<link xmlns="http://www.w3.org/2005/Atom" rel="self" href="https://feed.example.com/"/>`;
  const rows = [
    ["rss, one link", `<rss><channel><link>${page}</link></channel></rss>`],
    ["rss, two text links", `<rss><channel><link>${page}</link><link>https://b.example/</link></channel></rss>`],
    ["rss, atom self link first", `<rss><channel>${self}<link>${page}</link></channel></rss>`],
    ["rdf, two text links", `<RDF><channel><link>${page}</link><link>https://b.example/</link></channel></RDF>`],
  ];
  for (const [name, xml] of rows) {
    const c = parse(xml, "https://feed.example.com/");
    assertEquals([c.website, c.channel_id], [page, "a.example/show"], name);
  }
});

Deno.test("parse: a feed with no root, or no element that holds its link, throws naming the element", () => {
  const rows = [
    [HTML_NOT_A_FEED, "Expected a root <rss>, <feed>, or <RDF> element, received <html>."],
    ["", "Expected a root <rss>, <feed>, or <RDF> element, received none."],
    [`<rss version="2.0"></rss>`, "Expected <rss> to have a <channel> element, received none."],
    [`<rss version="2.0"><channel/></rss>`, `Expected <rss> to have a <channel> element, received "".`],
    [`<RDF><item><title>x</title></item></RDF>`, "Expected <RDF> to have a <channel> element, received none."],
    [`<feed><title>x</title></feed>`, "Expected <feed> to have a <link>, received none."],
    [`<feed>text</feed>`, "Expected <feed> to have a <link>, received none."],
  ];
  for (const [xml, message] of rows) assertThrows(() => parse(xml, "https://feed.example.com/"), Error, message);
});

// refresh upserts episodes on episode_id, so a changed id writes a second row for the same episode.
Deno.test("parseEpisodes: an <item> that holds only text keeps the episode_id that stored episodes carry", () => {
  const xml = `<rss><channel><link>https://a.example/</link><title>t</title><item/><item>just text</item></channel></rss>`;
  assertEquals(parseEpisodes(xml, "c").map((e) => e.episode_id), ["16jwoz", "16jwoz"]);
});

Deno.test("parseEpisodes: text that looks like a number stays as written", () => {
  const xml = `<rss><channel><link>https://a.example/</link>
    <item><guid>0123</guid><title>007</title></item><item><guid>123</guid><title>0x1F</title></item></channel></rss>`;
  const [a, b] = parseEpisodes(xml, "c");
  assertEquals([a?.title, b?.title], ["007", "0x1F"]);
  assertNotEquals(a?.episode_id, b?.episode_id);
});

Deno.test("parseEpisodes: an Atom entry with several <link>s keeps its alternate link, as Blogger and WordPress write them", () => {
  const xml = `<feed><title>t</title><link href="https://b.example/"/>
    <entry><title>A</title><link rel="replies" href="https://b.example/a#comments"/><link rel="alternate" href="https://b.example/a"/></entry>
    <entry><title>B</title><link href="https://b.example/b"/><link rel="self" href="https://b.example/feeds/b"/></entry></feed>`;
  assertEquals(parseEpisodes(xml, "c").map((e) => e.link), ["https://b.example/a", "https://b.example/b"]);
});

Deno.test("parseEpisodes: RSS 2.0 podcast extracts all items", () => {
  // Episode 2 has two <enclosure>s. The first one wins.
  const episodes = parseEpisodes(PODCAST_ITUNES_XML, "test-podcast");
  assertEquals(episodes.length, 2);
  assertEquals(episodes[0]?.title, "Episode 1: The Beginning");
  assertEquals(episodes[0]?.channel_id, "test-podcast");
  assertEquals(episodes[0]?.duration_seconds, 3723);
  assertEquals(episodes[0]?.season, 1);
  assertEquals(episodes[0]?.episode, 1);
  assertEquals(episodes[0]?.explicit, false);
  assertEquals(episodes[0]?.src, "https://example.com/ep1.mp3");
  assertEquals(episodes[0]?.src_type, "audio/mpeg");
  assertEquals(episodes[0]?.src_size_bytes, 12345);
  assertExists(episodes[0]?.published_at);
  assertEquals(episodes[1]?.duration_seconds, 2730);
  assertEquals(episodes[1]?.src, "https://example.com/ep2.mp3");
});

Deno.test("parseEpisodes: Atom extracts entries", () => {
  const episodes = parseEpisodes(ATOM_XML, "atom-ch");
  assertEquals(episodes.length, 2);
  assertEquals(episodes[0]?.title, "First Atom Entry");
  assertEquals(episodes[0]?.thumb, "https://atom.example.com/thumb1.jpg");
  assertEquals(episodes[0]?.link, "https://atom.example.com/1");
});

Deno.test("parseEpisodes: YouTube feed uses yt:videoId as episode_id", () => {
  const episodes = parseEpisodes(YOUTUBE_XML, "yt-ch");
  assertEquals(episodes.length, 2);
  assertEquals(episodes[0]?.episode_id, "abc123");
  assertEquals(episodes[1]?.episode_id, "def456");
  assertEquals(episodes[0]?.thumb, "https://i.ytimg.com/vi/abc123/hqdefault.jpg");
  assertEquals(episodes[0]?.src, null); // YouTube has no direct media URL
});

Deno.test("parseEpisodes: RDF extracts items", () => {
  const episodes = parseEpisodes(RDF_XML, "rdf-ch");
  assertEquals(episodes.length, 2);
  assertEquals(episodes[0]?.title, "RDF Item 1");
});

Deno.test("parseEpisodes: caps at 50 items, and an item with no title is 'Untitled'", () => {
  const xml = `<rss><channel><link>https://big.example.com/</link>${
    Array.from({ length: 100 }, (_, i) => `<item><guid>${i}</guid></item>`).join("")
  }</channel></rss>`;
  const eps = parseEpisodes(xml, "big-ch");
  assertEquals([eps.length, eps[0]?.title], [50, "Untitled"]);
});

// ==================================================================
// Handler integration tests — handleSearch (real Postgres)
// ==================================================================

const ids = (body: { channel_id: string }[]) => body.map((r) => r.channel_id);

dbTest("handleSearch: text search returns matching channels at or above the quality threshold, with episode thumb", async () => {
  const sql = await freshSql();
  await insertChannel(sql, { id: "a.com/rust", title: "Rust Weekly", quality: 80 });
  await insertChannel(sql, { id: "b.com/edge", title: "Rust Edge", quality: 10 });
  await insertChannel(sql, { id: "c.com/low", title: "Rust Low", quality: 9 });
  await insertChannel(sql, { id: "d.com/cook", title: "Cooking Show", quality: 90 });
  await sql`insert into episode (channel_id, episode_id, title, thumb, published_at) values
    ('a.com/rust', 'e1', 'New', 'https://a.com/new.jpg', '2026-02-01'),
    ('a.com/rust', 'e2', 'Old', 'https://a.com/old.jpg', '2026-01-01'),
    ('a.com/rust', 'e3', 'Newest without art', null, '2026-03-01')`;
  const res = await handleSearch({ sql }, { query: "rust" });
  assertEquals(res.status, 200);
  assertEquals(res.headers.get("Content-Type"), "application/json");
  const body = await res.json();
  assertEquals(ids(body), ["a.com/rust", "b.com/edge"]);
  assertEquals(body[0].episode_thumb, "https://a.com/new.jpg");
  assertEquals(body[1].episode_thumb, null);
});

dbTest("handleSearch: text search also matches a typo by trigram and a keyword with no title match", async () => {
  const sql = await freshSql();
  await insertChannel(sql, { id: "a.com/cook", title: "Cooking", quality: 50 });
  await insertChannel(sql, { id: "b.com/kw", title: "Plain", quality: 50 });
  await sql`update channel set keywords = to_tsvector('simple', 'zebra') where channel_id = 'b.com/kw'`;
  const search = async (q: string) => ids(await (await handleSearch({ sql }, { query: q })).json());
  assertEquals(await search("cookng"), ["a.com/cook"]);
  assertEquals(await search("zebra"), ["b.com/kw"]);
});

dbTest("handleSearch: episode thumb skips #shorts unless only shorts exist", async () => {
  const sql = await freshSql();
  await insertChannel(sql, { id: "a.com/mix", title: "Mixed Rust", quality: 50 });
  await insertChannel(sql, { id: "b.com/shorts", title: "Shorts Rust", quality: 50 });
  await insertChannel(sql, { id: "c.com/desc", title: "Desc Rust", quality: 50 });
  await insertChannel(sql, { id: "d.com/link", title: "Link Rust", quality: 50 });
  await insertChannel(sql, { id: "e.com/singular", title: "Singular Rust", quality: 50 });
  // Each channel marks its newer short differently: title, description, link, singular tag.
  await sql`insert into episode (channel_id, episode_id, title, description, link, thumb, published_at) values
    ('a.com/mix', 'e1', 'Clip #shorts', null, null, 'https://a.com/short.jpg', '2026-02-01'),
    ('a.com/mix', 'e2', 'Full show', null, null, 'https://a.com/full.jpg', '2026-01-01'),
    ('b.com/shorts', 'e1', 'Clip #shorts', null, null, 'https://b.com/short.jpg', '2026-02-01'),
    ('c.com/desc', 'e1', 'Clip', 'watch #Shorts now', null, 'https://c.com/short.jpg', '2026-02-01'),
    ('c.com/desc', 'e2', 'Full show', null, null, 'https://c.com/full.jpg', '2026-01-01'),
    ('c.com/desc', 'e3', 'Clip', 'a #short one', null, 'https://c.com/short2.jpg', '2026-02-02'),
    ('d.com/link', 'e1', 'Clip', null, 'https://youtube.com/shorts/x', 'https://d.com/short.jpg', '2026-02-01'),
    ('d.com/link', 'e2', 'Full show', null, null, 'https://d.com/full.jpg', '2026-01-01'),
    ('e.com/singular', 'e1', 'Clip #short', null, null, 'https://e.com/short.jpg', '2026-02-01'),
    ('e.com/singular', 'e2', 'Full show', null, null, 'https://e.com/full.jpg', '2026-01-01')`;
  const body = await (await handleSearch({ sql }, { query: "rust" })).json();
  const thumbs = Object.fromEntries(body.map((r: { channel_id: string; episode_thumb: string }) => [r.channel_id, r.episode_thumb]));
  assertEquals(thumbs, {
    "a.com/mix": "https://a.com/full.jpg",
    "b.com/shorts": "https://b.com/short.jpg",
    "c.com/desc": "https://c.com/full.jpg",
    "d.com/link": "https://d.com/full.jpg",
    "e.com/singular": "https://e.com/full.jpg",
  });
});

dbTest("handleSearch: query text is a bound parameter, not SQL", async () => {
  const sql = await freshSql();
  await insertChannel(sql, { id: "a.com/rust", title: "Rust Weekly", quality: 80 });
  const res = await handleSearch({ sql }, { query: "rust'; drop table channel; --" });
  assertEquals(res.status, 200);
  assertEquals((await sql`select count(*)::int as n from channel`)[0]!.n, 1);
});

dbTest("handleSearch: tag: prefix filters by tag, orders by quality, and skips the threshold only for featured", async () => {
  const sql = await freshSql();
  await insertChannel(sql, { id: "a.com/p1", title: "P One", quality: 40, tags: ["programming"] });
  await insertChannel(sql, { id: "b.com/p2", title: "P Two", quality: 70, tags: ["programming", "rust"] });
  await insertChannel(sql, { id: "c.com/plow", title: "P Low", quality: 5, tags: ["programming"] });
  await insertChannel(sql, { id: "d.com/other", title: "Other", quality: 90, tags: ["cooking"] });
  await insertChannel(sql, { id: "e.com/f1", title: "F One", quality: 1, tags: ["featured"], latest: "2026-01-01" });
  await insertChannel(sql, { id: "f.com/f2", title: "F Two", quality: 99, tags: ["featured"], latest: "2025-01-01" });
  const search = async (q: string) => ids(await (await handleSearch({ sql }, { query: q })).json());
  assertEquals(await search("tag:programming"), ["b.com/p2", "a.com/p1"]);
  assertEquals(await search("tag:programming tag:rust"), ["b.com/p2"]);
  assertEquals(await search("tag:programming two"), ["b.com/p2"]);
  assertEquals(await search("tag:featured"), ["e.com/f1", "f.com/f2"]);
});

dbTest("handleSearch: missing query returns 400 with field name and example", async () => {
  const res = await handleSearch({ sql: pg.sql }, { query: null });
  assertEquals(res.status, 400);
  const body = await res.text();
  assertStringIncludes(body, "'q'");
  assertStringIncludes(body, "/search?q=");
});

dbTest("handleSearch: empty results return 200 with empty array", async () => {
  const res = await handleSearch({ sql: pg.sql }, { query: "nothing" });
  assertEquals(res.status, 200);
  assertEquals(await res.json(), []);
});

// ==================================================================
// Handler integration tests — handleRssProxy
// ==================================================================

function xmlResponse(body: string): Response {
  return new Response(body, { headers: { "content-type": "application/xml" } });
}

dbTest("handleRssProxy: cache hit returns cached body without fetch or database write", async () => {
  const cache = await tempCache();
  const url = "https://cached.example.com/feed.xml";
  await cache.put(url, PODCAST_ITUNES_XML);
  const sql = await freshSql();
  const fetcher = mockFetch({});
  const res = await handleRssProxy({ sql, cache, fetcher }, { rssUrl: url });
  assertEquals(res.status, 200);
  assertEquals(res.headers.get("content-type"), "application/xml");
  assertStringIncludes(await res.text(), "Test Podcast");
  assertEquals(fetcher.calls.length, 0);
  assertEquals((await sql`select channel_id from channel`).length, 0);
});

dbTest("handleRssProxy: cache miss fetches, parses, upserts the channel, caches", async () => {
  const cache = await tempCache();
  const url = "https://miss.example.com/feed.xml";
  const sql = await freshSql();
  const fetcher = mockFetch({ [url]: xmlResponse(PODCAST_ITUNES_XML) });
  const res = await handleRssProxy({ sql, cache, fetcher }, { rssUrl: url });
  assertEquals(res.status, 200);
  assertEquals(fetcher.calls, [url]);
  const rows = await sql`select channel_id, rss, title from channel`;
  assertEquals(rows.map((r) => ({ ...r })), [{
    channel_id: "example.com/podcast",
    rss: url,
    title: "Test Podcast & Friends",
  }]);
  assertExists(await cache.get(url));
});

dbTest("handleRssProxy: a second fetch updates the title and merges tags without duplicates", async () => {
  // The YouTube feed parses to tags ["youtube"]. A feed with null tags skips the merge branch.
  const url = "https://www.youtube.com/feeds/videos.xml?channel_id=UCtestchannelid12345";
  const sql = await freshSql();
  const run = async (xml: string) => {
    const cache = await tempCache();
    // The UULF probe answers 404, so the resolver keeps the channel_id URL.
    const uulf = "https://www.youtube.com/feeds/videos.xml?playlist_id=UULFtestchannelid12345";
    const fetcher = mockFetch({ [uulf]: new Response(null, { status: 404 }), [url]: xmlResponse(xml) });
    await handleRssProxy({ sql, cache, fetcher }, { rssUrl: url });
  };
  await run(YOUTUBE_XML);
  await sql`update channel set tags = array['zzz', 'youtube']`;
  await run(YOUTUBE_XML.replace("Test YouTube Channel", "Renamed"));
  const rows = await sql`select channel_id, title, tags from channel`;
  assertEquals(rows.length, 1);
  assertEquals(rows[0]!.channel_id, "youtube.com/channel/UCtestchannelid12345");
  assertEquals(rows[0]!.title, "Renamed");
  assertEquals([...rows[0]!.tags].sort(), ["youtube", "zzz"]);
});

dbTest("handleRssProxy: a second fetch updates description and thumb and keeps tags when the feed has none", async () => {
  const url = "https://again.example.com/feed.xml";
  const sql = await freshSql();
  const run = async (xml: string) => {
    await handleRssProxy({ sql, cache: await tempCache(), fetcher: mockFetch({ [url]: xmlResponse(xml) }) }, { rssUrl: url });
  };
  await run(PODCAST_ITUNES_XML);
  await sql`update channel set tags = array['keep']`;
  await run(PODCAST_ITUNES_XML.replace("A test podcast with &lt;b&gt;HTML&lt;/b&gt; tags", "New words").replace("podcast.jpg", "new.jpg"));
  const rows = await sql`select description, thumb, tags from channel`;
  assertEquals(rows.map((r) => ({ ...r })), [{ description: "New words", thumb: "https://example.com/new.jpg", tags: ["keep"] }]);
});

dbTest("handleRssProxy: a 404, a fetch rejection, or a timeout returns 500 naming the URL and the cause", async () => {
  const url = "https://dead.example.com/feed.xml";
  const rows: [string, MockFetchRoute, string][] = [
    ["404", new Response("not found", { status: 404, statusText: "Not Found" }), "404"],
    ["rejection", () => {
      throw new TypeError("DNS lookup failed");
    }, "DNS lookup failed"],
    ["timeout", () => {
      throw new DOMException("signal timed out", "TimeoutError");
    }, `Timed out after 15000 ms fetching ${url}`],
  ];
  for (const [name, route, cause] of rows) {
    const res = await handleRssProxy({ sql: pg.sql, cache: await tempCache(), fetcher: mockFetch({ [url]: route }) }, { rssUrl: url });
    const body = await res.text();
    assertEquals(res.status, 500, `${name}: ${body}`);
    assert(body.includes(url) && body.includes(cause), `${name}: expected the URL and ${JSON.stringify(cause)}, received ${body}`);
  }
});

dbTest("handleRssProxy: HTML body returns 400 with URL and missing-root-element hint", async () => {
  const cache = await tempCache();
  const url = "https://html.example.com/page.html";
  const sql = await freshSql();
  const fetcher = mockFetch({ [url]: new Response(HTML_NOT_A_FEED, { status: 200 }) });
  const res = await handleRssProxy({ sql, cache, fetcher }, { rssUrl: url });
  assertEquals(res.status, 400);
  const body = await res.text();
  assertStringIncludes(body, url);
  assertStringIncludes(body, "<rss>");
  assertStringIncludes(body, "<feed>");
  assertEquals((await sql`select channel_id from channel`).length, 0);
});

dbTest("handleRssProxy: gibberish XML bytes → 500 with the parse error, no channel row", async () => {
  const cache = await tempCache();
  const url = "https://gibberish.example.com/feed.xml";
  const sql = await freshSql();
  const fetcher = mockFetch({
    [url]: new Response("<feed>not actually a valid atom feed at all", { status: 200 }),
  });
  const res = await handleRssProxy({ sql, cache, fetcher }, { rssUrl: url });
  assertEquals(res.status, 500);
  const body = await res.text();
  assertStringIncludes(body, `Expected a parseable feed at ${url}`);
  assertStringIncludes(body, "received a parse error");
  assertEquals((await sql`select count(*)::int as n from channel`)[0]!.n, 0);
});

dbTest("handleRssProxy: a feed with no channel link or no title → 500 naming the feed URL and the missing element", async () => {
  const sql = await freshSql();
  const url = "https://nolink.example.com/feed.xml";
  const noLink = `<rss version="2.0"><channel><title>No Link</title><description>x</description></channel></rss>`;
  const noTitle = `<rss version="2.0"><channel><link>https://nolink.example.com/</link></channel></rss>`;
  for (const [xml, element] of [[noLink, "<link>"], [noTitle, "<title>"]]) {
    const cache = await tempCache();
    const res = await handleRssProxy({ sql, cache, fetcher: mockFetch({ [url]: xmlResponse(xml) }) }, { rssUrl: url });
    assertEquals(res.status, 500);
    const body = await res.text();
    assertStringIncludes(body, url);
    assertStringIncludes(body, `to have a channel ${element}, received none`);
  }
  assertEquals((await sql`select count(*)::int as n from channel`)[0]!.n, 0);
});

function resolveFetch(extra: (url: string) => Response | undefined): typeof fetch {
  return ((input: RequestInfo | URL, init?: RequestInit) => {
    const url = typeof input === "string" ? input : input instanceof URL ? input.href : input.url;
    if (init?.method === "HEAD") return Promise.resolve(new Response(null, { status: 200 }));
    if (url.includes("/@AtriocClips")) return Promise.resolve(new Response(`"channelId":"UCreal"`));
    return Promise.resolve(extra(url) ?? new Response("nope", { status: 404 }));
  }) as typeof fetch;
}

const TWO_HOURS_MS = 2 * 60 * 60 * 1000;

dbTest("handleRssProxy: @handle → scrape → UULF feed XML", async () => {
  const xml =
    `<?xml version="1.0"?><feed xmlns="http://www.w3.org/2005/Atom" xmlns:yt="http://www.youtube.com/xml/schemas/2015"><yt:playlistId>UULFreal</yt:playlistId><title>ok</title><entry><id>x</id><title>t</title><link href="https://y"/><published>2026-01-01T00:00:00Z</published><yt:channelId>UCreal</yt:channelId></entry></feed>`;
  const fetcher = resolveFetch((url) => url.includes("playlist_id=UULFreal") ? new Response(xml) : undefined);
  const res = await handleRssProxy(
    { sql: pg.sql, cache: await tempCache(), fetcher },
    { rssUrl: "https://www.youtube.com/@AtriocClips" },
  );
  assertEquals(res.status, 200);
  assertStringIncludes(await res.text(), "<yt:playlistId>UULFreal");
});

dbTest("handleRssProxy: expired cache triggers refetch", async () => {
  const url = "https://example.com/feed.xml";
  const oldXml = `<?xml version="1.0"?><rss><channel><title>old</title></channel></rss>`;
  const newXml = `<?xml version="1.0"?><rss><channel><title>new</title><link>https://example.com/</link></channel></rss>`;
  const cache = await tempCache();
  await cache.put(url, oldXml);
  await age(cache.dir, TWO_HOURS_MS);
  const fetcher = mockFetch({ [url]: xmlResponse(newXml) });
  const res = await handleRssProxy({ sql: pg.sql, cache, fetcher }, { rssUrl: url });
  assertEquals(res.status, 200);
  assertEquals(await res.text(), newXml);
});

dbTest("handleRssProxy: expired cache + origin failure serves stale", async () => {
  const url = "https://example.com/feed.xml";
  const oldXml = `<?xml version="1.0"?><rss><channel><title>old</title></channel></rss>`;
  const cache = await tempCache();
  await cache.put(url, oldXml);
  await age(cache.dir, TWO_HOURS_MS);
  const fetcher = mockFetch({ [url]: new Response("nope", { status: 500 }) });
  const { result: res, logs } = await captureConsoleError(() => handleRssProxy({ sql: pg.sql, cache, fetcher }, { rssUrl: url }));
  assertEquals(logs, [`rss proxy: serving stale ${JSON.stringify(url)}: "HTTP 500"`]);
  assertEquals(res.status, 200);
  assertEquals(await res.text(), oldXml);
});

const stalledBody = (headers: HeadersInit = {}) =>
  new Response(
    new ReadableStream({
      start(c) {
        c.error(new DOMException("signal timed out", "TimeoutError"));
      },
    }),
    { headers },
  );

dbTest("handleRssProxy: body timeout after headers serves stale, else 500 naming URL and timeout", async () => {
  const url = "https://example.com/feed.xml";
  const oldXml = `<?xml version="1.0"?><rss><channel><title>old</title></channel></rss>`;
  const cache = await tempCache();
  await cache.put(url, oldXml);
  await age(cache.dir, TWO_HOURS_MS);
  const fetcher = mockFetch({ [url]: () => stalledBody() });
  const stale = await handleRssProxy({ sql: pg.sql, cache, fetcher }, { rssUrl: url });
  assertEquals(await stale.text(), oldXml);
  const res = await handleRssProxy({ sql: pg.sql, cache: await tempCache(), fetcher }, { rssUrl: url });
  assertEquals(res.status, 500);
  assertStringIncludes(await res.text(), `Timed out after 15000 ms fetching ${url}`);
});

dbTest("handleRssProxy: non-ok upstream with an unreadable body still reports the HTTP status", async () => {
  const url = "https://example.com/gone.xml";
  const fetcher = mockFetch({ [url]: () => new Response(stalledBody().body, { status: 404, statusText: "Not Found" }) });
  const res = await handleRssProxy({ sql: pg.sql, cache: await tempCache(), fetcher }, { rssUrl: url });
  assertEquals(res.status, 500);
  assertStringIncludes(await res.text(), "HTTP 404 Not Found");
});

dbTest("handleRssProxy: error body shows both raw and resolved URL on non-feed response", async () => {
  const fetcher = resolveFetch(() => new Response("<html>youtube is down</html>"));
  const res = await handleRssProxy(
    { sql: pg.sql, cache: await tempCache(), fetcher },
    { rssUrl: "https://www.youtube.com/@AtriocClips" },
  );
  assertEquals(res.status, 400);
  const body = await res.text();
  assertStringIncludes(body, "@AtriocClips", `expected raw input in error, got: ${body}`);
  assertStringIncludes(body, "playlist_id=UULFreal", `expected resolved url in error, got: ${body}`);
  assertStringIncludes(body, "youtube is down", `expected body snippet in error, got: ${body}`);
});

// ==================================================================
// Handler integration tests — handleThumbProxy
// ==================================================================

Deno.test("transformYouTubeThumb", () => {
  const rows: { name: string; input: string; expected: string }[] = [
    { name: "hqdefault", input: "https://i.ytimg.com/vi/abc123/hqdefault.jpg", expected: "https://i.ytimg.com/vi/abc123/mqdefault.jpg" },
    { name: "default", input: "https://i.ytimg.com/vi/abc123/default.jpg", expected: "https://i.ytimg.com/vi/abc123/mqdefault.jpg" },
    { name: "non-YouTube passthrough", input: "https://example.com/image.jpg", expected: "https://example.com/image.jpg" },
  ];
  for (const { name, input, expected } of rows) assertEquals(transformYouTubeThumb(input), expected, name);
});

Deno.test("handleThumbProxy: cache hit returns cached body with immutable header", async () => {
  const cache = await tempCache();
  const thumbUrl = "https://example.com/img.jpg";
  await cache.put(`small/${thumbUrl}`, "fake-webp-bytes");
  const fetcher = mockFetch({});
  const res = await handleThumbProxy({ cache, fetcher, reservePixels: () => Promise.resolve() }, { thumbUrl });
  assertEquals(res.status, 200);
  assertEquals(res.headers.get("content-type"), "image/webp");
  assertStringIncludes(res.headers.get("cache-control") || "", "immutable");
  assertEquals(fetcher.calls.length, 0);
});

Deno.test("handleThumbProxy: cache miss → fetch → resize to 256 px webp → store, applies YouTube transform", async () => {
  const cache = await tempCache();
  const thumbUrl = "https://i.ytimg.com/vi/abc123/hqdefault.jpg";
  const transformed = "https://i.ytimg.com/vi/abc123/mqdefault.jpg";
  const png = await sharp({ create: { width: 600, height: 400, channels: 3, background: "#f00" } }).png().toBuffer();
  const fetcher = mockFetch({ [transformed]: () => new Response(new Uint8Array(png), { headers: { "content-type": "image/png" } }) });
  const res = await handleThumbProxy({ cache, fetcher, reservePixels: () => Promise.resolve() }, { thumbUrl });
  assertEquals(res.status, 200);
  assertEquals(res.headers.get("content-type"), "image/webp");
  assertStringIncludes(res.headers.get("cache-control") || "", "immutable");
  assertEquals(fetcher.calls, [transformed]);
  const meta = await sharp(new Uint8Array(await res.arrayBuffer())).metadata();
  assertEquals([meta.format, meta.width], ["webp", 256]);
  assertExists(await cache.get(`small/${thumbUrl}`));
});

Deno.test("handleThumbProxy: bytes sharp cannot read → fallback SVG + logs type and URL, caches nothing", async () => {
  const cache = await tempCache();
  const thumbUrl = "https://example.com/corrupt.jpg";
  const fetcher = mockFetch({ [thumbUrl]: new Response("fake-image", { headers: { "content-type": "image/jpeg" } }) });
  const { result: res, logs } = await captureConsoleError(() =>
    handleThumbProxy({ cache, fetcher, reservePixels: () => Promise.resolve() }, { thumbUrl })
  );
  assertEquals(res.headers.get("content-type"), "image/svg+xml");
  assertEquals(logs.length, 1);
  assertStringIncludes(logs[0]!, `sharp could not resize image/jpeg from ${JSON.stringify(thumbUrl)}`);
  assertEquals(await Array.fromAsync(Deno.readDir(cache.dir)), []);
});

// A body of `mb` 1 MB chunks with no content-length, so only counting bytes can stop it.
const bigBody = (mb: number, headers: HeadersInit) => {
  const chunk = new Uint8Array(1 << 20);
  let sent = 0;
  return new Response(new ReadableStream({ pull: (c) => sent++ < mb ? c.enqueue(chunk) : c.close() }), { headers });
};

Deno.test("handleThumbProxy: a body over 20 MB → fallback SVG + logs URL and cap, caches nothing", async () => {
  const thumbUrl = "https://example.com/huge.png";
  for (
    const upstream of [
      () => bigBody(21, { "content-type": "image/png" }),
      () => new Response("x", { headers: { "content-type": "image/png", "content-length": "21000000" } }),
    ]
  ) {
    const cache = await tempCache();
    const { result: res, logs } = await captureConsoleError(() =>
      handleThumbProxy({ cache, fetcher: mockFetch({ [thumbUrl]: upstream }), reservePixels: () => Promise.resolve() }, { thumbUrl })
    );
    assertEquals(res.headers.get("content-type"), "image/svg+xml");
    assertEquals(logs, [`thumb proxy: body from ${JSON.stringify(thumbUrl)} is larger than 20 MB. Expected an image under 20 MB.`]);
    assertEquals(await Array.fromAsync(Deno.readDir(cache.dir)), []);
  }
});

dbTest("handleRssProxy: a body over 50 MB returns 500 naming the URL and the cap", async () => {
  const url = "https://example.com/huge.xml";
  const res = await handleRssProxy(
    { sql: pg.sql, cache: await tempCache(), fetcher: mockFetch({ [url]: () => bigBody(51, {}) }) },
    { rssUrl: url },
  );
  assertEquals(res.status, 500);
  assertStringIncludes(await res.text(), `Feed at ${url} is larger than 50 MB. Expected a feed under 50 MB.`);
});

dbTest("proxies: a scheme other than http or https returns 400 before any fetch or cache read", async () => {
  for (const url of ["file:///etc/hostname", "resolved2:https://example.com/feed.xml", "data:text/xml,<rss>"]) {
    const fetcher = mockFetch({});
    const expected = `Expected an http or https URL, received ${url}. Encode the URL with encodeURIComponent.`;
    const rss = await handleRssProxy({ sql: pg.sql, cache: await tempCache(), fetcher }, { rssUrl: url });
    assertEquals([rss.status, await rss.text()], [400, expected]);
    const thumb = await handleThumbProxy({ cache: await tempCache(), fetcher, reservePixels: () => Promise.resolve() }, { thumbUrl: url });
    assertEquals([thumb.status, await thumb.text()], [400, expected]);
    assertEquals(fetcher.calls, []);
  }
});

Deno.test("handleThumbProxy: an image over 25 megapixels → fallback SVG + logs the pixel limit", async () => {
  const thumbUrl = "https://example.com/bomb.png";
  const png = await sharp({ create: { width: 6000, height: 5000, channels: 3, background: "#000" } }).png().toBuffer();
  const fetcher = mockFetch({ [thumbUrl]: () => new Response(new Uint8Array(png), { headers: { "content-type": "image/png" } }) });
  const { result: res, logs } = await captureConsoleError(async () =>
    handleThumbProxy({ cache: await tempCache(), fetcher, reservePixels: () => Promise.resolve() }, { thumbUrl })
  );
  assertEquals(res.headers.get("content-type"), "image/svg+xml");
  assertEquals(logs.length, 1);
  assertStringIncludes(logs[0]!, `sharp could not resize image/png from ${JSON.stringify(thumbUrl)}`);
  assertStringIncludes(logs[0]!, "pixel limit");
});

Deno.test("handleThumbProxy: a Busy refusal from reservePixels propagates and logs nothing", async () => {
  const thumbUrl = "https://example.com/busy.png";
  const png = await sharp({ create: { width: 10, height: 10, channels: 3, background: "#000" } }).png().toBuffer();
  const fetcher = mockFetch({ [thumbUrl]: () => new Response(new Uint8Array(png), { headers: { "content-type": "image/png" } }) });
  const cache = await tempCache();
  const { logs } = await captureConsoleError(async () => {
    const err = await assertRejects(() =>
      handleThumbProxy({ cache, fetcher, reservePixels: () => Promise.reject(new Error("busy")) }, { thumbUrl })
    );
    assertEquals((err as Error).message, "busy");
    return null;
  });
  assertEquals(logs, []);
  assertEquals(await Array.fromAsync(Deno.readDir(cache.dir)), []);
});

Deno.test("handleThumbProxy: a URL with a newline logs one line", async () => {
  const thumbUrl = "https://example.com/a.png\nbusy: forged";
  const fetcher = mockFetch({ [thumbUrl]: () => new Response("no", { status: 404, statusText: "Not Found" }) });
  const cache = await tempCache();
  const { logs } = await captureConsoleError(() =>
    handleThumbProxy({ cache, fetcher, reservePixels: () => Promise.resolve() }, { thumbUrl })
  );
  assertEquals(logs.length, 1);
  assertEquals(logs[0]!.includes("\n"), false);
});

Deno.test("sweep: deletes cache files older than the limit and keeps newer ones", async () => {
  const cache = await tempCache();
  await cache.put("old", "x");
  await age(cache.dir, 8 * 86_400_000);
  await cache.put("new", "y");
  assertEquals(await sweep(cache.dir, 7 * 86_400_000), 1);
  assertEquals([await cache.get("old"), new TextDecoder().decode((await cache.get("new"))!.bytes)], [null, "y"]);
});

Deno.test("sweep: a directory in a cache dir throws naming it", async () => {
  const cache = await tempCache();
  await Deno.mkdir(`${cache.dir}/stray`);
  await assertRejects(() => sweep(cache.dir, 0), Error, `Expected only files in ${cache.dir}, found ${cache.dir}/stray. Remove it.`);
});

Deno.test("handleThumbProxy: a non-2xx, a non-image, a fetch rejection, or a timeout → fallback SVG + logs URL and cause", async () => {
  const thumbUrl = "https://example.com/broken.jpg";
  const rows: [string, MockFetchRoute, string][] = [
    ["non-2xx", new Response("", { status: 503, statusText: "Service Unavailable" }), "503"],
    ["non-image", new Response("<html/>", { status: 200, headers: { "content-type": "text/html" } }), "text/html"],
    ["rejection", () => {
      throw new TypeError("DNS lookup failed");
    }, "DNS lookup failed"],
    ["timeout", () => {
      throw new DOMException("signal timed out", "TimeoutError");
    }, `Timed out after 10000 ms fetching ${thumbUrl}`],
  ];
  for (const [name, route, cause] of rows) {
    const { result: res, logs } = await captureConsoleError(async () =>
      handleThumbProxy({ cache: await tempCache(), fetcher: mockFetch({ [thumbUrl]: route }), reservePixels: () => Promise.resolve() }, {
        thumbUrl,
      })
    );
    assertEquals(res.headers.get("content-type"), "image/svg+xml", name);
    assertEquals(logs.length, 1, `${name}: ${JSON.stringify(logs)}`);
    assert(
      logs[0]!.includes(thumbUrl) && logs[0]!.includes(cause),
      `${name}: expected the URL and ${JSON.stringify(cause)}, received ${logs[0]}`,
    );
  }
});

Deno.test("handleThumbProxy: body timeout after headers → fallback SVG + logs URL and timeout in ms", async () => {
  const cache = await tempCache();
  const thumbUrl = "https://example.com/stall.jpg";
  const fetcher = mockFetch({ [thumbUrl]: () => stalledBody({ "content-type": "image/jpeg" }) });
  const { result: res, logs } = await captureConsoleError(() =>
    handleThumbProxy({ cache, fetcher, reservePixels: () => Promise.resolve() }, { thumbUrl })
  );
  assertEquals(res.headers.get("content-type"), "image/svg+xml");
  assertEquals(logs.length, 1);
  assertStringIncludes(logs[0]!, `Timed out after 10000 ms fetching ${thumbUrl}`);
  assertEquals(await Array.fromAsync(Deno.readDir(cache.dir)), []);
});

Deno.test("handleThumbProxy: non-ok upstream with an unreadable body logs the HTTP status", async () => {
  const thumbUrl = "https://example.com/gone.jpg";
  const fetcher = mockFetch({ [thumbUrl]: () => new Response(stalledBody().body, { status: 404, statusText: "Not Found" }) });
  const cache = await tempCache();
  const { result: res, logs } = await captureConsoleError(() =>
    handleThumbProxy({ cache, fetcher, reservePixels: () => Promise.resolve() }, { thumbUrl })
  );
  assertEquals(res.headers.get("content-type"), "image/svg+xml");
  assertEquals(logs, [`thumb proxy: upstream 404 Not Found for ${JSON.stringify(thumbUrl)}`]);
});
