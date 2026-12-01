import db from "postgres";

const SITE = "https://telecast.company";
// The status check answers within 1 s. A probe still running after PROBE_MS reads as failed, and Deno.exit ends it.
const PROBE_MS = 800;
// A run or a refresh up to 5 min in the future is clock skew. Beyond that, the clock or the data is wrong.
const SKEW_S = 300;
const DAY_S = 86_400;
const SEARCH_URL = `${SITE}/search?q=tag:featured`;
// server.ts logs this line when its start-up fetch of pc's loopback times out.
const FENCE_HOLDS = "fence: holds";
// systemd logs this MESSAGE_ID with JOB_RESULT=done when a unit's start job succeeds: for a oneshot, a run that exited 0.
const JOB_DONE_ID = "39f53479d3a045ac8e11786248231fbf";

type Measured<T> = { ok: T } | { error: string };

export type Measurements = {
  search: Measured<number>;
  db: Measured<{ freshS: number | null; refreshed: number; failed: number; bytes: number }>;
  curate: Measured<number | null>;
  fence: Measured<boolean>;
  cache: Measured<number>;
  refresh: Measured<number | null>;
  deploy: Measured<{ head: string; origin: string; startS: number; reflogS: number }>;
  busy: Measured<number>;
  backup: Measured<number | null>;
  memory: Measured<{ peakBytes: number; maxBytes: number }>;
};

export function grade(m: Measurements): { name: string; score: number }[] {
  const db = "ok" in m.db ? m.db.ok : null;
  const age = (r: Measured<number | null>, limitS: number) => "ok" in r && r.ok !== null ? limitS / Math.max(r.ok, 1) : 0;
  // REVIEW: At most 10 Busy answers per hour. Alternative: 0. One crawler burst would then fail every hour. 10 is a guess; tune it from real counts.
  const BUSY_LIMIT = 10;
  const deploy = "ok" in m.deploy ? m.deploy.ok : null;
  const cs = [
    { name: "/search?q=tag:featured answers 200 within 2 s.", score: "ok" in m.search ? 2000 / Math.max(m.search.ok, 1) : 0 },
    { name: "A feed refreshed in the past 15 min.", score: db?.freshS != null ? 900 / Math.max(db.freshS, 1) : 0 },
    {
      name: "At most 20% of channels refreshed in the past 24h failed.",
      score: db && db.refreshed > 0 ? (1 - db.failed / db.refreshed) / 0.8 : 0,
    },
    { name: "Curate succeeded in the past 2 days.", score: age(m.curate, 2 * DAY_S) },
    // REVIEW: No seed condition. systemd forgets seed's last run on a reboot, so the weekly job read red for up to a week after one.
    // Alternative: seed writes its finish time to Postgres, and status reads it. Cost now: nothing reports a seed that stops running.
    { name: "The database is smaller than 50 GB.", score: db ? 50e9 / db.bytes : 0 },
    { name: "The feed proxy cannot reach pc's loopback.", score: "ok" in m.fence && m.fence.ok ? 1 : 0 },
    { name: "Refresh succeeded in the past 15 min.", score: age(m.refresh, 15 * 60) },
    {
      name: "pc serves origin/main.",
      score: deploy && servedCommit(deploy) === deploy.origin ? 1 : 0,
    },
    {
      name: `At most ${BUSY_LIMIT} proxy requests answered Busy in the past hour.`,
      score: "ok" in m.busy ? BUSY_LIMIT / Math.max(m.busy.ok, 1) : 0,
    },
    { name: "pg_dump backed up the database in the past 26 hours.", score: age(m.backup, 26 * 3600) },
    // server.ts budgets proxy memory from measured factors. This catches the day the factors stop matching real feeds.
    {
      name: "telecast-web's memory peak stays under 90% of its MemoryMax.",
      score: "ok" in m.memory ? 0.9 * m.memory.ok.maxBytes / Math.max(m.memory.ok.peakBytes, 1) : 0,
    },
    { name: "cache/ holds less than 5 GB.", score: "ok" in m.cache ? 5e9 / Math.max(m.cache.ok, 1) : 0 },
    // NOTE: The status check grades no free disk space. Alternative: grade it here. It turns red in every project on the host when one disk fills.
  ];
  for (const c of cs) {
    if (!Number.isFinite(c.score)) {
      throw new Error(
        `Expected a finite score for "${c.name}", received ${c.score}, from measurements ${
          JSON.stringify(m)
        }. A probe in scripts/status.ts let a non-finite or zero value through.`,
      );
    }
  }
  return cs;
}

