import test from "node:test";
import assert from "node:assert/strict";
import { mkdtemp, readdir, rm } from "node:fs/promises";
import { tmpdir } from "node:os";
import path from "node:path";
import { HTTPClient } from "../src/core/http.js";

test("document byte budget is enforced for a streamed response without Content-Length", async () => {
  const client = new HTTPClient({
    documentLimit: 8,
    fetch: async () => new Response(new Uint8Array(9)),
  });
  await assert.rejects(client.document("https://example.test/page"), /бюджет/);
});

test("credential-bearing source URLs are rejected before network access", async () => {
  let called = false;
  const client = new HTTPClient({
    fetch: async () => {
      called = true;
      return new Response("data");
    },
  });
  await assert.rejects(
    client.document("https://user:password@example.test/playlist"),
    /без имени и пароля/,
  );
  assert.equal(called, false);
});

test("failed segment cannot leave a file that looks successfully downloaded", async () => {
  const folder = await mkdtemp(path.join(tmpdir(), "rezkaload-transport-"));
  try {
    const client = new HTTPClient({
      fetch: async () =>
        new Response("<html>denied</html>", {
          headers: { "Content-Type": "text/html" },
        }),
    });
    await assert.rejects(
      client.segment(
        "https://example.test/segment.ts",
        path.join(folder, "segment"),
        {},
      ),
      /страницу ошибки/,
    );
    assert.deepEqual(await readdir(folder), []);
  } finally {
    await rm(folder, { recursive: true, force: true });
  }
});

test("partial 206 segment is not accepted as a full video segment and is not retried", async () => {
  const folder = await mkdtemp(path.join(tmpdir(), "rezkaload-206-"));
  let calls = 0;
  try {
    const client = new HTTPClient({
      fetch: async () => {
        calls++;
        return new Response(new Uint8Array(376), { status: 206 });
      },
    });
    await assert.rejects(
      client.segment(
        "https://example.test/segment.ts",
        path.join(folder, "segment"),
        {},
      ),
      /206/,
    );
    assert.equal(calls, 1);
    assert.deepEqual(await readdir(folder), []);
  } finally {
    await rm(folder, { recursive: true, force: true });
  }
});
