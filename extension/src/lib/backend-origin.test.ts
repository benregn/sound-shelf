import { afterEach, describe, expect, it, vi } from "vitest";

import {
  backendApiEndpoint,
  backendHostPermission,
  backendLibraryUrl,
  configuredBackendOrigin,
  parseBackendOrigin,
} from "./backend-origin";

afterEach(() => {
  vi.unstubAllEnvs();
});

describe("parseBackendOrigin", () => {
  it.each([undefined, null, "", "   ", "\t\n "])(
    "reports missing configuration for %j",
    (raw) => {
      expect(parseBackendOrigin(raw)).toEqual({ kind: "missing" });
    }
  );

  it.each([
    ["https://sound.example.com", "https://sound.example.com"],
    ["https://sound.example.com/", "https://sound.example.com"],
    ["https://Sound.Example.COM:8443/", "https://sound.example.com:8443"],
    ["https://sound.example.com:443", "https://sound.example.com"],
    ["https://localhost:4000", "https://localhost:4000"],
    ["http://localhost:4000", "http://localhost:4000"],
    ["http://localhost", "http://localhost"],
    ["http://127.0.0.1:4000", "http://127.0.0.1:4000"],
    ["http://dev.localhost:8080", "http://dev.localhost:8080"],
    [" http://localhost:4000 ", "http://localhost:4000"],
    ["http://0x7f000001:4000", "http://127.0.0.1:4000"],
    ["http://127.1:4000", "http://127.0.0.1:4000"],
    ["http://0177.0.0.1:4000", "http://127.0.0.1:4000"],
  ])("accepts %j as origin %j", (raw, origin) => {
    expect(parseBackendOrigin(raw)).toEqual({ kind: "origin", origin });
  });

  it.each([
    "http://sound.example.com",
    "http://localhost.evil.com",
    "http://192.168.1.10:4000",
    "http://127.example.test:4000",
    "http://127.example.com",
    "http://127.0.0.1.evil.test",
    "http://1270.0.0.1",
    "http://128.0.0.1",
    "http://.localhost:4000",
    "http://foo..localhost:4000",
    "https://foo..bar.com",
    "https://example.com.",
    "https://example..com",
    "https://.example.com",
    "https://exa_mple.com",
    "https://-example.com",
    "https://user@sound.example.com",
    "https://user:pass@sound.example.com",
    "https://sound.example.com/api",
    "https://sound.example.com/api/audiobooks",
    "https://sound.example.com//",
    "https://sound.example.com?x=1",
    "https://sound.example.com?",
    "https://sound.example.com#",
    "https://sound.example.com#frag",
    "*://sound.example.com",
    "https://*.sound.example.com",
    "https://sound.*.example.com",
    "ftp://sound.example.com",
    "file:///tmp/x",
    "data:text/plain,x",
    "sound.example.com",
    "//sound.example.com",
    "https://sound.example.com:99999",
    "http://[::1]:4000",
    "https://sound example.com",
    "https://sound.example.com:4000x",
  ])("rejects %j", (raw) => {
    expect(parseBackendOrigin(raw)).toEqual({ kind: "invalid" });
  });
});

describe("backendHostPermission", () => {
  it.each([
    ["https://sound.example.com", "https://sound.example.com/*"],
    ["https://sound.example.com:8443", "https://sound.example.com/*"],
    ["http://localhost:4000", "http://localhost/*"],
    ["http://127.0.0.1:4000", "http://127.0.0.1/*"],
  ])("derives %j from %j", (origin, pattern) => {
    // The permission cannot express the origin's port: the pattern covers
    // every port on the exact configured scheme and hostname.
    expect(backendHostPermission(origin)).toBe(pattern);
  });
});

describe("backend URLs", () => {
  it("keeps the configured port in API and library URLs", () => {
    expect(backendApiEndpoint("https://sound.example.com:8443")).toBe(
      "https://sound.example.com:8443/api/audiobooks"
    );
    expect(backendLibraryUrl("https://sound.example.com:8443")).toBe(
      "https://sound.example.com:8443/audiobooks"
    );
    expect(backendApiEndpoint("http://localhost:4000")).toBe(
      "http://localhost:4000/api/audiobooks"
    );
    expect(backendLibraryUrl("http://localhost:4000")).toBe(
      "http://localhost:4000/audiobooks"
    );
  });
});

describe("configuredBackendOrigin", () => {
  it("parses the environment value", () => {
    vi.stubEnv("WXT_SOUND_SHELF_BACKEND_ORIGIN", "https://sound.test:8443");
    expect(configuredBackendOrigin()).toEqual({
      kind: "origin",
      origin: "https://sound.test:8443",
    });
  });

  it("reports a missing value", () => {
    expect(configuredBackendOrigin()).toEqual({ kind: "missing" });
  });

  it("reports an invalid value", () => {
    vi.stubEnv("WXT_SOUND_SHELF_BACKEND_ORIGIN", "https://x.test/path");
    expect(configuredBackendOrigin()).toEqual({ kind: "invalid" });
  });
});