// The timer bounds every probe, also one with no abort signal, like a postgres.js query.
async function measured<T>(what: string, f: () => Promise<T>): Promise<Measured<T>> {
  let timer: ReturnType<typeof setTimeout> | undefined;
  try {
    const late = new Promise<never>((_, reject) => {
      timer = setTimeout(() => reject(new Error(`Timed out after ${PROBE_MS} ms ${what}`)), PROBE_MS);
    });
    return { ok: await Promise.race([f(), late]) };
  } catch (e) {
    const msg = e instanceof DOMException && e.name === "TimeoutError"
      ? `Timed out after ${PROBE_MS} ms ${what}`
      : e instanceof Error
      ? e.message
      : String(e);
    return { error: msg };
  } finally {
    clearTimeout(timer);
  }
}

async function searchMs(): Promise<number> {
  const url = SEARCH_URL;
  const t0 = performance.now();
  const res = await fetch(url, { signal: AbortSignal.timeout(PROBE_MS) });
  const body = await res.text();
  const ms = performance.now() - t0;
  if (res.status !== 200) throw new Error(`Expected HTTP 200 from ${url}, received ${res.status} ${res.statusText}.`);
  let rows: unknown;
  try {
    rows = JSON.parse(body);
  } catch {
    throw new Error(`Expected a JSON array of featured channels from ${url}, received: ${body.slice(0, 200)}`);
  }
  if (!Array.isArray(rows) || rows.length === 0) {
    throw new Error(`Expected a non-empty JSON array of featured channels from ${url}, received: ${body.slice(0, 200)}`);
  }
  return ms;
}

export function parseInvocationId(text: string): string {
  const m = /^InvocationID=([0-9a-f]{32})$/m.exec(text);
  if (!m) {
    throw new Error(
      `Expected "InvocationID=<32 hex digits>" from systemctl show telecast-web, received: ${
        text.slice(0, 200)
      }. Check that telecast-web is running on this host.`,
    );
  }
  return m[1];
}

// The fence lives in the unit, so it changes only with a restart, and each start of the server probes it once.
async function fenceProbe(): Promise<boolean> {
  const id = parseInvocationId(await run("systemctl", ["show", "telecast-web", "--property=InvocationID"]));
  const match = `MESSAGE=${FENCE_HOLDS}`;
  return (await run("journalctl", [`_SYSTEMD_INVOCATION_ID=${id}`, match, "--lines=1", "--output=cat", "--quiet", "--no-pager"])).trim() ===
    FENCE_HOLDS;
}

// telecast-web writes cache/ in the repo, and deno task runs in the repo, so the relative paths match.
const CACHE_DIRS = ["cache/rss", "cache/thumb"];

export async function cacheBytes(dirs: string[]): Promise<number> {
  let total = 0;
  for (const dir of dirs) {
    for await (const e of Deno.readDir(dir)) {
      try {
        total += (await Deno.stat(`${dir}/${e.name}`)).size;
      } catch (err) {
        // The server's put or sweep removed the file after readDir listed it.
        if (err instanceof Deno.errors.NotFound) continue;
        throw err;
      }
    }
  }
  return total;
}

