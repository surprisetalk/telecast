const UULF_PROBE_TIMEOUT_MS = 3_000;
const HANDLE_PAGE_TIMEOUT_MS = 10_000;

export async function preferUulfFeedUrl(ucId: string, fetcher: typeof fetch): Promise<string> {
  const uulf = `https://www.youtube.com/feeds/videos.xml?playlist_id=UULF${ucId.slice(2)}`;
  // NOTE: A probe that throws fails the resolve, and only a non-ok answer falls back to the channel_id feed. That feed includes Shorts:
  // refresh would upsert them for good, and the proxy would cache the fallback URL for days. A throw fails one refresh of the channel,
  // which the next run retries, and the proxy answers 500. Alternative: fall back and log the URL and the error. Shorts then enter on
  // every network blip.
  let res: Response;
  try {
    res = await fetcher(uulf, { method: "HEAD", signal: AbortSignal.timeout(UULF_PROBE_TIMEOUT_MS) });
  } catch (err) {
    if (err instanceof DOMException && err.name === "TimeoutError") {
      throw new Error(`Timed out after ${UULF_PROBE_TIMEOUT_MS} ms probing ${uulf}`);
    }
    throw err;
  }
  if (res.ok) return uulf;
  return `https://www.youtube.com/feeds/videos.xml?channel_id=${ucId}`;
}

export async function resolveYoutubeFeedUrl(rawUrl: string, fetcher: typeof fetch): Promise<{ url: string } | { error: string }> {
  const u = URL.parse(rawUrl);
  if (!u) return { url: rawUrl };
  if (!/(^|\.)youtube\.com$/.test(u.hostname)) return { url: rawUrl };
  if (u.pathname.startsWith("/feeds/")) {
    const cid = u.searchParams.get("channel_id");
    if (cid && /^UC[\w-]+$/.test(cid)) return { url: await preferUulfFeedUrl(cid, fetcher) };
    return { url: rawUrl };
  }
  const channelMatch = u.pathname.match(/^\/channel\/(UC[\w-]+)/);
  if (channelMatch) return { url: await preferUulfFeedUrl(channelMatch[1]!, fetcher) };
  const isHandle = u.pathname.startsWith("/@") || u.pathname.startsWith("/c/") || u.pathname.startsWith("/user/");
  if (!isHandle) return { url: rawUrl };
  const pageUrl = `https://www.youtube.com${u.pathname}`;
  // The timeout signal also covers the body read, so the read stays in the try.
  let html: string;
  try {
    const res = await fetcher(pageUrl, {
      signal: AbortSignal.timeout(HANDLE_PAGE_TIMEOUT_MS),
      headers: {
        "user-agent": "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0 Safari/537.36",
        "accept-language": "en-US,en;q=0.9",
      },
    });
    if (!res.ok) return { error: `Failed to resolve YouTube handle page ${pageUrl}: HTTP ${res.status} ${res.statusText}` };
    html = await res.text();
  } catch (err) {
    if (err instanceof DOMException && err.name === "TimeoutError") {
      throw new Error(`Timed out after ${HANDLE_PAGE_TIMEOUT_MS} ms fetching ${pageUrl}`);
    }
    throw err;
  }
  const patterns = [
    /"channelId":"(UC[\w-]+)"/,
    /"externalId":"(UC[\w-]+)"/,
    /"browseId":"(UC[\w-]+)"/,
    /<link rel="canonical" href="https?:\/\/(?:www\.)?youtube\.com\/channel\/(UC[\w-]+)"/,
    /<meta itemprop="(?:identifier|channelId)" content="(UC[\w-]+)"/,
    /\/channel\/(UC[\w-]+)/,
  ];
  let id: string | undefined;
  for (const p of patterns) {
    const m = html.match(p);
    if (m) {
      id = m[1];
      break;
    }
  }
  if (!id) {
    const snippet = html.slice(0, 200).replace(/\s+/g, " ").trim();
    return {
      error:
        `Could not extract channelId from ${pageUrl} (HTML ${html.length} bytes). Tried ${patterns.length} patterns including "channelId":"UC...", canonical link, /channel/UC... sweep. First 200 chars: ${snippet}`,
    };
  }
  return { url: await preferUulfFeedUrl(id, fetcher) };
}
