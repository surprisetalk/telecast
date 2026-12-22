import db from "postgres";

const QUALITY_THRESHOLD = 10;

export type Sql = ReturnType<typeof db>;

export async function handleSearch(deps: { sql: Sql }, input: { query: string | null }): Promise<Response> {
  const { sql } = deps;
  const { query } = input;
  if (!query) return new Response("Missing required query parameter: 'q'. Example: /search?q=rust", { status: 400 });

  const tags: string[] = [];
  const words: string[] = [];
  for (const tok of query.split(/\s+/).filter(Boolean)) {
    if (tok.startsWith("tag:")) {
      const t = tok.slice(4).toLowerCase();
      if (t) tags.push(t);
    } else words.push(tok);
  }
  const text = words.join(" ");
  if (tags.length === 0 && !text) {
    return new Response(`Expected a search term or tag:name in q, received ${JSON.stringify(query)}. Example: /search?q=rust`, {
      status: 400,
    });
  }

  // The clients read only these. c.* adds keywords, the lexemes of 20 episodes per row.
  const columns = sql`c.channel_id, c.rss, c.title, c.description, c.thumb, c.author, c.episode_count, c.categories`;
  const episodeThumbSubquery = sql`
    coalesce(
      (select thumb from episode e
       where e.channel_id = c.channel_id
         and e.thumb is not null
         and not (lower(coalesce(title,'')) like '%#short%'
               or lower(coalesce(description,'')) like '%#short%'
               or coalesce(link,'') like '%/shorts/%')
       order by published_at desc nulls last
       limit 1),
      (select thumb from episode e
       where e.channel_id = c.channel_id
         and e.thumb is not null
       order by published_at desc nulls last
       limit 1)
    )`;

  try {
    // `featured` is human-curated, so don't gate/order it by the automated
    // `quality` score (which over-rewards prolific feeds); show curated picks
    // by most-recent content instead.
    const results = tags.length > 0 && !text
      ? tags.includes("featured")
        ? await sql`
          select ${columns}, ${episodeThumbSubquery} as episode_thumb
          from channel c
          where c.tags @> ${tags}::text[]
          order by c.latest_episode_at desc nulls last
          limit 50
        `
        : await sql`
          select ${columns}, ${episodeThumbSubquery} as episode_thumb
          from channel c
          where c.tags @> ${tags}::text[]
            and c.quality >= ${QUALITY_THRESHOLD}
          order by c.quality desc
          limit 50
        `
      : await sql`
          select ${columns}, ${episodeThumbSubquery} as episode_thumb,
            (
              0.6 * ts_rank_cd(
                to_tsvector('english', c.title || ' ' || coalesce(c.description, '')) ||
                  coalesce(c.keywords, ''::tsvector),
                websearch_to_tsquery('english', ${text})
              )
              + 0.3 * similarity(lower(c.title), ${text.toLowerCase()})
              + 0.1 * (c.quality::float / 100.0)
            ) as score
          from channel c
          where c.quality >= ${QUALITY_THRESHOLD}
            ${tags.length > 0 ? sql`and c.tags @> ${tags}::text[]` : sql``}
            and (
              to_tsvector('english', c.title || ' ' || coalesce(c.description, ''))
                @@ websearch_to_tsquery('english', ${text})
              or c.keywords @@ websearch_to_tsquery('english', ${text})
              or lower(c.title) % ${text.toLowerCase()}
            )
          order by score desc
          limit 50
        `;
    return Response.json(results);
  } catch (err) {
    const message = err instanceof Error ? err.message : String(err);
    console.error(`Search query failed for q=${JSON.stringify(query)}: ${JSON.stringify(message)}`);
    return new Response(`Search failed: ${message}`, { status: 500 });
  }
}
