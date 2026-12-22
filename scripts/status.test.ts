import { assertEquals, assertRejects, assertThrows } from "@std/assert";
import {
  atJournalCap,
  backupAgeS,
  cacheBytes,
  countBusy,
  grade,
  httpsRemote,
  lastFinishAgeS,
  lastRunAgeS,
  Measurements,
  parseInvocationId,
  parseLsRemote,
  parseMemory,
  parseStartS,
  parseStats,
  run,
  servedCommit,
} from "./status.ts";

const healthy: Measurements = {
  search: { ok: 400 },
  stats: { ok: { freshS: 300, refreshed: 1000, failed: 100, bytes: 5e9 } },
  curate: { ok: 3600 },
  fence: { ok: true },
  cache: { ok: 1e9 },
  refresh: { ok: 300 },
  deploy: { ok: { head: "a".repeat(40), origin: "a".repeat(40), startS: 200, reflogS: 100 } },
  busy: { ok: 2 },
  backup: { ok: 3600 },
  memory: { ok: { peakBytes: 0.9e9, maxBytes: 2e9 } },
};
const scores = (m: Measurements) => grade(m).map((c) => Math.round(c.score * 100) / 100);

Deno.test("grade: healthy production passes every condition", () => {
  assertEquals(scores(healthy), [2, 3, 1.13, 48, 10, 1, 3, 1, 5, 26, 2, 5]);
});

Deno.test("grade: each failure mode scores below 1.0", () => {
  assertEquals(
    scores({
      search: { ok: 1600 },
      stats: { ok: { freshS: 8_488_777, refreshed: 10, failed: 5, bytes: 100e9 } },
      curate: { ok: null },
      fence: { ok: false },
      cache: { ok: 10e9 },
      refresh: { ok: 1800 },
      deploy: { ok: { head: "a".repeat(40), origin: "b".repeat(40), startS: 200, reflogS: 100 } },
      busy: { ok: 20 },
      backup: { ok: 52 * 3600 },
      memory: { ok: { peakBytes: 1.9e9, maxBytes: 2e9 } },
    }),
    [0.5, 0, 0.63, 0, 0.5, 0, 0.5, 0, 0.5, 0.5, 0.95, 0.5],
  );
});

Deno.test("grade: errors and empty data score 0", () => {
  assertEquals(
    scores({
      search: { error: "HTTP 500" },
      stats: { error: "connect ECONNREFUSED" },
      curate: { error: "HTTP 403" },
      fence: { error: "HTTP 500" },
      cache: { error: "EACCES" },
      refresh: { ok: null },
      deploy: { error: "git failed" },
      busy: { error: "journalctl failed" },
      backup: { ok: null },
      memory: { error: "systemctl failed" },
    }),
    [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0],
  );
  assertEquals(scores({ ...healthy, stats: { ok: { freshS: null, refreshed: 0, failed: 0, bytes: 5e9 } } }), [
    2,
    0,
    0,
    48,
    10,
    1,
    3,
    1,
    5,
    26,
    2,
    5,
  ]);
});

Deno.test("grade: a non-finite score throws instead of printing invalid JSON", () => {
  assertThrows(() => grade({ ...healthy, stats: { ok: { freshS: 300, refreshed: 1000, failed: 100, bytes: 0 } } }), Error, "Infinity");
  assertThrows(() => grade({ ...healthy, search: { ok: NaN } }), Error, "NaN");
});

Deno.test("run: a --grep with no match is empty output, and any other failure throws", async () => {
  assertEquals(await run("sh", ["-c", "exit 1", "--grep=x"]), "");
  await assertRejects(() => run("sh", ["-c", "exit 1"]), Error, "to exit 0");
  await assertRejects(() => run("sh", ["-c", "echo bad >&2; exit 1", "--grep=x"]), Error, "bad");
});

Deno.test("parseStats: reads refresh's line, and a missing or malformed line throws", () => {
  const line = (o: object) => `stats: ${JSON.stringify({ fresh_at: 1000, refreshed: 9, failed: 2, bytes: 5, ...o })}\n`;
  assertEquals(parseStats(line({}), 1_300_000), { freshS: 300, refreshed: 9, failed: 2, bytes: 5 });
  assertEquals(parseStats(line({ fresh_at: null }), 1_300_000).freshS, null);
  for (const bad of ["", "stats: null", "stats: {", line({ failed: 10 }), line({ bytes: 0 }), line({ refreshed: "9" })]) {
    assertThrows(() => parseStats(bad, 1_300_000), Error, "Expected telecast-refresh to log stats:");
  }
  assertThrows(() => parseStats(line({ fresh_at: 2000 }), 1_300_000), Error, "clock");
});

Deno.test("parseInvocationId: reads the id of telecast-web's run, and a stopped unit throws", () => {
  assertEquals(parseInvocationId("InvocationID=3b80c764bf624adab32f18cefdc7b77a\n"), "3b80c764bf624adab32f18cefdc7b77a");
  assertThrows(() => parseInvocationId("InvocationID=\n"), Error, "Check that telecast-web is running");
});