export function lastFinishAgeS(unit: string, stdout: string, nowMs: number): number | null {
  const last = stdout.trim().split("\n").at(-1);
  if (!last) return null;
  let us: unknown;
  try {
    us = JSON.parse(last).__REALTIME_TIMESTAMP;
  } catch {
    throw new Error(`Expected journalctl JSON lines for ${unit}, received: ${last.slice(0, 200)}`);
  }
  const at = Number(us) / 1000;
  if (!(at > 0)) throw new Error(`Expected __REALTIME_TIMESTAMP in microseconds for ${unit}, received ${JSON.stringify(us)}`);
  const ageS = (nowMs - at) / 1000;
  if (ageS < -SKEW_S) {
    throw new Error(`Expected the last ${unit} run in the past, received ${new Date(at).toISOString()}. Check this host's clock.`);
  }
  return ageS;
}

// systemctl show UNIT -p LoadState,ActiveState,Result,ExecMainExitTimestamp --timestamp=unix. systemd keeps only the last run,
// and a new run resets Result and ExecMainExitTimestamp, so a run in progress hides the run before it.
export function lastRunAgeS(unit: string, text: string, nowMs: number): number | null {
  const lines = text.trim().split("\n");
  if (lines.some((l) => !/^[A-Za-z]+=/.test(l))) {
    throw new Error(`Expected KEY=value lines from systemctl show ${unit}, received ${JSON.stringify(text.slice(0, 200))}`);
  }
  const p = Object.fromEntries(lines.map((l) => [l.slice(0, l.indexOf("=")), l.slice(l.indexOf("=") + 1)]));
  if (p.LoadState !== "loaded") {
    throw new Error(
      `Expected LoadState=loaded from systemctl show ${unit}, received ${
        JSON.stringify(text.slice(0, 200))
      }. Check that ${unit} exists on this host.`,
    );
  }
  if (p.ActiveState !== "inactive" && p.ActiveState !== "failed") {
    throw new Error(
      `Expected ${unit} to be idle, received ActiveState=${p.ActiveState}. A run is in progress, and systemd keeps no result of the run before it. Check again after it ends.`,
    );
  }
  if (p.Result !== "success") {
    throw new Error(`Expected Result=success for the last ${unit} run, received Result=${p.Result}. Run: journalctl -u ${unit}`);
  }
  if (p.ExecMainExitTimestamp === "") return null;
  const m = /^@(\d+)$/.exec(p.ExecMainExitTimestamp ?? "");
  if (!m) throw new Error(`Expected ExecMainExitTimestamp=@<unix seconds> for ${unit}, received ${JSON.stringify(text.slice(0, 200))}`);
  const ageS = nowMs / 1000 - Number(m[1]);
  if (ageS < -SKEW_S) {
    throw new Error(`Expected the last ${unit} run in the past, received unix ${m[1]}. Check this host's clock.`);
  }
  return ageS;
}

// Refresh runs every 5 min for about 20 s. After a run that succeeded, systemctl names the last success in 10 ms. A run in progress, a
// failed run, or a boot hides the success before it, and then the journal answers, in up to 600 ms with its files out of the page cache.
async function lastRefreshS(): Promise<number | null> {
  const unit = "telecast-refresh.service";
  const show = await run("systemctl", ["show", unit, RUN_PROPS, "--timestamp=unix"]);
  if (/^ActiveState=inactive$/m.test(show) && /^Result=success$/m.test(show) && /^ExecMainExitTimestamp=@\d+$/m.test(show)) {
    return lastRunAgeS(unit, show, Date.now());
  }
  const journal = await run("journalctl", [
    `--unit=${unit}`,
    `MESSAGE_ID=${JOB_DONE_ID}`,
    "JOB_RESULT=done",
    "--lines=1",
    "--output=json",
    "--no-pager",
  ]);
  return lastFinishAgeS(unit, journal, Date.now());
}

