import db from "postgres";

type Curation = { priority: string[] };

export function selectFeatured(c: Curation, known: Set<string>): string[] {
  const featured = [...new Set(c.priority)].sort();
  for (const id of featured) {
    if (!known.has(id)) {
      throw new Error(
        `curation.json: priority id ${id} matches no channel row. Expected every priority id to exist in the channel table. Remove it from priority, or seed the channel first.`,
      );
    }
  }
  return featured;
}

export function parseCuration(text: string): Curation {
  let raw;
  try {
    raw = JSON.parse(text);
  } catch (e) {
    throw new Error(
      `curation.json: expected valid JSON, received a parse error: ${(e as Error).message}. Fix the syntax in scripts/curation.json.`,
    );
  }
  if (typeof raw !== "object" || raw === null || Array.isArray(raw)) {
    throw new Error(
      `curation.json: expected an object {"priority": [...]}, got ${text}. Make curation.json a JSON object with one key, "priority".`,
    );
  }
  for (const k of Object.keys(raw)) {
    if (k !== "priority") throw new Error(`curation.json: unknown key "${k}"; expected only "priority". Remove it.`);
  }
  const p: unknown = raw.priority;
  if (!Array.isArray(p) || p.some((x) => typeof x !== "string")) {
    throw new Error(
      `curation.json: expected priority to be an array of channel_id strings, received ${
        JSON.stringify(p)
      }. Make each entry a channel_id string.`,
    );
  }
  return { priority: p };
}

async function main() {
  for (const a of Deno.args) {
    if (a !== "--dry-run") {
      throw new Error(`curate.ts: expected only --dry-run, received ${JSON.stringify(a)}. Pass --dry-run or no argument.`);
    }
  }
  const dryRun = Deno.args.length > 0;
  const databaseUrl = Deno.env.get("DATABASE_URL");
  if (!databaseUrl) {
    console.error(
      "curate.ts: expected DATABASE_URL, a postgres URL such as postgres:///telecast with PGHOST, received nothing. Add it to .env and run with --env-file=.env.",
    );
    Deno.exit(1);
  }

  const c = parseCuration(await Deno.readTextFile(new URL("./curation.json", import.meta.url)));
  const sql = db(databaseUrl, { idle_timeout: 20, connect_timeout: 30 });

  const rows = await sql<{ channel_id: string; tags: string[] | null }[]>`select channel_id, tags from channel`;

  const target = new Set(selectFeatured(c, new Set(rows.map((r) => r.channel_id))));
  const current = new Set(rows.filter((r) => (r.tags ?? []).includes("featured")).map((r) => r.channel_id));
  const toAdd = [...target].filter((id) => !current.has(id));
  const toRemove = [...current].filter((id) => !target.has(id));

  console.log(
    `${rows.length} channels · ${current.size} featured now → ${target.size} target ` +
      `(priority ${c.priority.length})`,
  );
  console.log(`  +${toAdd.length} to add, -${toRemove.length} to remove`);
  if (toAdd.length) console.log(`  add: ${toAdd.slice(0, 10).join(", ")}${toAdd.length > 10 ? " …" : ""}`);
  if (toRemove.length) console.log(`  remove: ${toRemove.slice(0, 10).join(", ")}${toRemove.length > 10 ? " …" : ""}`);

  if (dryRun) {
    console.log("\n(dry run — no writes)");
    await sql.end();
    return;
  }

  let added = 0;
  let removed = 0;
  if (toAdd.length) {
    const r = await sql`
      update channel
      set tags = (select array_agg(distinct t) from unnest(coalesce(tags, '{}') || array['featured']) t)
      where channel_id = any(${toAdd})
      returning channel_id
    `;
    added = r.length;
  }
  if (toRemove.length) {
    const r = await sql`update channel set tags = array_remove(tags, 'featured') where channel_id = any(${toRemove}) returning channel_id`;
    removed = r.length;
  }

  console.log(`\nDone: +${added} / -${removed}`);
  await sql.end();
}

if (import.meta.main) {
  main().catch((e) => {
    console.error(e);
    Deno.exit(1);
  });
}
