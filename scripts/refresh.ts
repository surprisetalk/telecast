import db from "postgres";
import { readCapped } from "../functions/_shared/body.ts";
import { Channel, Episode, MAX_FEED_MB, parse, parseEpisodes } from "../functions/_shared/rss.ts";
import { preferUulfFeedUrl } from "../functions/_shared/youtube.ts";
import { pool } from "./pool.ts";

const BATCH_SIZE = 500;
const FETCH_TIMEOUT_MS = 15_000;
const CONCURRENCY = 20;

// The base of a language code, lowercased, to its tag. A regional code like pt-BR takes its base's tag.
const LANGUAGE_MAP: Record<string, string> = {
  en: "english",
  de: "german",
  fr: "french",
  es: "spanish",
  ja: "japanese",
  pt: "portuguese",
  it: "italian",
  nl: "dutch",
  ru: "russian",
  zh: "chinese",
  ko: "korean",
  pl: "polish",
  sv: "swedish",
};

// Keyword → tags. A keyword may imply a coarse tag and one or more fine-grained
// discover tags (see discoverTags in src/Main.elm). Keys are matched with word
// boundaries against lowercased episode text, so keep them free of regex specials.
const KEYWORD_TAG_MAP: Record<string, string[]> = {
  // technology
  programming: ["technology"],
  code: ["technology"],
  coding: ["technology"],
  javascript: ["technology"],
  python: ["technology"],
  rust: ["technology"],
  typescript: ["technology"],
  software: ["technology"],
  developer: ["technology"],
  computer: ["technology"],
  linux: ["technology"],
  docker: ["technology"],
  ai: ["technology"],
  ml: ["technology"],
  kernel: ["technology", "systems"],
  compiler: ["technology", "systems"],
  "operating system": ["technology", "systems"],
  "distributed systems": ["technology", "systems"],
  "creative coding": ["technology", "creative-coding"],
  shader: ["technology", "creative-coding"],
  "generative art": ["technology", "creative-coding", "arts"],
  "retro computing": ["technology", "retro-tech"],
  retrocomputing: ["technology", "retro-tech"],
  commodore: ["technology", "retro-tech"],
  amiga: ["technology", "retro-tech"],
  // conferences
  conference: ["conferences"],
  keynote: ["conferences"],
  symposium: ["conferences"],
  // math
  mathematics: ["math"],
  calculus: ["math"],
  theorem: ["math"],
  algebra: ["math"],
  topology: ["math"],
  // science
  science: ["science"],
  physics: ["science", "physics"],
  quantum: ["science", "physics"],
  relativity: ["science", "physics"],
  chemistry: ["science", "chemistry"],
  molecule: ["science", "chemistry"],
  biology: ["science"],
  astronomy: ["science"],
  // engineering / electronics / makers
  engineering: ["engineering"],
  aerospace: ["engineering"],
  electronics: ["electronics"],
  circuit: ["electronics"],
  arduino: ["electronics", "makers"],
  soldering: ["electronics", "makers"],
  microcontroller: ["electronics"],
  "3d printing": ["makers"],
  cnc: ["makers"],
  fabrication: ["makers"],
  woodworking: ["woodworking", "makers"],
  carpentry: ["woodworking", "makers"],
  joinery: ["woodworking", "makers"],
  restoration: ["restoration"],
  refurbish: ["restoration"],
  // games
  gameplay: ["games"],
  gaming: ["games"],
  minecraft: ["games"],
  playthrough: ["games"],
  nintendo: ["games"],
  playstation: ["games"],
  xbox: ["games"],
  esports: ["games"],
  speedrun: ["games", "speedrunning"],
  speedrunning: ["games", "speedrunning"],
  "game design": ["games", "game-design"],
  gamedev: ["games", "game-design"],
  "level design": ["games", "game-design"],
  "game essay": ["games", "game-essays"],
  ttrpg: ["games", "ttrpg"],
  "tabletop rpg": ["games", "ttrpg"],
  "dungeons and dragons": ["games", "ttrpg"],
  pathfinder: ["games", "ttrpg"],
  // food
  recipe: ["food", "cooking"],
  cooking: ["food", "cooking"],
  baking: ["food", "cooking"],
  kitchen: ["food", "cooking"],
  chef: ["food", "cooking"],
  cuisine: ["food", "cooking"],
  coffee: ["food", "coffee"],
  espresso: ["food", "coffee"],
  barista: ["food", "coffee"],
  // fitness
  workout: ["fitness"],
  exercise: ["fitness"],
  gym: ["fitness"],
  yoga: ["fitness"],
  running: ["fitness"],
  // history
  history: ["history"],
  historical: ["history"],
  ancient: ["history"],
  // music
  music: ["music"],
  guitar: ["music"],
  piano: ["music"],
  concert: ["music"],
  song: ["music"],
  album: ["music"],
  "music theory": ["music", "music-theory"],
  harmony: ["music", "music-theory"],
  counterpoint: ["music", "music-theory"],
  "music production": ["music", "music-production"],
  mixing: ["music", "music-production"],
  mastering: ["music", "music-production"],
  ableton: ["music", "music-production"],
  synthesizer: ["music", "synthesizers"],
  synth: ["music", "synthesizers"],
  eurorack: ["music", "synthesizers"],
  guitarist: ["music", "musicians"],
  pianist: ["music", "musicians"],
  songwriter: ["music", "musicians"],
  // news / politics
  news: ["news"],
  politics: ["politics"],
  election: ["politics"],
  government: ["politics"],
  // film / video essays
  film: ["film"],
  movie: ["film"],
  cinema: ["film"],
  director: ["film"],
  trailer: ["film"],
  "film essay": ["film", "film-essays"],
  filmmaking: ["film", "film-essays"],
  "video essay": ["video-essays"],
  anime: ["anime"],
  manga: ["anime"],
  vtuber: ["vtubers"],
  hololive: ["vtubers"],
  // arts / making places
  art: ["arts"],
  painting: ["arts"],
  drawing: ["arts"],
  sculpture: ["arts"],
  gallery: ["arts"],
  urbanism: ["urbanism"],
  "urban planning": ["urbanism"],
  transit: ["urbanism"],
  zoning: ["urbanism"],
  architecture: ["architecture"],
  architectural: ["architecture"],
  gardening: ["gardening"],
  permaculture: ["gardening"],
  horticulture: ["gardening"],
  "tiny house": ["tiny-living"],
  "van life": ["tiny-living"],
  vanlife: ["tiny-living"],
  // business
  business: ["business"],
  startup: ["business"],
  entrepreneur: ["business"],
  investing: ["business"],
  finance: ["business"],
  // health
  health: ["health"],
  medical: ["health"],
  doctor: ["health"],
  medicine: ["health"],
  wellness: ["health"],
  // education
  education: ["education"],
  tutorial: ["education"],
  lesson: ["education"],
  course: ["education"],
  learn: ["education"],
  // comedy
  comedy: ["comedy"],
  funny: ["comedy"],
  humor: ["comedy"],
  sketch: ["comedy"],
  standup: ["comedy"],
  // religion
  religion: ["religion"],
  christianity: ["religion"],
  bible: ["religion"],
  prayer: ["religion"],
  faith: ["religion"],
};

