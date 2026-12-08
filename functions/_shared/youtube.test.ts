import { assert, assertEquals, assertRejects } from "@std/assert";
import { preferUulfFeedUrl, resolveYoutubeFeedUrl } from "./youtube.ts";

// Answers a HEAD probe with `head` and a GET with `body`. A head of 404 takes the fallback to the channel_id URL.
const stub = (body: string, head = 200): typeof fetch =>
  ((_i: RequestInfo | URL, init?: RequestInit) =>
    Promise.resolve(init?.method === "HEAD" ? new Response(null, { status: head }) : new Response(body))) as typeof fetch;

Deno.test("preferUulfFeedUrl: a probe that throws rejects, and a timeout names the URL", async () => {
  const rows: [string, Error, string][] = [
    ["network error", new Error("network down"), "network down"],
    [
      "timeout",
      new DOMException("signal timed out", "TimeoutError"),
      "Timed out after 3000 ms probing https://www.youtube.com/feeds/videos.xml?playlist_id=UULFabc",
    ],
  ];
  for (const [name, err, message] of rows) {
    const f = (() => Promise.reject(err)) as typeof fetch;
    await assertRejects(() => preferUulfFeedUrl("UCabc", f), Error, message, name);
  }
});

Deno.test("direct /channel/UC... probes UULF and returns playlist_id form", async () => {
  const r = await resolveYoutubeFeedUrl("https://www.youtube.com/channel/UCdBXOyqr8cDshsp7kcKDAkg", stub(""));
  assertEquals(r, { url: "https://www.youtube.com/feeds/videos.xml?playlist_id=UULFdBXOyqr8cDshsp7kcKDAkg" });
});

Deno.test("direct /channel/UC... falls back to channel_id when UULF 404s", async () => {
  const r = await resolveYoutubeFeedUrl("https://www.youtube.com/channel/UCdBXOyqr8cDshsp7kcKDAkg", stub("", 404));
  assertEquals(r, { url: "https://www.youtube.com/feeds/videos.xml?channel_id=UCdBXOyqr8cDshsp7kcKDAkg" });
});

Deno.test("@handle resolves via canonical link, prefers UULF", async () => {
  const html = `<html><head><link rel="canonical" href="https://www.youtube.com/channel/UCdBXOyqr8cDshsp7kcKDAkg"></head></html>`;
  const r = await resolveYoutubeFeedUrl("https://www.youtube.com/@AtriocClips", stub(html));
  assertEquals(r, { url: "https://www.youtube.com/feeds/videos.xml?playlist_id=UULFdBXOyqr8cDshsp7kcKDAkg" });
});

Deno.test("@handle resolves via channelId JSON, prefers UULF", async () => {
  const html = `garbage "channelId":"UCabc_def-123" garbage`;
  const r = await resolveYoutubeFeedUrl("https://www.youtube.com/@foo", stub(html));
  assertEquals(r, { url: "https://www.youtube.com/feeds/videos.xml?playlist_id=UULFabc_def-123" });
});

Deno.test("@handle with no UC... anywhere returns detailed error", async () => {
  const html = `<html><body>consent wall, please log in</body></html>`;
  const r = await resolveYoutubeFeedUrl("https://www.youtube.com/@foo", stub(html));
  assert("error" in r);
  assert(r.error.includes("https://www.youtube.com/@foo"));
  assert(r.error.includes("consent wall"));
});

Deno.test("non-youtube URL passes through", async () => {
  const r = await resolveYoutubeFeedUrl("https://example.com/feed.xml", stub(""));
  assertEquals(r, { url: "https://example.com/feed.xml" });
});

Deno.test("/feeds/ URL with channel_id=UC... gets rewritten to playlist_id=UULF...", async () => {
  const url = "https://www.youtube.com/feeds/videos.xml?channel_id=UCdBXOyqr8cDshsp7kcKDAkg";
  const r = await resolveYoutubeFeedUrl(url, stub(""));
  assertEquals(r, { url: "https://www.youtube.com/feeds/videos.xml?playlist_id=UULFdBXOyqr8cDshsp7kcKDAkg" });
});

Deno.test("/feeds/ URL with channel_id=UC... falls back to original on UULF 404", async () => {
  const url = "https://www.youtube.com/feeds/videos.xml?channel_id=UCdBXOyqr8cDshsp7kcKDAkg";
  const r = await resolveYoutubeFeedUrl(url, stub("", 404));
  assertEquals(r, { url });
});

Deno.test("/feeds/ URL with playlist_id=UULF... passes through", async () => {
  const url = "https://www.youtube.com/feeds/videos.xml?playlist_id=UULFdBXOyqr8cDshsp7kcKDAkg";
  const r = await resolveYoutubeFeedUrl(url, stub(""));
  assertEquals(r, { url });
});

Deno.test("channelId JSON wins over stray /channel/UC... in page body", async () => {
  const html = `href="/channel/UCjunk_garbage" later... "channelId":"UCgood_real_id" more`;
  const r = await resolveYoutubeFeedUrl("https://www.youtube.com/@foo", stub(html));
  assertEquals(r, { url: "https://www.youtube.com/feeds/videos.xml?playlist_id=UULFgood_real_id" });
});

Deno.test("@handle page timeout throws with URL and timeout in ms", async () => {
  const f = (() => Promise.reject(new DOMException("signal timed out", "TimeoutError"))) as typeof fetch;
  let msg = "";
  try {
    await resolveYoutubeFeedUrl("https://www.youtube.com/@slow", f);
  } catch (err) {
    msg = (err as Error).message;
  }
  assertEquals(msg, "Timed out after 10000 ms fetching https://www.youtube.com/@slow");
});
