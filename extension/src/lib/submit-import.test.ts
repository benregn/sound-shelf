import { afterEach, describe, expect, it, vi } from "vitest";

import type { SerializedValue } from "./audiobook";
import type { BackendOriginParse } from "./backend-origin";
import type { Logger } from "./log";
import type { ImportSubmission } from "./submit-import";
import { SUBMIT_IMPORT_TIMEOUT_MS, submitImport } from "./submit-import";

const config: BackendOriginParse = {
  kind: "origin",
  origin: "https://sound.test:8443",
};

const baseInput: ImportSubmission = {
  author: "  A. Writer  ",
  coverUrl: "",
  playlistUrl: "https://media.example.com/book/playlist.m3u8",
  series: "",
  sourcePageUrl: "https://example.com/books/the-long-book",
  title: " The Long Book ",
};

const acceptedId = "01900000-0000-7000-8000-000000000001";

// Mirrors the native backend create fixture: the fixed status projection
// plus identity and web_path.
const validAcceptedBody = () => ({
  data: {
    attributes: {
      activity: null,
      audio_error: null,
      cover_warning: null,
      execution_status: {
        activity: null,
        last_error: null,
        status: "queued",
      },
      state: "processing",
      web_path: `/audiobooks/${acceptedId}`,
    },
    id: acceptedId,
    type: "audiobooks",
  },
});

const jsonApiResponse = (body: SerializedValue, status: number): Response =>
  Response.json(body, {
    headers: { "Content-Type": "application/vnd.api+json" },
    status,
  });

const mutatedAccepted = (mutate: {
  attributes?: Record<string, string>;
  id?: string;
  type?: string;
}) => {
  const base = validAcceptedBody();
  return {
    data: {
      ...base.data,
      attributes: { ...base.data.attributes, ...mutate.attributes },
      id: mutate.id ?? base.data.id,
      type: mutate.type ?? base.data.type,
    },
  };
};

type FetchImpl = (url: string, init: RequestInit) => Promise<Response>;

type FetchStub = (
  url: string,
  init: RequestInit
) => Promise<Response> | Response;

const stubFetch = (implementation?: FetchStub) => {
  const mock = vi.fn<FetchImpl>(async (url, init) =>
    implementation === undefined
      ? await Promise.resolve(jsonApiResponse(validAcceptedBody(), 201))
      : await Promise.resolve(implementation(url, init))
  );
  vi.stubGlobal("fetch", mock);
  return mock;
};

const spyLogger = () => ({
  debug: vi.fn<Logger["debug"]>(),
  error: vi.fn<Logger["error"]>(),
  info: vi.fn<Logger["info"]>(),
  warn: vi.fn<Logger["warn"]>(),
});

const isRequestBodyString = (
  value: BodyInit | null | undefined
): value is string =>
  Object.prototype.toString.call(value) === "[object String]";

const requestInit = (mock: ReturnType<typeof stubFetch>): RequestInit => {
  const [call] = mock.mock.calls;
  if (call === undefined) {
    throw new Error("expected one fetch call");
  }
  return call[1];
};

interface SentDocument {
  readonly data?: {
    readonly attributes?: Readonly<Record<string, null | string>>;
    readonly type?: string;
  };
}

// Every member of the submitted document is optional in this shape; the
// presence guards below validate the members the tests assert on.
const isSentDocument = (value: unknown): value is SentDocument =>
  Object.prototype.toString.call(value) === "[object Object]";

const sentBody = (mock: ReturnType<typeof stubFetch>) => {
  const init = requestInit(mock);
  if (!isRequestBodyString(init.body)) {
    throw new TypeError("expected a serialized request body");
  }
  const parsed: unknown = JSON.parse(init.body);
  if (!isSentDocument(parsed)) {
    throw new TypeError("expected a JSON:API resource document");
  }
  const { data } = parsed;
  if (data?.type === undefined || data.attributes === undefined) {
    throw new TypeError("expected a JSON:API resource document");
  }
  return { attributes: data.attributes, type: data.type };
};