function inferKeywordTags(episodes: Episode[]): string[] {
  const text = episodes.slice(0, 20).map((e) => `${e.title} ${e.description ?? ""}`).join(" ").toLowerCase();
  const hits: Record<string, number> = {};
  for (const [kw, tags] of Object.entries(KEYWORD_TAG_MAP)) {
    const m = text.match(new RegExp(`\\b${kw}\\b`, "g"));
    if (m) { for (const tag of tags) hits[tag] = (hits[tag] ?? 0) + m.length; }
  }
  return Object.entries(hits).filter(([, n]) => n >= 2).map(([t]) => t);
}

function detectLanguageFromText(episodes: Episode[]): string | null {
  const text = episodes.slice(0, 20).map((e) => e.title).join(" ");
  const ranges: Array<[RegExp, string]> = [
    [/[\u3040-\u309f\u30a0-\u30ff]/g, "japanese"],
    [/[\uac00-\ud7af]/g, "korean"],
    [/[\u4e00-\u9fff]/g, "chinese"],
    [/[\u0400-\u04ff]/g, "russian"],
    [/[\u0600-\u06ff]/g, "arabic"],
    [/[\u0590-\u05ff]/g, "hebrew"],
    [/[\u0e00-\u0e7f]/g, "thai"],
    [/[\u0900-\u097f]/g, "hindi"],
  ];
  const total = text.length;
  for (const [re, tag] of ranges) {
    const m = text.match(re);
    if (m && m.length / total > 0.2) return tag;
  }
  return null;
}