// pc restarts telecast-web on each write to the HEAD reflog. A web process that started before that write runs old code.
export function servedCommit(d: { head: string; startS: number; reflogS: number }): string | null {
  return d.startS >= d.reflogS ? d.head : null;
}

export function parseStartS(text: string): number {
  const m = /^ExecMainStartTimestamp=@(\d+)$/m.exec(text);
  if (!m) {
    throw new Error(
      `Expected "ExecMainStartTimestamp=@<unix seconds>" from systemctl show telecast-web, received: ${
        text.slice(0, 200)
      }. Check that telecast-web is running on this host.`,
    );
  }
  return Number(m[1]);
}

export function parseLsRemote(text: string): string {
  const m = /^([0-9a-f]{40})\trefs\/heads\/main$/m.exec(text);
  if (!m) {
    throw new Error(
      `Expected "<sha><TAB>refs/heads/main" from git ls-remote origin, received: ${text.slice(0, 200)}. Check the origin remote.`,
    );
  }
  return m[1];
}

export function countBusy(text: string): number {
  return text.split("\n").filter((l) => l.startsWith("busy:")).length;
}

// systemd's peak since telecast-web last started: each deploy restarts it.
export function parseMemory(text: string): { peakBytes: number; maxBytes: number } {
  const peak = /^MemoryPeak=(\d+)$/m.exec(text)?.[1], max = /^MemoryMax=(\d+)$/m.exec(text)?.[1];
  if (!peak || !max) {
    throw new Error(
      `Expected "MemoryPeak=<bytes>" and "MemoryMax=<bytes>" from systemctl show telecast-web, received: ${
        text.slice(0, 200)
      }. Check that telecast-web runs with a MemoryMax.`,
    );
  }
  return { peakBytes: Number(peak), maxBytes: Number(max) };
}

export function backupAgeS(mtimeMs: number | null, nowMs: number): number | null {
  if (mtimeMs === null) return null;
  const ageS = (nowMs - mtimeMs) / 1000;
  if (ageS < -SKEW_S) {
    throw new Error(`Expected nightly.dump modified in the past, received ${new Date(mtimeMs).toISOString()}. Check this host's clock.`);
  }
  return ageS;
}

async function run(cmd: string, args: string[]): Promise<string> {
  const out = await new Deno.Command(cmd, { args, signal: AbortSignal.timeout(PROBE_MS) }).output();
  if (!out.success) {
    throw new Error(
      `Expected ${cmd} ${args.join(" ")} to exit 0, received exit ${out.code}: ${new TextDecoder().decode(out.stderr).slice(0, 200)}`,
    );
  }
  return new TextDecoder().decode(out.stdout);
}

const RUN_PROPS = "--property=LoadState,ActiveState,Result,ExecMainExitTimestamp";

async function lastRunS(unit: string): Promise<number | null> {
  return lastRunAgeS(unit, await run("systemctl", ["show", unit, RUN_PROPS, "--timestamp=unix"]), Date.now());
}

// NOTE: ls-remote asks GitHub over HTTPS, in about 250 ms. Alternative: origin's ssh URL. Its handshake takes about 800 ms, which
// leaves the status check no margin under 1 s. The repo is public, so HTTPS needs no key.
export function httpsRemote(url: string): string {
  const m = /^(?:git@github\.com:|https:\/\/github\.com\/)([\w.-]+\/[\w.-]+)$/.exec(url.trim());
  if (!m) {
    throw new Error(`Expected origin at git@github.com:<owner>/<repo>, received ${JSON.stringify(url.trim())}. Check the origin remote.`);
  }
  return `https://github.com/${m[1]}`;
}

