/**
 * Bridge utilities for T3 Code integration.
 *
 * 1. Usage limits enrichment:
 *    When T3 queries Anthropic /usage through /v0/management/api-call, Anthropic
 *    returns resets_at: null if 5-hour session utilization is 0%. T3 then treats
 *    resetsAt as undefined. We enrich the payload with the soonest reset
 *    (from 7-day window, cooldowns, or signals) so T3 knows when the account
 *    recovers.
 *
 * 2. 429 Rate limit header injection:
 *    When Claude Code requests /v1/messages and hits 429 (or all pool candidates
 *    are in cooldown), CLIProxy strips or does not set Anthropic-Ratelimit-Unified-*
 *    and Retry-After headers. We inject those headers using the earliest reset
 *    in the pool so Claude Code emits a rate_limit_event with resetsAt, allowing
 *    T3's autoResumeLimitedThreads to schedule a resume.
 */

export function enrichUsageResponse(bodyInput, authFiles = [], authIndex = null) {
  let body;
  try {
    body = typeof bodyInput === "string" ? JSON.parse(bodyInput) : bodyInput;
  } catch {
    return bodyInput;
  }
  if (!body || typeof body !== "object") return bodyInput;

  // Find matching auth file if authIndex is provided
  const file = authFiles.find(
    (f) => String(f.auth_index || f.authIndex || "") === String(authIndex || "")
  );

  // Collect potential fallback reset times
  const candidates = [];

  // Check file cooldowns
  if (Array.isArray(file?.cooldowns)) {
    for (const cd of file.cooldowns) {
      if (cd.retry_at && !Number.isNaN(Date.parse(cd.retry_at))) {
        candidates.push(Date.parse(cd.retry_at));
      }
    }
  }

  // Check file quota signals
  const signals = file?.quota?.signals || {};
  for (const key of [
    "Anthropic-Ratelimit-Unified-Reset",
    "Anthropic-Ratelimit-Unified-5h-Reset",
    "Anthropic-Ratelimit-Unified-7d-Reset",
  ]) {
    const val = Number(signals[key]);
    if (Number.isFinite(val) && val > 1_000_000_000) {
      candidates.push(val < 10_000_000_000 ? val * 1000 : val);
    }
  }

  // Check upstream body windows
  if (body.seven_day?.resets_at) {
    const ms = Date.parse(body.seven_day.resets_at);
    if (!Number.isNaN(ms)) candidates.push(ms);
  }
  if (body.five_hour?.resets_at) {
    const ms = Date.parse(body.five_hour.resets_at);
    if (!Number.isNaN(ms)) candidates.push(ms);
  }

  // Best fallback is the soonest future reset, or soonest reset overall
  const now = Date.now();
  const future = candidates.filter((ms) => ms > now).sort((a, b) => a - b);
  const bestResetMs = future[0] ?? candidates.sort((a, b) => a - b)[0] ?? null;
  const bestResetIso = bestResetMs ? new Date(bestResetMs).toISOString() : null;

  if (bestResetIso) {
    if (body.five_hour && !body.five_hour.resets_at) {
      body.five_hour.resets_at = bestResetIso;
    }
    if (body.seven_day && !body.seven_day.resets_at) {
      body.seven_day.resets_at = bestResetIso;
    }
    if (Array.isArray(body.limits)) {
      for (const limit of body.limits) {
        if (!limit.resets_at) {
          limit.resets_at = bestResetIso;
        }
      }
    }
  }

  return typeof bodyInput === "string" ? JSON.stringify(body) : body;
}

export function getEarliestPoolReset(authFiles = [], now = Date.now()) {
  const candidates = [];

  for (const file of authFiles) {
    if (file.disabled) continue;

    // Cooldown retry_at
    if (Array.isArray(file.cooldowns)) {
      for (const cd of file.cooldowns) {
        if (cd.retry_at) {
          const ms = Date.parse(cd.retry_at);
          if (!Number.isNaN(ms) && ms > now) candidates.push(ms);
        }
      }
    }

    if (file.next_retry_after) {
      const ms = Date.parse(file.next_retry_after);
      if (!Number.isNaN(ms) && ms > now) candidates.push(ms);
    }

    // Signals in quota or model_quotas
    const signalSources = [file.quota?.signals, file.quota];
    if (file.model_quotas && typeof file.model_quotas === "object") {
      for (const mq of Object.values(file.model_quotas)) {
        if (mq?.signals) signalSources.push(mq.signals);
      }
    }

    for (const src of signalSources) {
      if (!src || typeof src !== "object") continue;
      for (const key of [
        "Anthropic-Ratelimit-Unified-5h-Reset",
        "Anthropic-Ratelimit-Unified-7d-Reset",
        "Anthropic-Ratelimit-Unified-Reset",
      ]) {
        const val = Number(src[key]);
        if (Number.isFinite(val) && val > 1_000_000_000) {
          const ms = val < 10_000_000_000 ? val * 1000 : val;
          if (ms > now) candidates.push(ms);
        }
      }
    }
  }

  candidates.sort((a, b) => a - b);
  const targetMs = candidates[0] ?? (now + 3600 * 1000); // fallback to 1 hour if pool state unknown
  const epochSeconds = Math.ceil(targetMs / 1000);
  const retryAfterSeconds = Math.max(1, epochSeconds - Math.floor(now / 1000));

  return {
    epochSeconds,
    isoString: new Date(targetMs).toISOString(),
    retryAfterSeconds,
  };
}

export function injectRateLimitHeaders(existingHeaders = {}, resetInfo) {
  const headers = { ...existingHeaders };
  const epochStr = String(resetInfo.epochSeconds);
  const retryAfterStr = String(resetInfo.retryAfterSeconds);

  headers["anthropic-ratelimit-unified-reset"] = epochStr;
  headers["anthropic-ratelimit-unified-5h-reset"] = epochStr;
  headers["anthropic-ratelimit-unified-7d-reset"] = epochStr;
  headers["anthropic-ratelimit-unified-status"] = "rejected";
  headers["retry-after"] = retryAfterStr;

  // Ensure client JS and tools can read these headers through CORS
  const existingExpose = headers["access-control-expose-headers"] || "";
  const extraExpose = [
    "Retry-After",
    "Anthropic-Ratelimit-Unified-Reset",
    "Anthropic-Ratelimit-Unified-5h-Reset",
    "Anthropic-Ratelimit-Unified-7d-Reset",
    "Anthropic-Ratelimit-Unified-Status",
  ];
  const exposeSet = new Set(
    existingExpose
      .split(",")
      .map((s) => s.trim())
      .filter(Boolean)
  );
  for (const h of extraExpose) exposeSet.add(h);
  headers["access-control-expose-headers"] = Array.from(exposeSet).join(", ");

  return headers;
}