function inferAllTags(channelInfo: Channel, episodes: Episode[]): string[] {
  const tags: string[] = [];

  if (channelInfo.tags) tags.push(...channelInfo.tags);

  if (channelInfo.categories) {
    const slugs = channelInfo.categories.map((s) => s.toLowerCase().replace(/&/g, "and").replace(/[^a-z0-9]+/g, "-").replace(/^-|-$/g, ""));
    // NOTE: Drop a category slug over 100 characters from the tags, because postgres rejects a channel_tags_idx entry past about 2.7 kB
    // and that rejects the whole run. Alternative: reject the feed. It loses every episode for one bad category.
    tags.push(...slugs.filter((s) => s && s.length <= 100));
  } else tags.push(...inferKeywordTags(episodes));

  if (episodes.some((e) => e.src_type?.startsWith("video/"))) tags.push("video");
  else if (episodes.some((e) => e.src_type?.startsWith("audio/"))) tags.push("audio");

  const lang = channelInfo.language;
  const base = lang?.split("-")[0]?.toLowerCase();
  // Object.hasOwn: a plain-object lookup of "constructor" returns Object.prototype.constructor.
  const langTag = (base !== undefined && Object.hasOwn(LANGUAGE_MAP, base) ? LANGUAGE_MAP[base] : undefined) ??
    detectLanguageFromText(episodes);
  if (langTag) tags.push(langTag);

  if (channelInfo.explicit === true) tags.push("explicit");

  return tags;
}

const BLOCKED_MIN_FETCHES = 20;
const BLOCKED_HTTP_ERROR_SHARE = 0.5;

// The columns of a channel that refresh reads. db.sql makes each one not null.
export type Due = { channel_id: string; rss: string };
type Failure = { channel: Due; msg: string; http: boolean };