afterEach(() => {
  vi.unstubAllGlobals();
  vi.useRealTimers();
});

describe("local gates", () => {
  it.each([{ kind: "missing" } as const, { kind: "invalid" } as const])(
    "refuses without a fetch when config is %j",
    async (backendConfig) => {
      const fetchMock = stubFetch();

      await expect(submitImport(backendConfig, baseInput)).resolves.toEqual({
        kind: "unconfigured",
      });
      expect(fetchMock).not.toHaveBeenCalled();
    }
  );

  it.each([
    { title: "" },
    { title: "   " },
    { author: "" },
    { author: " \t " },
  ])("refuses invalid input without a fetch: %j", async (patch) => {
    const fetchMock = stubFetch();

    await expect(
      submitImport(config, { ...baseInput, ...patch })
    ).resolves.toEqual({
      kind: "invalid-input",
    });
    expect(fetchMock).not.toHaveBeenCalled();
  });
});

describe("request", () => {
  it("posts the protected JSON:API envelope to the configured endpoint", async () => {
    const fetchMock = stubFetch();

    await submitImport(config, baseInput);

    expect(fetchMock).toHaveBeenCalledTimes(1);
    const [call] = fetchMock.mock.calls;
    if (call === undefined) {
      throw new Error("expected one fetch call");
    }
    const [url, init] = call;
    expect(url).toBe("https://sound.test:8443/api/audiobooks");
    expect(init.method).toBe("POST");
    expect(init.headers).toEqual({
      Accept: "application/vnd.api+json",
      "Content-Type": "application/vnd.api+json",
      "X-Sound-Shelf-Client": "extension",
    });
    expect(init.credentials).toBe("omit");
    expect(init.redirect).toBe("error");
    expect(init.referrerPolicy).toBe("no-referrer");
    expect(init.signal).toBeInstanceOf(AbortSignal);
  });

  it("sends exactly the six reviewed attributes", async () => {
    const fetchMock = stubFetch();
    const input: ImportSubmission = {
      author: "Edited Author",
      coverUrl: " https://example.test/edited.jpg ",
      playlistUrl: "https://media.example.com/x/playlist.m3u8",
      series: " Edited Series 7 ",
      sourcePageUrl: " https://helsbib.dk/work/edited ",
      title: " Edited Title ",
    };

    await submitImport(config, input);

    const body = sentBody(fetchMock);
    expect(body.type).toBe("audiobooks");
    expect(Object.keys(body.attributes).toSorted()).toEqual([
      "author",
      "cover_image_url",
      "playlist_url",
      "series",
      "source_url",
      "title",
    ]);
    expect(body.attributes).toEqual({
      author: "Edited Author",
      cover_image_url: "https://example.test/edited.jpg",
      playlist_url: "https://media.example.com/x/playlist.m3u8",
      series: "Edited Series 7",
      source_url: "https://helsbib.dk/work/edited",
      title: "Edited Title",
    });
  });

  it("sends null for cleared optional values and the playlist byte-for-byte", async () => {
    const fetchMock = stubFetch();
    const playlist = "https://media.example.com/odd  spacing/playlist.m3u8";
    await submitImport(config, {
      ...baseInput,
      coverUrl: "   ",
      playlistUrl: playlist,
      series: "  ",
      sourcePageUrl: " ",
    });

    const body = sentBody(fetchMock);
    expect(body.attributes.series).toBeNull();
    expect(body.attributes.source_url).toBeNull();
    expect(body.attributes.cover_image_url).toBeNull();
    expect(body.attributes.playlist_url).toBe(playlist);
    expect(body.attributes.title).toBe("The Long Book");
    expect(body.attributes.author).toBe("A. Writer");
  });
});

