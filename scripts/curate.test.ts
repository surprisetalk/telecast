import { assertEquals, assertThrows } from "@std/assert";
import { parseCuration, selectFeatured } from "./curate.ts";

Deno.test("selectFeatured: priority is featured, deduped", () => {
  assertEquals(selectFeatured({ priority: [] }, new Set()), new Set());
  assertEquals(selectFeatured({ priority: ["f", "e", "f"] }, new Set(["e", "f"])), new Set(["e", "f"]));
});

Deno.test("parseCuration: the committed curation.json parses", async () => {
  const c = parseCuration(await Deno.readTextFile(new URL("./curation.json", import.meta.url)));
  assertEquals(c.priority.length > 0, true);
});

Deno.test("parseCuration: non-object JSON names the file, expected shape, and received value", () => {
  for (const text of ["null", "[]", "3"]) {
    assertThrows(() => parseCuration(text), Error, `curation.json: expected an object {"priority": [...]}, got ${text}`);
  }
});

Deno.test("parseCuration: a JSON syntax error names the file and the fix", () => {
  assertThrows(() => parseCuration(`{"priority": [}`), Error, "curation.json: expected valid JSON, received a parse error: ");
  assertThrows(() => parseCuration(`{"priority": [}`), Error, ". Fix the syntax in scripts/curation.json.");
});

Deno.test("selectFeatured: priority id with no channel row throws naming the id", () => {
  assertThrows(
    () => selectFeatured({ priority: ["UCdead", "UClive"] }, new Set(["UClive"])),
    Error,
    "curation.json: priority id UCdead matches no channel row",
  );
});