export async function refreshChannels(sql: db.Sql, fetcher: typeof fetch, channels: readonly Due[]): Promise<void> {
  const total = channels.length;
  let started = 0;
  const failures: Failure[] = [];
  const hosts = new Map<string, { fetches: number; httpErrors: number }>();
  // The schema allows `https://` alone. Its fetch throws and is recorded like any other fetch error.
  const hostOf = (channel: Due) => (URL.canParse(channel.rss) ? new URL(channel.rss).hostname : channel.rss);

  // Only fetch and parse errors are caught here. A database error or a bug rejects the pool, and the run exits nonzero.
  await pool(channels, CONCURRENCY, async (channel) => {
    const index = ++started;
    const shortUrl = channel.rss.replace(/^https?:\/\//, "");
    const host = hostOf(channel);
    const counts = hosts.get(host) ?? { fetches: 0, httpErrors: 0 };
    hosts.set(host, counts);
    counts.fetches++;

    let channelInfo: Channel;
    let episodes: Episode[];
    let fetchUrl = channel.rss;
    try {
      const yt = channel.rss.match(/^https:\/\/www\.youtube\.com\/feeds\/videos\.xml\?channel_id=(UC[\w-]+)$/);
      if (yt) fetchUrl = await preferUulfFeedUrl(yt[1]!, fetcher);
      const res = await fetcher(fetchUrl, {
        headers: { "User-Agent": "Telecasts/1.0" },
        signal: AbortSignal.timeout(FETCH_TIMEOUT_MS),
      });
      if (!res.ok) {
        const msg = `HTTP ${res.status}`;
        failures.push({ channel, msg, http: true });
        counts.httpErrors++;
        console.log(`[${index}/${total}] ✗ ${shortUrl} → ${msg}`);
        return;
      }
      const bytes = await readCapped(res, MAX_FEED_MB * 1e6);
      if (!bytes) throw new Error(`Feed is larger than ${MAX_FEED_MB} MB. Expected a feed under ${MAX_FEED_MB} MB.`);
      const text = new TextDecoder().decode(bytes);
      channelInfo = parse(text, fetchUrl);
      // A feed may repeat a guid. One INSERT ... ON CONFLICT cannot touch a row twice, so the last item wins.
      episodes = [...new Map(parseEpisodes(text, channel.channel_id).map((e) => [e.episode_id, e])).values()];
    } catch (e) {
      const name = (e as Error).name;
      const msg = name === "TimeoutError"
        ? `Timed out after ${FETCH_TIMEOUT_MS} ms fetching ${fetchUrl}`
        : (e as Error).message.replaceAll("\0", "\\0"); // postgres text rejects NUL
      failures.push({ channel, msg, http: false });
      console.log(`[${index}/${total}] ✗ ${shortUrl} → ${msg}`);
      return;
    }

    const inferredTags = inferAllTags(channelInfo, episodes);

    // The stats below change only when the insert changes a row, so a crash between the statements would leave them stale until the
    // feed changes again. The row lock serializes two refreshes of one channel, e.g. a manual run beside the timer. Without it, each
    // counts the episodes in a snapshot that misses the other's.
    await sql.begin(async (tx) => {
      await tx`SELECT 1 FROM channel WHERE channel_id = ${channel.channel_id} FOR UPDATE`;
      // An unchanged item writes no row. RETURNING lists only the rows that the statement inserted or changed.
      const changed = episodes.length > 0 && (await tx`
            INSERT INTO episode ${tx(episodes)}
            ON CONFLICT (channel_id, episode_id) DO UPDATE
            SET title = EXCLUDED.title,
                description = EXCLUDED.description,
                thumb = EXCLUDED.thumb,
                src = EXCLUDED.src,
                src_type = EXCLUDED.src_type,
                src_size_bytes = EXCLUDED.src_size_bytes,
                duration_seconds = EXCLUDED.duration_seconds,
                published_at = EXCLUDED.published_at,
                link = EXCLUDED.link,
                season = EXCLUDED.season,
                episode = EXCLUDED.episode,
                explicit = EXCLUDED.explicit,
                updated_at = now()
            WHERE (episode.title, episode.description, episode.thumb, episode.src, episode.src_type, episode.src_size_bytes,
                   episode.duration_seconds, episode.published_at, episode.link, episode.season, episode.episode, episode.explicit)
              IS DISTINCT FROM
                  (EXCLUDED.title, EXCLUDED.description, EXCLUDED.thumb, EXCLUDED.src, EXCLUDED.src_type, EXCLUDED.src_size_bytes,
                   EXCLUDED.duration_seconds, EXCLUDED.published_at, EXCLUDED.link, EXCLUDED.season, EXCLUDED.episode, EXCLUDED.explicit)
            RETURNING 1
          `).length > 0;

      // REVIEW: The stats and keywords come from the channel row unless an episode changed, so an unchanged feed reads no episode
      // rows and rewrites no keywords. Alternative: recompute them from the episodes on every success. That cost about 40 ms and
      // 220 KB of WAL per fetch, most of it in the keywords GIN index.
      const stats = changed
        ? tx`SELECT count(*) AS n, max(published_at) AS latest, avg(duration_seconds)::integer AS avg_duration
             FROM episode WHERE channel_id = ${channel.channel_id}`
        : tx`SELECT episode_count AS n, latest_episode_at AS latest, avg_duration_seconds AS avg_duration
             FROM channel WHERE channel_id = ${channel.channel_id}`;
      const keywords = changed
        ? tx`(
            SELECT to_tsvector('english', coalesce(string_agg(title || ' ' || coalesce(description, ''), ' '), ''))
            FROM (
              SELECT title, description FROM episode
              WHERE channel_id = ${channel.channel_id}
              ORDER BY published_at DESC NULLS LAST
              LIMIT 20
            ) e
          )`
        : tx`keywords`;

      await tx`
          UPDATE channel SET
            title = coalesce(${channelInfo.title}, title),
            description = coalesce(${channelInfo.description}, description),
            thumb = coalesce(${channelInfo.thumb}, thumb),
            author = coalesce(${channelInfo.author}, author),
            language = coalesce(${channelInfo.language}, language),
            explicit = coalesce(${channelInfo.explicit}, explicit),
            website = coalesce(${channelInfo.website}, website),
            categories = coalesce(${channelInfo.categories}, categories),
            tags = CASE
              WHEN cardinality(${inferredTags}::text[]) > 0
              THEN (SELECT array_agg(DISTINCT t) FROM unnest(coalesce(tags, '{}') || ${inferredTags}::text[]) AS t)
              ELSE tags
            END,
            consecutive_errors = 0,
            last_error = null,
            last_error_at = null,
            last_success_at = now(),
            updated_at = now(),
            episode_count = s.n,
            latest_episode_at = s.latest,
            avg_duration_seconds = s.avg_duration,
            keywords = ${keywords},
            quality = GREATEST(0, LEAST(100, (
              -- Freshness: 0-40 points (linear decay over 2 years)
              CASE
                WHEN s.latest IS NULL THEN 0
                ELSE GREATEST(0, 40 - EXTRACT(EPOCH FROM (NOW() - s.latest)) / 86400 / 730 * 40)
              END
              -- Volume: 0-30 points (logarithmic)
              + LEAST(30, LN(1 + s.n) * 7.5)
              -- Reliability: 20 points (no errors in this success path)
              + 20
              -- Depth: 0-10 points
              + CASE
                  WHEN s.avg_duration IS NULL THEN 5
                  WHEN s.avg_duration >= 1800 THEN 10
                  WHEN s.avg_duration >= 600 THEN 7
                  ELSE 3
                END
            )))::integer
          FROM (${stats}) s
          WHERE channel_id = ${channel.channel_id}
        `;
    });

    console.log(`[${index}/${total}] ✓ ${shortUrl} (${episodes.length} episodes)`);
  });

  // YouTube answers HTTP errors for almost every feed during its nightly quota block. Those channels are not dead.
  const blocked = new Set(
    [...hosts].filter(([, c]) => c.fetches >= BLOCKED_MIN_FETCHES && c.httpErrors / c.fetches > BLOCKED_HTTP_ERROR_SHARE).map(([h]) => h),
  );
  for (const h of blocked) {
    const c = hosts.get(h)!;
    console.log(`refresh: ${h} answered HTTP errors for ${c.httpErrors} of ${c.fetches} feeds, so it looks blocked, not dead`);
  }

  for (const { channel, msg, http } of failures) {
    // 429 is transient. A blocked host's HTTP errors say nothing about the channel.
    // A skipped row still moves to the back of the queue. Without that, every batch picks the same rows again.
    if (msg === "HTTP 429" || (http && blocked.has(hostOf(channel)))) {
      await sql`UPDATE channel SET updated_at = now() WHERE channel_id = ${channel.channel_id}`;
      continue;
    }
    await sql`
            UPDATE channel SET
              consecutive_errors = consecutive_errors + 1,
              last_error = ${msg},
              last_error_at = now(),
              updated_at = now(),
              quality = GREATEST(0, LEAST(100, (
                -- Freshness: 0-40 points (linear decay over 2 years)
                CASE
                  WHEN latest_episode_at IS NULL THEN 0
                  ELSE GREATEST(0, 40 - EXTRACT(EPOCH FROM (NOW() - latest_episode_at)) / 86400 / 730 * 40)
                END
                -- Volume: 0-30 points (logarithmic)
                + LEAST(30, LN(1 + episode_count) * 7.5)
                -- Reliability: 10 points after the first error, 0 after more. SET reads the row as it was before this update.
                + CASE WHEN consecutive_errors = 0 THEN 10 ELSE 0 END
                -- Depth: 0-10 points
                + CASE
                    WHEN avg_duration_seconds IS NULL THEN 5
                    WHEN avg_duration_seconds >= 1800 THEN 10
                    WHEN avg_duration_seconds >= 600 THEN 7
                    ELSE 3
                  END
              )))::integer
            WHERE channel_id = ${channel.channel_id}
          `;
  }

  console.log(`\nDone: ${total - failures.length} succeeded, ${failures.length} failed`);
}

// scripts/status.ts reads this from the journal, because the scan of every channel row is too slow for a status check.
export async function channelStats(sql: db.Sql) {
  const [r] = await sql<{ fresh_at: number | null; refreshed: number; failed: number; bytes: number }[]>`
    select
      extract(epoch from max(last_success_at))::float8 as fresh_at,
      count(*) filter (where greatest(last_success_at, last_error_at) > now() - interval '24 hours')::int as refreshed,
      count(*) filter (
        where last_error_at > now() - interval '24 hours' and last_error_at > coalesce(last_success_at, '-infinity')
      )::int as failed,
      pg_database_size(current_database())::float8 as bytes
    from channel
  `;
  return r!;
}

async function main() {
  if (Deno.args.length) {
    throw new Error(`refresh.ts: expected no arguments, received ${JSON.stringify(Deno.args)}. Run it with no arguments.`);
  }
  const databaseUrl = Deno.env.get("DATABASE_URL");
  if (!databaseUrl) {
    console.error(
      "refresh.ts: expected DATABASE_URL, a postgres URL such as postgres:///telecast with PGHOST, received nothing. Add it to .env and run with --env-file=.env.",
    );
    Deno.exit(1);
  }

  const sql = db(databaseUrl, { max: CONCURRENCY, idle_timeout: 20, connect_timeout: 30 });

  const channels = await sql<Due[]>`
    SELECT channel_id, rss FROM channel
    ORDER BY
      CASE WHEN last_success_at IS NULL AND last_error_at IS NULL THEN 0 ELSE 1 END,
      updated_at
        + random() * interval '1 day' * consecutive_errors,
        -- TODO: Refresh channels with many episodes sooner, by up to a week times the log of episode_count.
        -- TODO: Refresh channels with a long publishing history sooner, which needs a first_episode_at column on channel.
      random()
    LIMIT ${BATCH_SIZE}
  `;

  console.log(`Processing ${channels.length} channels...\n`);
  await refreshChannels(sql, fetch, channels);
  console.log(`stats: ${JSON.stringify(await channelStats(sql))}`);
  await sql.end();
}

if (import.meta.main) {
  main().catch((e) => {
    console.error(e);
    Deno.exit(1);
  });
}
