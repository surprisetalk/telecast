import { assertEquals, assertRejects } from "@std/assert";
import { pgtemp } from "@surprisetalk/pgtemp";
import { pg_trgm } from "@electric-sql/pglite/contrib/pg_trgm";
import { MAX_FEED_MB } from "../functions/_shared/rss.ts";
import { channelStats, type Due, refreshChannels } from "./refresh.ts";

const RSS = `<?xml version="1.0"?><rss version="2.0"><channel><title>Good</title><link>https://good.example.org/</link>
<item><title>One</title><guid>g1</guid><enclosure url="https://good.example.org/1.mp3" type="audio/mpeg" length="1"/></item></channel></rss>`;

const ytRows = (n: number) =>
  Array.from(
    { length: n },
    (_, i) => ({ id: `yt${i}`, rss: `https://www.youtube.com/feeds/videos.xml?channel_id=UC${String(i).padStart(22, "0")}` }),
  );

Deno.test("refreshChannels", async (t) => {
  await using pg = await pgtemp({
    extensions: { pg_trgm },
    setup: await Deno.readTextFile(new URL("../db.sql", import.meta.url)),
  });

  async function seedRows(rows: { id: string; rss: string }[]) {
    await pg.sql`truncate channel, episode`;
    for (const r of rows) await pg.sql`insert into channel (channel_id, rss, title) values (${r.id}, ${r.rss}, ${r.id})`;
    return await pg.sql<Due[]>`select channel_id, rss from channel order by channel_id`;
  }

  // The UULF HEAD probe answers 404, so the feed URL stays in the channel_id form. No test touches the network.
  const fakeFetch = (answer: (url: string) => Response): typeof fetch => (input, init) =>
    Promise.resolve(init?.method === "HEAD" ? new Response(null, { status: 404 }) : answer(String(input)));

  const state = async (id: string) =>
    (await pg.sql`select last_error_at, last_error, consecutive_errors, last_success_at from channel where channel_id = ${id}`)[0]!;

  await t.step("a blocked host does not mark its channels as failed, but still marks parse errors", async () => {
    const yt = ytRows(20);
    const rows = await seedRows([...yt, { id: "good", rss: "https://good.example.org/feed" }, {
      id: "dead",
      rss: "https://dead.example.org/feed",
    }]);
    const before = (await pg.sql`select now() as t`)[0]!.t;
    await refreshChannels(
      pg.sql,
      fakeFetch((url) =>
        url === yt[0]!.rss
          ? new Response("<not-a-feed/>")
          : url.includes("youtube.com")
          ? new Response("no", { status: Number(url.at(-1)) % 4 === 0 ? 500 : 404 })
          : url.includes("good.")
          ? new Response(RSS)
          : new Response("no", { status: 404 })
      ),
      rows,
    );
    for (const r of yt.slice(1)) {
      const s = await state(r.id);
      assertEquals([s.last_error_at, s.consecutive_errors], [null, 0], r.id);
    }
    // 19 of 20 HTTP errors still marks the host as blocked, and a parse error is never an HTTP error.
    const p = await state("yt0");
    assertEquals([p.consecutive_errors, String(p.last_error).startsWith("HTTP ")], [1, false]);
    assertEquals((await state("dead")).last_error, "HTTP 404");
    const moved = await pg.sql`select channel_id from channel where updated_at > ${before} and channel_id like 'yt%'`;
    assertEquals(moved.length, 20, "skipped rows move to the back of the queue");
    assertEquals((await state("good")).last_success_at !== null, true);
  });

  await t.step("a host with few HTTP errors still marks them", async () => {
    const yt = ytRows(20);
    const rows = await seedRows(yt);
    const bad = new Set(yt.slice(0, 5).map((r) => r.rss));
    await refreshChannels(pg.sql, fakeFetch((url) => bad.has(url) ? new Response("no", { status: 404 }) : new Response(RSS)), rows);
    const failed = await pg.sql`select channel_id from channel where last_error_at is not null order by channel_id`;
    assertEquals(failed.map((r) => r.channel_id), ["yt0", "yt1", "yt2", "yt3", "yt4"]);
  });

  await t.step("429 never marks a channel", async () => {
    const rows = await seedRows([{ id: "a", rss: "https://a.example.org/feed" }]);
    await refreshChannels(pg.sql, fakeFetch(() => new Response("slow down", { status: 429 })), rows);
    assertEquals((await state("a")).last_error_at, null);
  });

  await t.step("an unparsable feed URL marks its channel and spares the rest", async () => {
    // The schema only requires the prefix `https://`, so `https://` alone is a legal row.
    const rows = await seedRows([{ id: "bad", rss: "https://" }, { id: "good", rss: "https://good.example.org/feed" }]);
    // Like the real fetch, the fake throws on an unparsable URL.
    const strict = fakeFetch((url) => (URL.canParse(url) ? new Response(RSS) : (() => {
      throw new TypeError("Invalid URL");
    })()));
    await refreshChannels(pg.sql, strict, rows);
    assertEquals((await state("bad")).last_error_at !== null, true);
    assertEquals((await state("good")).last_success_at !== null, true);
    const s = await channelStats(pg.sql);
    assertEquals([s.refreshed, s.failed, Math.abs(s.fresh_at! - Date.now() / 1000) < 300, s.bytes > 0], [2, 1, true, true]);
  });

  await t.step("a feed over the cap marks its channel and spares the rest", async () => {
    const rows = await seedRows([{ id: "huge", rss: "https://huge.example.org/feed" }, {
      id: "good",
      rss: "https://good.example.org/feed",
    }]);
    const huge = { headers: { "content-length": String(MAX_FEED_MB * 1e6 + 1) } };
    await refreshChannels(pg.sql, fakeFetch((url) => new Response(RSS, url.includes("huge.") ? huge : {})), rows);
    assertEquals((await state("huge")).last_error, `Feed is larger than ${MAX_FEED_MB} MB. Expected a feed under ${MAX_FEED_MB} MB.`);
    assertEquals((await state("good")).last_success_at !== null, true);
  });

  await t.step("a refresh writes only the episodes that changed, and quality follows the stats", async () => {
    const rows = await seedRows([{ id: "good", rss: "https://good.example.org/feed" }]);
    // 365 days ago is half of the 2-year freshness decay: 20 of 40 points. 1800 s is the top depth tier: 10 points.
    const yearAgo = new Date(Date.now() - 365 * 86_400_000).toUTCString();
    const one = (title: string) =>
      `<item><title>${title}</title><guid>g1</guid><pubDate>${yearAgo}</pubDate><itunes:duration>1800</itunes:duration></item>`;
    const zebra = `<item><title>Zebra</title><guid>g2</guid></item>`;
    const feedOf = (items: string) =>
      `<?xml version="1.0"?><rss version="2.0"><channel><title>Good</title><link>https://good.example.org/</link>${items}</channel></rss>`;
    let [feed, status] = [feedOf(one("One")), 200];
    const refresh = () => refreshChannels(pg.sql, fakeFetch(() => new Response(feed, { status })), rows);
    // xmin names the transaction that wrote a row version. An equal xmin means the refresh wrote no new version.
    const xmins = async () => (await pg.sql`select xmin::text from episode order by episode_id`).map((r) => r.xmin);
    const stats = async () =>
      (await pg.sql`select episode_count, quality, keywords::text as keywords from channel where channel_id = 'good'`)[0]!;

    await refresh();
    const [first, firstStats] = [await xmins(), await stats()];
    assertEquals([firstStats.episode_count, firstStats.quality], [1, 55]);
    await refresh();
    assertEquals(await xmins(), first, "an unchanged feed writes no episode row");
    assertEquals(await stats(), firstStats);

    feed = feedOf(one("One") + zebra);
    await refresh();
    const added = await xmins();
    assertEquals(added[0], first[0]);
    const s = await stats();
    assertEquals([s.episode_count, s.quality, s.keywords.includes("'zebra'")], [2, 58, true]);

    feed = feedOf(one("Okapi") + zebra);
    await refresh();
    const edited = await xmins();
    assertEquals([edited[0] !== added[0], edited[1]], [true, added[1]], "an edited item rewrites only its row");
    const e = await stats();
    assertEquals([e.episode_count, e.quality, e.keywords.includes("'okapi'"), e.keywords.includes("'one'")], [2, 58, true, false]);

    // A failure drops reliability from 20 points to 10, then to 0.
    status = 404;
    await refresh();
    assertEquals((await stats()).quality, 48);
    await refresh();
    assertEquals((await stats()).quality, 38);
  });

  await t.step("feed content that breaks a db.sql constraint marks its channel and spares the rest", async () => {
    // Each bad feed once made postgres reject the whole run, and its channel was picked again by every later run.
    const item = (x: string) => RSS.replace("</item>", x + "</item>");
    const nul = "\u0000";
    // One INSERT ... ON CONFLICT cannot touch the same row twice, so a repeated guid made postgres reject the whole run.
    const dup =
      `<item><title>Dup</title><guid>g1</guid><enclosure url="https://dup.example.org/1.mp3" type="audio/mpeg" length="1"/></item>`;
    // Random, because postgres compresses repeated text until it fits an index entry.
    const random = Array.from(crypto.getRandomValues(new Uint8Array(3000)), (b) => b.toString(16)).join("");
    const bad: Record<string, [string, string]> = {
      longVideoId: [
        `<feed><yt:channelId>UCx</yt:channelId><title>T</title><entry><yt:videoId>${random}</yt:videoId></entry></feed>`,
        "episode_id",
      ],
      longLink: [RSS.replace("https://good.example.org/</link>", `https://good.example.org/${random}</link>`), "channel_id"],
      nulParserError: [`<rss><a ${nul}`, "readTagExp"],
      durationTooBig: [item("<itunes:duration>99999999999</itunes:duration>"), "duration_seconds"],
      seasonTooBig: [item("<itunes:season>99999999999</itunes:season>"), "season"],
      episodeTooBig: [item("<itunes:episode>3000000000</itunes:episode>"), "episode"],
      sizeTooBig: [
        RSS.replace('length="1"', 'length="99999999999999999999"'),
        "src_size_bytes",
      ],
      dateTooFar: [item("<pubDate>+275760-09-13T00:00:00Z</pubDate>"), "published_at"],
      dateYearZero: [item("<pubDate>0000-01-01T00:00:00Z</pubDate>"), "published_at"],
      nulTitle: [RSS.replace("<title>One</title>", `<title>a${nul}b</title>`), "title"],
      nulSrcType: [RSS.replace("audio/mpeg", `au${nul}dio`), "src_type"],
      nulChannelTitle: [RSS.replace("<title>Good</title>", `<title>a${nul}b</title>`), "title"],
      nulLanguage: [RSS.replace("</title><link>", `</title><language>e${nul}n</language><link>`), "language"],
      nulCategory: [RSS.replace("</title><link>", `</title><itunes:category text="a${nul}b"/><link>`), "categories"],
      objectThumb: [RSS.replace("</title><link>", "</title><image><url><a>x</a></url></image><link>"), "URL string"],
    };
    const ok: Record<string, string> = {
      okLongCategory: RSS.replace("</title><link>", `</title><itunes:category text="${random}"/><link>`),
      okFloat: item("<itunes:duration>1.5</itunes:duration>"),
      okInfinity: item("<itunes:duration>Infinity</itunes:duration>"),
      okLong: item(`<description>${Array.from({ length: 200_000 }, (_, i) => "w" + i.toString(36) + "x").join(" ")}</description>`),
      okArray: item("<itunes:explicit>yes</itunes:explicit><itunes:explicit>no</itunes:explicit>"),
      okProtoLanguage: RSS.replace("</title><link>", "</title><language>constructor</language><link>"),
      okDupGuid: RSS.replace("</channel>", dup + dup + "</channel>"),
      good: RSS,
    };
    const rows = await seedRows([...Object.keys(bad), ...Object.keys(ok)].map((id) => ({ id, rss: `https://h.example.org/${id}` })));
    await refreshChannels(pg.sql, fakeFetch((url) => new Response(bad[url.split("/").at(-1)!]?.[0] ?? ok[url.split("/").at(-1)!])), rows);
    for (const [id, [, field]] of Object.entries(bad)) {
      const s = await state(id);
      assertEquals(s.consecutive_errors, 1, id);
      assertEquals(String(s.last_error).includes(field), true, `${id}: ${s.last_error}`);
    }
    for (const id of Object.keys(ok)) assertEquals((await state(id)).last_success_at !== null, true, id);
    assertEquals((await pg.sql`select duration_seconds from episode where channel_id = 'okFloat'`)[0]!.duration_seconds, 2);
    assertEquals((await pg.sql`select duration_seconds from episode where channel_id = 'okInfinity'`)[0]!.duration_seconds, null);
    assertEquals((await pg.sql`select explicit from episode where channel_id = 'okArray'`)[0]!.explicit, true);
    assertEquals((await pg.sql`select count(*)::int as n from episode where channel_id = 'okDupGuid'`)[0]!.n, 1);
    // A language that names an Object.prototype key, like "constructor", is no language tag.
    assertEquals((await pg.sql`select tags from channel where channel_id = 'okProtoLanguage'`)[0]!.tags, ["audio"]);
  });

  await t.step("a channel fetched through its uploads playlist keeps its channel name", async () => {
    const rows = await seedRows([{ id: "ka", rss: "https://www.youtube.com/feeds/videos.xml?channel_id=UC4a-Gbdw7vOaccHmFo40b9g" }]);
    // YouTube titles every uploads playlist "Videos". The channel name is only in <author>.
    const uploads = `<?xml version="1.0"?><feed xmlns:yt="http://www.youtube.com/xml/schemas/2015" xmlns="http://www.w3.org/2005/Atom">
<id>yt:playlist:UULF4a-Gbdw7vOaccHmFo40b9g</id><yt:playlistId>UULF4a-Gbdw7vOaccHmFo40b9g</yt:playlistId>
<yt:channelId>UC4a-Gbdw7vOaccHmFo40b9g</yt:channelId><title>Videos</title>
<author><name>Khan Academy</name><uri>https://www.youtube.com/channel/UC4a-Gbdw7vOaccHmFo40b9g</uri></author></feed>`;
    const uulfFetch: typeof fetch = (input, init) =>
      Promise.resolve(init?.method === "HEAD" ? new Response(null) : new Response(String(input).includes("UULF") ? uploads : "no"));
    await refreshChannels(pg.sql, uulfFetch, rows);
    assertEquals((await pg.sql`select title from channel where channel_id = 'ka'`)[0]!.title, "Khan Academy");
  });

  await t.step("a database error rejects the run", async () => {
    const rows = await seedRows([{ id: "good", rss: "https://good.example.org/feed" }]);
    await pg.sql`alter table channel add constraint no_good check (title <> 'Good')`;
    await assertRejects(() => refreshChannels(pg.sql, fakeFetch(() => new Response(RSS)), rows), Error, "no_good");
    assertEquals((await pg.sql`select count(*)::int as n from episode`)[0]!.n, 0, "the failed channel update rolls back its episodes");
  });
});