async function deployProbe() {
  const reflogS = async () => {
    const reflog = (await run("git", ["rev-parse", "--git-path", "logs/HEAD"])).trim();
    const s = Math.floor(((await Deno.stat(reflog)).mtime?.getTime() ?? NaN) / 1000);
    if (!(s > 0)) throw new Error(`Expected a modification time on ${reflog}, received none. Check the file system.`);
    return s;
  };
  const origin = async () => {
    const url = httpsRemote(await run("git", ["remote", "get-url", "origin"]));
    return parseLsRemote(await run("git", ["ls-remote", url, "refs/heads/main"]));
  };
  const [head, reflog, startS, main] = await Promise.all([
    run("git", ["rev-parse", "HEAD"]),
    reflogS(),
    run("systemctl", ["show", "telecast-web", "--property=ExecMainStartTimestamp", "--timestamp=unix"]),
    origin(),
  ]);
  return { head: head.trim(), origin: main, startS: parseStartS(startS), reflogS: reflog };
}

// The journal may hold many lines. Cap the read, and crash at the cap instead of counting a partial window.
const JOURNAL_LINES = 500_000;
// journalctl --lines keeps the newest N lines. N lines back means older lines may be missing.
export function atJournalCap(text: string): boolean {
  return text.split("\n").filter((l) => l !== "").length >= JOURNAL_LINES;
}

async function webJournal(since: string, until: string): Promise<string> {
  const text = await run("journalctl", [
    "--unit=telecast-web.service",
    `--since=${since}`,
    `--until=${until}`,
    `--lines=${JOURNAL_LINES}`,
    "--output=cat",
    "--no-pager",
  ]);
  if (atJournalCap(text)) {
    throw new Error(
      `Expected under ${JOURNAL_LINES} telecast-web journal lines since ${since}, received more. Lower the log volume of telecast-web.`,
    );
  }
  return text;
}

async function backupMtimeMs(): Promise<number | null> {
  try {
    return (await Deno.stat("nightly.dump")).mtime?.getTime() ?? null;
  } catch (e) {
    if (e instanceof Deno.errors.NotFound) return null;
    throw e;
  }
}

export async function dbStats(url: string) {
  let password: string;
  try {
    password = new URL(url).password;
  } catch {
    // The URL holds a password, so the message must not echo it.
    throw new Error("DATABASE_URL is not a valid URL. Expected postgres://user:password@host/db. Fix it in .env.");
  }
  let decoded: string;
  try {
    decoded = decodeURIComponent(password);
  } catch {
    throw new Error("DATABASE_URL's password is not percent-encoded. Expected each % in it written as %25. Fix it in .env.");
  }
  const redact = (msg: string) => password ? msg.replaceAll(password, "***").replaceAll(decoded, "***") : msg;
  // The two counts scan every channel row, in about 100 ms. Postgres cancels the scan when status stops waiting for it.
  const sql = db(url, { max: 1, idle_timeout: 5, connect_timeout: 1, connection: { statement_timeout: PROBE_MS } });
  try {
    const [r] = await sql<{ fresh_s: unknown; refreshed: unknown; failed: unknown; bytes: unknown }[]>`
      select
        extract(epoch from now() - max(last_success_at))::float8 as fresh_s,
        count(*) filter (where greatest(last_success_at, last_error_at) > now() - interval '24 hours')::int as refreshed,
        count(*) filter (
          where last_error_at > now() - interval '24 hours' and last_error_at > coalesce(last_success_at, '-infinity')
        )::int as failed,
        pg_database_size(current_database())::float8 as bytes
      from channel
    `;
    const finite = (v: unknown, min: number) => typeof v === "number" && Number.isFinite(v) && v >= min;
    if (
      !r || !(r.fresh_s === null || finite(r.fresh_s, -SKEW_S)) || !finite(r.refreshed, 0) || !finite(r.failed, 0) ||
      (r.failed as number) > (r.refreshed as number) || !finite(r.bytes, 1)
    ) {
      throw new Error(
        `Expected one row {fresh_s >= -${SKEW_S} or null, 0 <= failed <= refreshed, bytes >= 1}, received ${JSON.stringify(r)}`,
      );
    }
    return { freshS: r.fresh_s as number | null, refreshed: r.refreshed as number, failed: r.failed as number, bytes: r.bytes as number };
  } catch (e) {
    throw new Error(redact(e instanceof Error ? e.message : String(e)));
  } finally {
    await sql.end({ timeout: 1 });
  }
}