Deno.test("cacheBytes: sums files and skips an entry that vanished or dangles", async () => {
  const dir = await Deno.makeTempDir();
  try {
    await Deno.writeTextFile(`${dir}/a`, "12345");
    await Deno.symlink(`${dir}/gone`, `${dir}/dangling`);
    assertEquals(await cacheBytes([dir]), 5);
  } finally {
    await Deno.remove(dir, { recursive: true });
  }
});

Deno.test("lastFinishAgeS: reads the age of a unit's last finished job from journalctl JSON", () => {
  const now = 1_792_675_600_000;
  const line = JSON.stringify({ UNIT: "telecast-curate.service", __REALTIME_TIMESTAMP: "1792675500548570" });
  assertEquals(Math.round(lastFinishAgeS("telecast-curate.service", line + "\n", now)!), 99);
  assertEquals(lastFinishAgeS("telecast-curate.service", "", now), null);
  assertThrows(() => lastFinishAgeS("telecast-curate.service", "-- No entries --", now), Error, "Expected journalctl JSON");
  assertThrows(
    () => lastFinishAgeS("telecast-curate.service", JSON.stringify({ __REALTIME_TIMESTAMP: "1892675500548570" }), now),
    Error,
    "clock",
  );
});

Deno.test("lastRunAgeS: reads the age of a unit's last run from systemctl show, and a failed or running run throws", () => {
  const now = 1_794_805_326_000;
  const show = (state: string, result: string, exit: string, load = "loaded") =>
    `LoadState=${load}\nActiveState=${state}\nResult=${result}\nExecMainExitTimestamp=${exit}\n`;
  assertEquals(lastRunAgeS("telecast-curate.service", show("inactive", "success", "@1794805226"), now), 100);
  assertEquals(lastRunAgeS("telecast-curate.service", show("inactive", "success", ""), now), null);
  assertThrows(() => lastRunAgeS("telecast-curate.service", show("failed", "exit-code", "@1794805226"), now), Error, "Result=exit-code");
  assertThrows(() => lastRunAgeS("telecast-curate.service", show("activating", "success", ""), now), Error, "in progress");
  assertThrows(() => lastRunAgeS("telecast-curate.service", show("inactive", "success", "@1894805226"), now), Error, "clock");
  assertThrows(
    () => lastRunAgeS("telecast-curate.service", show("inactive", "success", "", "not-found"), now),
    Error,
    "LoadState=not-found",
  );
  assertThrows(
    () => lastRunAgeS("telecast-curate.service", "garbage\n" + show("inactive", "success", "@1794805226"), now),
    Error,
    "KEY=value",
  );
});

Deno.test("deploy: a web process older than the HEAD reflog serves no known commit", () => {
  assertEquals(servedCommit({ head: "abc", startS: 200, reflogS: 200 }), "abc");
  assertEquals(servedCommit({ head: "abc", startS: 199, reflogS: 200 }), null);
  assertEquals(parseStartS("ExecMainStartTimestamp=@1793518068\n"), 1793518068);
  assertThrows(() => parseStartS("ExecMainStartTimestamp=\n"), Error, "Expected");
  const sha = "e70f926399d4b1a3673ce4ecbb1248fcfbdb7022";
  assertEquals(parseLsRemote(`${sha}\trefs/heads/main\n`), sha);
  assertThrows(() => parseLsRemote(""), Error, "git ls-remote");
  assertEquals(httpsRemote("git@github.com:surprisetalk/telecast.git\n"), "https://github.com/surprisetalk/telecast.git");
  assertEquals(httpsRemote("https://github.com/surprisetalk/telecast"), "https://github.com/surprisetalk/telecast");
  assertThrows(() => httpsRemote("git@gitlab.com:a/b.git"), Error, "origin");
});

Deno.test("countBusy: counts busy lines in the window", () => {
  assertEquals(countBusy("busy: http://a\nnot busy: x\nbusy:http://b\n"), 2);
  assertEquals(countBusy(""), 0);
});

Deno.test("backupAgeS: a missing file is null and a future mtime throws", () => {
  assertEquals(backupAgeS(null, 1e12), null);
  assertEquals(backupAgeS(1e12 - 5000, 1e12), 5);
  assertThrows(() => backupAgeS(1e12 + 1e7, 1e12), Error, "clock");
});

Deno.test("atJournalCap: a full read may have lost older lines", () => {
  assertEquals(atJournalCap("a\n".repeat(499_999)), false);
  assertEquals(atJournalCap("a\n".repeat(500_000)), true);
});

Deno.test("parseMemory: reads MemoryPeak and MemoryMax, and an unset value throws", () => {
  assertEquals(parseMemory("MemoryPeak=39432192\nMemoryMax=2147483648\n"), { peakBytes: 39432192, maxBytes: 2147483648 });
  assertThrows(() => parseMemory("MemoryPeak=[not set]\nMemoryMax=infinity\n"), Error, "Expected");
});
