import { assertEquals, assertThrows } from "@std/assert";
import { parseCuration, selectFeatured } from "./curate.ts";

Deno.test("selectFeatured: priority is featured, deduped and sorted", () => {
  assertEquals(selectFeatured({ priority: [] }, new Set()), []);
  assertEquals(selectFeatured({ priority: ["f", "e", "f"] }, new Set(["e", "f"])), ["e", "f"]);
});

Deno.test("parseCuration: non-object JSON names the file, expected shape, and received value", () => {
  for (const text of ["null", "[]", "3"]) {
    assertThrows(() => parseCuration(text), Error, `curation.json: expected an object {"priority": [...]}, got ${text}`);
  }
});

Deno.test("selectFeatured: priority id with no channel row throws naming the id", () => {
  assertThrows(
    () => selectFeatured({ priority: ["UCdead", "UClive"] }, new Set(["UClive"])),
    Error,
    "curation.json: priority id UCdead matches no channel row",
  );
});