describe("acceptance", () => {
  it("accepts a valid native 201 and exposes the same-origin item path", async () => {
    stubFetch();

    await expect(submitImport(config, baseInput)).resolves.toEqual({
      id: acceptedId,
      itemUrl: `https://sound.test:8443/audiobooks/${acceptedId}`,
      kind: "accepted",
    });
  });

  it("does not require unrelated projection attributes", async () => {
    stubFetch(() =>
      jsonApiResponse(
        {
          data: {
            attributes: {
              state: "processing",
              web_path: `/audiobooks/${acceptedId}`,
            },
            id: acceptedId,
            type: "audiobooks",
          },
        },
        201
      )
    );

    await expect(submitImport(config, baseInput)).resolves.toMatchObject({
      id: acceptedId,
      kind: "accepted",
    });
  });

  it.each<[string, () => Response]>([
    ["HTTP 200", () => jsonApiResponse(validAcceptedBody(), 200)],
    ["HTTP 202", () => jsonApiResponse(validAcceptedBody(), 202)],
    [
      "wrong media type",
      () =>
        Response.json(validAcceptedBody(), {
          headers: { "Content-Type": "application/json" },
          status: 201,
        }),
    ],
    ["missing media type", () => new Response("{}", { status: 201 })],
    [
      "invalid JSON",
      () =>
        new Response("not-json", {
          headers: { "Content-Type": "application/vnd.api+json" },
          status: 201,
        }),
    ],
    ["data: null", () => jsonApiResponse({ data: null }, 201)],
    [
      "data: array",
      () => jsonApiResponse({ data: [validAcceptedBody().data] }, 201),
    ],
    ["missing data", () => jsonApiResponse({ meta: {} }, 201)],
    [
      "errors alongside data",
      () =>
        jsonApiResponse(
          { ...validAcceptedBody(), errors: [{ title: "x" }] },
          201
        ),
    ],
    [
      "wrong resource type",
      () => jsonApiResponse(mutatedAccepted({ type: "audiobook" }), 201),
    ],
    [
      "uuidv4 identity",
      () =>
        jsonApiResponse(
          mutatedAccepted({
            attributes: {
              web_path: "/audiobooks/616d4e5e-8b1a-4c2f-9b6e-3f9f7a1f0001",
            },
            id: "616d4e5e-8b1a-4c2f-9b6e-3f9f7a1f0001",
          }),
          201
        ),
    ],
    [
      "wrong uuid variant",
      () =>
        jsonApiResponse(
          mutatedAccepted({
            attributes: {
              web_path: "/audiobooks/01900000-0000-7000-c000-000000000001",
            },
            id: "01900000-0000-7000-c000-000000000001",
          }),
          201
        ),
    ],
    [
      "uppercase uuid",
      () =>
        jsonApiResponse(
          mutatedAccepted({
            attributes: {
              web_path:
                "/audiobooks/01900000-0000-7000-8000-000000000001".toUpperCase(),
            },
            id: "01900000-0000-7000-8000-000000000001".toUpperCase(),
          }),
          201
        ),
    ],
    [
      "malformed id",
      () =>
        jsonApiResponse(
          mutatedAccepted({
            attributes: { web_path: "/audiobooks/not-a-uuid" },
            id: "not-a-uuid",
          }),
          201
        ),
    ],
    [
      "ready state",
      () =>
        jsonApiResponse(
          mutatedAccepted({ attributes: { state: "ready" } }),
          201
        ),
    ],
    [
      "queued state",
      () =>
        jsonApiResponse(
          mutatedAccepted({ attributes: { state: "queued" } }),
          201
        ),
    ],
    [
      "missing state",
      () =>
        jsonApiResponse(
          {
            data: {
              attributes: { web_path: `/audiobooks/${acceptedId}` },
              id: acceptedId,
              type: "audiobooks",
            },
          },
          201
        ),
    ],
    ...[
      `https://sound.test:8443/audiobooks/${acceptedId}`,
      `//sound.test:8443/audiobooks/${acceptedId}`,
      `audiobooks/${acceptedId}`,
      `/api/audiobooks/${acceptedId}`,
      `/audiobooks/${acceptedId}/download`,
      "/audiobooks/01900000-0000-7000-8000-000000000002",
      `/audiobooks/../audiobooks/${acceptedId}`,
      `/audiobooks/${acceptedId}?x=1`,
      `/audiobooks/${acceptedId}#frag`,
      `\\audiobooks\\${acceptedId}`,
      `/audiobooks/${acceptedId} `,
    ].map((webPath): [string, () => Response] => [
      `web_path ${JSON.stringify(webPath)}`,
      () =>
        jsonApiResponse(
          mutatedAccepted({ attributes: { web_path: webPath } }),
          201
        ),
    ]),
  ])(
    "treats %s as uncertain, never acceptance or rejection",
    async (_name, make) => {
      stubFetch(make);

      await expect(submitImport(config, baseInput)).resolves.toEqual({
        kind: "uncertain",
        reason: "unrecognized",
      });
    }
  );

  it("treats an unreadable 201 body as uncertain", async () => {
    const response = jsonApiResponse(validAcceptedBody(), 201);
    vi.spyOn(response, "json").mockRejectedValue(new Error("closed"));
    stubFetch(() => response);

    await expect(submitImport(config, baseInput)).resolves.toEqual({
      kind: "uncertain",
      reason: "unrecognized",
    });
  });

  it("treats a redirect refusal as uncertain", async () => {
    stubFetch(() => jsonApiResponse(validAcceptedBody(), 301));

    await expect(submitImport(config, baseInput)).resolves.toEqual({
      kind: "uncertain",
      reason: "unrecognized",
    });
  });
});

