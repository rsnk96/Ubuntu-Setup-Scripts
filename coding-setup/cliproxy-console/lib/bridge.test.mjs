import test from "node:test";
import assert from "node:assert/strict";
import {
  enrichUsageResponse,
  getEarliestPoolReset,
  injectRateLimitHeaders,
} from "./bridge.mjs";

test("enrichUsageResponse fills missing 5h resets_at from 7d window", () => {
  const raw = JSON.stringify({
    five_hour: { utilization: 0.0, resets_at: null },
    seven_day: { utilization: 100.0, resets_at: "2026-10-25T12:00:00.000Z" },
    limits: [
      { kind: "session", percent: 0, resets_at: null },
      { kind: "weekly_all", percent: 100, resets_at: "2026-10-25T12:00:00.000Z" },
    ],
  });

  const enriched = JSON.parse(enrichUsageResponse(raw, [], null));
  assert.equal(enriched.five_hour.resets_at, "2026-10-25T12:00:00.000Z");
  assert.equal(enriched.limits[0].resets_at, "2026-10-25T12:00:00.000Z");
});

test("enrichUsageResponse uses auth-file cooldown if available", () => {
  const raw = JSON.stringify({
    five_hour: { utilization: 0.0, resets_at: null },
    seven_day: { utilization: 0.0, resets_at: null },
  });

  const files = [
    {
      auth_index: "idx-123",
      cooldowns: [{ retry_at: "2026-10-26T15:00:00.000Z" }],
    },
  ];

  const enriched = JSON.parse(enrichUsageResponse(raw, files, "idx-123"));
  assert.equal(enriched.five_hour.resets_at, "2026-10-26T15:00:00.000Z");
  assert.equal(enriched.seven_day.resets_at, "2026-10-26T15:00:00.000Z");
});

test("getEarliestPoolReset finds earliest future timestamp across accounts", () => {
  const now = 1700000000000;
  const files = [
    {
      id: "acc1",
      cooldowns: [{ retry_at: new Date(now + 7200 * 1000).toISOString() }], // +2h
    },
    {
      id: "acc2",
      quota: {
        signals: {
          "Anthropic-Ratelimit-Unified-5h-Reset": String(Math.floor((now + 1800 * 1000) / 1000)), // +30m
        },
      },
    },
  ];

  const reset = getEarliestPoolReset(files, now);
  assert.equal(reset.epochSeconds, Math.floor((now + 1800 * 1000) / 1000));
  assert.equal(reset.retryAfterSeconds, 1800);
});

test("injectRateLimitHeaders sets rate limit and retry-after headers", () => {
  const initial = { "content-type": "application/json" };
  const resetInfo = {
    epochSeconds: 1792864800,
    retryAfterSeconds: 3600,
  };

  const headers = injectRateLimitHeaders(initial, resetInfo);
  assert.equal(headers["anthropic-ratelimit-unified-reset"], "1792864800");
  assert.equal(headers["anthropic-ratelimit-unified-5h-reset"], "1792864800");
  assert.equal(headers["retry-after"], "3600");
  assert.match(headers["access-control-expose-headers"], /Retry-After/);
});