if (import.meta.main) {
  const url = Deno.env.get("DATABASE_URL");
  if (!url) {
    throw new Error(
      "DATABASE_URL is missing. Expected a postgres URL in .env. Received undefined. On pc, set DATABASE_URL=postgres:///telecast plus PGHOST, PGUSER, and PGPASSWORD in .env.",
    );
  }
  const [search, stats, curate, fence, cache, refresh, deploy, busy, backup, memory] = await Promise.all([
    measured(`fetching ${SEARCH_URL}`, searchMs),
    measured("querying the channel table", () => dbStats(url)),
    measured("reading systemctl show telecast-curate.service", () => lastRunS("telecast-curate.service")),
    measured("reading the fence line of telecast-web's start from the journal", fenceProbe),
    measured("summing cache/", () => cacheBytes(CACHE_DIRS)),
    measured("reading the last success of telecast-refresh.service", lastRefreshS),
    measured("comparing HEAD, origin/main, and telecast-web's start", deployProbe),
    measured("reading the telecast-web journal for the past hour", async () => countBusy(await webJournal("-1h", "now"))),
    measured("reading nightly.dump", async () => backupAgeS(await backupMtimeMs(), Date.now())),
    measured(
      "reading telecast-web's memory",
      async () => parseMemory(await run("systemctl", ["show", "telecast-web", "--property=MemoryPeak,MemoryMax"])),
    ),
  ]);
  const m: Measurements = { search, db: stats, curate, fence, cache, refresh, deploy, busy, backup, memory };
  // snitch parses from the first line that starts with "{", so a reason line stays on one line.
  for (const [name, r] of Object.entries(m)) if ("error" in r) console.log(`${name}: ${r.error.replace(/\s+/g, " ")}`);
  if ("ok" in stats && stats.ok.freshS === null) console.log("db: no channel has a last_success_at");
  if ("ok" in stats && stats.ok.refreshed === 0) console.log("db: no channel was refreshed in the past 24h");
  if ("ok" in fence && !fence.ok) {
    console.log(`fence: telecast-web logged no "${FENCE_HOLDS}" since its start. Run: journalctl -u telecast-web --grep=^fence:`);
  }
  if ("ok" in deploy) {
    const d = deploy.ok;
    if (servedCommit(d) === null) {
      console.log(
        `deploy: telecast-web started at unix ${d.startS}, before the HEAD reflog changed at unix ${d.reflogS}, so it is stale. Run: sudo systemctl restart telecast-web`,
      );
    } else if (d.head !== d.origin) {
      console.log(`deploy: pc serves ${d.head} but origin/main is ${d.origin}. Push or pull so they match.`);
    }
  }
  if ("ok" in backup && backup.ok === null) {
    console.log("backup: nightly.dump is missing from the repo root. Run: sudo systemctl start telecast-backup");
  }
  if ("ok" in refresh && refresh.ok === null) console.log("refresh: no successful run of telecast-refresh.service in the journal");
  if ("ok" in curate && curate.ok === null) {
    console.log("curate: no run of telecast-curate.service since pc booted. Run: sudo systemctl start telecast-curate");
  }
  const cs = grade(m);
  console.log(
    cs.map((c, i) => `${i ? "," : "{"} ${JSON.stringify(c.name)}: { "0": ${Math.floor(c.score * 100) / 100} }`).join("\n") + "\n}",
  );
  // A probe that timed out may still hold a socket or a child process, so exit at once.
  Deno.exit(cs.some((c) => c.score < 1) ? 1 : 0);
}