describe("rejection", () => {
  it("maps native 400 field pointers to editable fields", async () => {
    stubFetch(() =>
      jsonApiResponse(
        {
          errors: [
            {
              detail: "is required",
              source: { pointer: "/data/attributes/title" },
              status: "400",
              title: "InvalidAttribute",
            },
            {
              detail: "is invalid",
              source: { pointer: "/data/attributes/cover_image_url" },
              status: "400",
              title: "InvalidAttribute",
            },
            {
              detail: "is invalid",
              source: { pointer: "/data/attributes/playlist_url" },
              status: "400",
              title: "InvalidAttribute",
            },
          ],
        },
        400
      )
    );

    await expect(submitImport(config, baseInput)).resolves.toEqual({
      fields: ["coverUrl", "playlist", "title"],
      kind: "rejected",
      reason: "validation",
    });
  });

  it("supports a 422 validation response and deduplicates pointers", async () => {
    stubFetch(() =>
      jsonApiResponse(
        {
          errors: [
            { source: { pointer: "/data/attributes/author" } },
            { source: { pointer: "/data/attributes/author" } },
            { source: { pointer: "/data/attributes/unknown_private" } },
            { detail: "unlocated failure" },
            "garbage",
          ],
        },
        422
      )
    );

    await expect(submitImport(config, baseInput)).resolves.toEqual({
      fields: ["author"],
      kind: "rejected",
      reason: "validation",
    });
  });

  it("treats a non-JSON:API 400 as a definite but unclassified refusal", async () => {
    stubFetch(
      () =>
        new Response("<html>proxy error</html>", {
          headers: { "Content-Type": "text/html" },
          status: 400,
        })
    );

    await expect(submitImport(config, baseInput)).resolves.toEqual({
      fields: [],
      kind: "rejected",
      reason: "refused",
    });
  });

  it("treats HTTP 403 as forbidden", async () => {
    stubFetch(() => jsonApiResponse({ errors: [{ title: "x" }] }, 403));

    await expect(submitImport(config, baseInput)).resolves.toEqual({
      fields: [],
      kind: "rejected",
      reason: "forbidden",
    });
  });

  it.each([404, 405, 409, 415])(
    "treats HTTP %i as a definite refusal",
    async (status) => {
      stubFetch(() => jsonApiResponse({ errors: [{ title: "x" }] }, status));

      await expect(submitImport(config, baseInput)).resolves.toEqual({
        fields: [],
        kind: "rejected",
        reason: "refused",
      });
    }
  );
});

describe("uncertainty", () => {
  it.each([500, 502, 503])(
    "treats HTTP %i as an unconfirmed outcome",
    async (status) => {
      stubFetch(() => jsonApiResponse({ errors: [{ title: "x" }] }, status));

      await expect(submitImport(config, baseInput)).resolves.toEqual({
        kind: "uncertain",
        reason: "server-error",
      });
    }
  );

  it("treats a transport failure as unreachable and unconfirmed", async () => {
    stubFetch(
      async () => await Promise.reject(new TypeError("failed to fetch"))
    );

    await expect(submitImport(config, baseInput)).resolves.toEqual({
      kind: "uncertain",
      reason: "unreachable",
    });
  });

  it("times out a stalled request once and clears the timer", async () => {
    vi.useFakeTimers();
    const fetchMock = stubFetch(async (_url, init) => {
      const deferred = Promise.withResolvers<Response>();
      init.signal?.addEventListener("abort", () => {
        deferred.reject(new DOMException("aborted", "AbortError"));
      });
      return await deferred.promise;
    });

    const outcome = submitImport(config, baseInput);
    await vi.advanceTimersByTimeAsync(SUBMIT_IMPORT_TIMEOUT_MS);

    await expect(outcome).resolves.toEqual({
      kind: "uncertain",
      reason: "timeout",
    });
    expect(fetchMock).toHaveBeenCalledTimes(1);
    expect(vi.getTimerCount()).toBe(0);
  });

  it("covers response-body reading in the same timeout", async () => {
    vi.useFakeTimers();
    let requestSignal: AbortSignal | null = null;
    const response = jsonApiResponse(validAcceptedBody(), 201);
    vi.spyOn(response, "json").mockImplementation(async () => {
      const deferred = Promise.withResolvers<unknown>();
      requestSignal?.addEventListener("abort", () => {
        deferred.reject(new DOMException("aborted", "AbortError"));
      });
      return await deferred.promise;
    });
    stubFetch(async (_url, init) => {
      requestSignal = init.signal ?? null;
      return await Promise.resolve(response);
    });

    const outcome = submitImport(config, baseInput);
    await vi.advanceTimersByTimeAsync(SUBMIT_IMPORT_TIMEOUT_MS);

    await expect(outcome).resolves.toEqual({
      kind: "uncertain",
      reason: "timeout",
    });
    expect(vi.getTimerCount()).toBe(0);
  });

  it("clears the timeout after acceptance and rejection", async () => {
    vi.useFakeTimers();
    stubFetch();

    await submitImport(config, baseInput);
    await vi.advanceTimersByTimeAsync(SUBMIT_IMPORT_TIMEOUT_MS * 2);
    expect(vi.getTimerCount()).toBe(0);

    stubFetch(() =>
      jsonApiResponse(
        { errors: [{ source: { pointer: "/data/attributes/title" } }] },
        400
      )
    );
    await submitImport(config, baseInput);
    await vi.advanceTimersByTimeAsync(SUBMIT_IMPORT_TIMEOUT_MS * 2);
    expect(vi.getTimerCount()).toBe(0);
  });
});

describe("logging", () => {
  it("logs only fixed categories, never payload or server text", async () => {
    const log = spyLogger();
    stubFetch(() =>
      jsonApiResponse(
        {
          errors: [
            {
              detail: "https://signed.example.com/secret?sig=abc failed",
              source: { pointer: "/data/attributes/cover_image_url" },
            },
          ],
        },
        400
      )
    );

    await submitImport(config, baseInput, log);

    const logged = JSON.stringify([
      ...log.warn.mock.calls,
      ...log.info.mock.calls,
      ...log.error.mock.calls,
      ...log.debug.mock.calls,
    ]);
    for (const sensitive of [
      "signed.example.com",
      "media.example.com",
      "playlist.m3u8",
      "helsbib.dk",
      "sig=abc",
    ]) {
      expect(logged).not.toContain(sensitive);
    }
    expect(log.warn).toHaveBeenCalledWith("import submission outcome", {
      kind: "rejected",
      reason: "validation",
    });
  });
});
