import { mount, tick, unmount } from "svelte";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";

import type { AudiobookResult, SerializedValue } from "../../lib/audiobook";
import { SUBMIT_IMPORT_TIMEOUT_MS } from "../../lib/submit-import";
import App from "./App.svelte";

class FakeEvent<T> {
  private readonly listeners = new Set<(event: T) => void>();

  addListener(listener: (event: T) => void) {
    this.listeners.add(listener);
  }

  removeListener(listener: (event: T) => void) {
    this.listeners.delete(listener);
  }

  emit(event: T) {
    for (const listener of this.listeners) {
      listener(event);
    }
  }

  get listenerCount() {
    return this.listeners.size;
  }
}

interface FakePort {
  readonly name: string;
  readonly onDisconnect: FakeEvent<null>;
  readonly onMessage: FakeEvent<SerializedValue>;
  readonly postedMessages: SerializedValue[];
  disconnect: () => void;
  postMessage: (message: SerializedValue) => void;
  emit: (message: SerializedValue) => void;
}

const createFakePort = (): FakePort => {
  const onDisconnect = new FakeEvent<null>();
  const onMessage = new FakeEvent<SerializedValue>();
  const postedMessages: SerializedValue[] = [];
  return {
    disconnect: vi.fn(() => {
      onDisconnect.emit(null);
    }),
    emit: (message) => {
      onMessage.emit(message);
    },
    name: "audiobook-extractor",
    onDisconnect,
    onMessage,
    postMessage: (message) => {
      postedMessages.push(message);
    },
    postedMessages,
  };
};

const uuid = "123e4567-e89b-12d3-a456-426614174000";
const streamUrl = `https://audio.api.streaming.pubhub.dk/v1/stream/hls/${uuid}/playlist.m3u8`;

const completeResult: AudiobookResult = {
  author: "Frank Herbert",
  coverUrl: "https://example.test/covers/dune-messiah.jpg?sig=synthetic",
  series: { name: "Dune", number: "3" },
  sourcePageUrl: "https://helsbib.dk/work/work-of:example?type=lydbog",
  title: "Dune Messiah",
  url: streamUrl,
};

const toSerializedResult = (data: AudiobookResult): SerializedValue => ({
  author: data.author,
  coverUrl: data.coverUrl,
  series: data.series
    ? { name: data.series.name, number: data.series.number }
    : null,
  sourcePageUrl: data.sourcePageUrl,
  title: data.title,
  url: data.url,
});

let port: FakePort;
let target: HTMLElement | undefined;
let app: ReturnType<typeof mount> | undefined;

const stubClipboard = (
  writeText?: (text: string) => Promise<void>
): ReturnType<typeof vi.fn> => {
  const spy = vi.fn(writeText ?? (async () => {}));
  Object.defineProperty(window.navigator, "clipboard", {
    configurable: true,
    value: { writeText: spy },
  });
  return spy;
};

const mountApp = async () => {
  target = document.createElement("div");
  document.body.append(target);
  app = mount(App, { target });
  await vi.waitFor(() => {
    expect(port.postedMessages).toEqual([{ type: "extract" }]);
  });
  await tick();
  return app;
};

const deliverResult = async (data: AudiobookResult = completeResult) => {
  port.emit({ data: toSerializedResult(data), type: "result" });
  await tick();
};

const field = (id: string): HTMLInputElement => {
  const input = target?.querySelector<HTMLInputElement>(`#${id}`);
  if (!input) {
    throw new Error(`Expected field #${id}`);
  }
  return input;
};

const buttonByText = (text: string): HTMLButtonElement => {
  const button = [...(target?.querySelectorAll("button") ?? [])].find(
    (candidate) => candidate.textContent?.trim() === text
  );
  if (!button) {
    throw new Error(`Expected "${text}" button`);
  }
  return button;
};

const setFieldValue = (id: string, value: string) => {
  const input = field(id);
  input.value = value;
  input.dispatchEvent(new Event("input", { bubbles: true }));
};

const spyOnConsole = () => ({
  debug: vi.spyOn(console, "debug").mockImplementation(() => {}),
  error: vi.spyOn(console, "error").mockImplementation(() => {}),
  info: vi.spyOn(console, "info").mockImplementation(() => {}),
  warn: vi.spyOn(console, "warn").mockImplementation(() => {}),
});

const allLoggedText = (spies: ReturnType<typeof spyOnConsole>): string =>
  JSON.stringify([
    ...spies.debug.mock.calls,
    ...spies.error.mock.calls,
    ...spies.info.mock.calls,
    ...spies.warn.mock.calls,
  ]);

const jsonApiResponse = (body: SerializedValue, status: number): Response =>
  Response.json(body, {
    headers: { "Content-Type": "application/vnd.api+json" },
    status,
  });

const isRequestBodyString = (
  value: BodyInit | null | undefined
): value is string =>
  Object.prototype.toString.call(value) === "[object String]";

interface SentDocument {
  readonly data?: {
    readonly attributes?: Readonly<Record<string, null | string>>;
    readonly type?: string;
  };
}

const isSentDocument = (value: unknown): value is SentDocument =>
  Object.prototype.toString.call(value) === "[object Object]";

const importButton = () => buttonByText("Import");

const remount = async () => {
  port = createFakePort();
  vi.stubGlobal("browser", {
    tabs: {
      connect: vi.fn(() => port),
      query: vi
        .fn()
        .mockResolvedValue([{ id: 7, url: "https://helsbib.dk/work/example" }]),
    },
  });
  await mountApp();
};

beforeEach(() => {
  port = createFakePort();
  vi.stubGlobal("browser", {
    tabs: {
      connect: vi.fn(() => port),
      query: vi
        .fn()
        .mockResolvedValue([{ id: 7, url: "https://helsbib.dk/work/example" }]),
    },
  });
});

afterEach(() => {
  if (app) {
    void unmount(app);
    app = undefined;
  }
  target?.remove();
  target = undefined;
  vi.restoreAllMocks();
  vi.unstubAllEnvs();
  vi.unstubAllGlobals();
  vi.useRealTimers();
  document.body.replaceChildren();
});

describe("App", () => {
  it("mounts the loading state and sends exactly one extract request", async () => {
    await mountApp();

    expect(target?.querySelector('[role="status"]')?.textContent).toContain(
      "Opening the audiobook player"
    );
    expect(target?.querySelectorAll("input")).toHaveLength(0);
    expect(port.postedMessages).toEqual([{ type: "extract" }]);
  });

  it("shows all five editable fields with their extracted values", async () => {
    await mountApp();
    await deliverResult();

    const expected = new Map([
      ["title-field", "Dune Messiah"],
      ["author-field", "Frank Herbert"],
      ["series-field", "Dune 3"],
      [
        "source-page-url-field",
        "https://helsbib.dk/work/work-of:example?type=lydbog",
      ],
      [
        "cover-url-field",
        "https://example.test/covers/dune-messiah.jpg?sig=synthetic",
      ],
    ]);
    for (const [id, value] of expected) {
      const input = field(id);
      expect(input.value).toBe(value);
      expect(input.disabled).toBe(false);
      expect(input.readOnly).toBe(false);
      const label = target?.querySelector<HTMLLabelElement>(
        `label[for="${id}"]`
      );
      expect(label).not.toBeNull();
    }
    expect(target?.querySelectorAll(".fields input")).toHaveLength(5);
  });

  it("leaves missing metadata fields blank", async () => {
    await mountApp();
    await deliverResult({
      author: null,
      coverUrl: null,
      series: null,
      sourcePageUrl: "https://helsbib.dk/work/example",
      title: null,
      url: streamUrl,
    });

    expect(field("title-field").value).toBe("");
    expect(field("author-field").value).toBe("");
    expect(field("series-field").value).toBe("");
    expect(field("cover-url-field").value).toBe("");
    expect(field("source-page-url-field").value).toBe(
      "https://helsbib.dk/work/example"
    );
  });

  it("keeps the hidden playlist URL out of the DOM entirely", async () => {
    await mountApp();
    await deliverResult();

    const html = target?.innerHTML ?? "";
    expect(html).not.toContain("playlist.m3u8");
    expect(html).not.toContain(uuid);
    expect(html).not.toContain("filename");
    for (const element of target?.querySelectorAll("input, textarea") ?? []) {
      if (
        element instanceof HTMLInputElement ||
        element instanceof HTMLTextAreaElement
      ) {
        expect(element.value).not.toContain("playlist.m3u8");
      }
    }
  });

  it("shows a disabled primary Import action with configuration guidance", async () => {
    await mountApp();
    await deliverResult();

    const button = buttonByText("Import");
    expect(button.disabled).toBe(true);
    expect(button.classList.contains("primary")).toBe(true);
    expect(button.getAttribute("type")).toBe("button");
    const note = target?.querySelector("#import-note");
    expect(note?.textContent).toContain("Import needs a configured backend.");
    expect(note?.textContent).toContain("WXT_SOUND_SHELF_BACKEND_ORIGIN");
    expect(button.getAttribute("aria-describedby")).toBe("import-note");
    const copyButton = buttonByText("Copy URL");
    expect(copyButton.classList.contains("secondary")).toBe(true);
  });

  it("copies the extracted playlist URL and reports success only after fulfillment", async () => {
    const deferred = Promise.withResolvers<null>();
    const writeText = stubClipboard();
    writeText.mockResolvedValue(deferred.promise);
    await mountApp();
    await deliverResult();
    const copyButton = buttonByText("Copy URL");

    copyButton.click();
    await tick();

    expect(writeText).toHaveBeenCalledWith(streamUrl);
    expect(target?.querySelector(".copy-status")?.textContent).not.toContain(
      "URL copied"
    );
    deferred.resolve(null);
    await vi.waitFor(() => {
      expect(target?.querySelector(".copy-status")?.textContent).toContain(
        "URL copied"
      );
    });
  });

  it("disables Copy URL while a clipboard write is pending", async () => {
    const deferred = Promise.withResolvers<null>();
    const writeText = stubClipboard();
    writeText.mockResolvedValue(deferred.promise);
    await mountApp();
    await deliverResult();
    const copyButton = buttonByText("Copy URL");

    copyButton.click();
    await tick();
    expect(copyButton.disabled).toBe(true);
    copyButton.click();

    deferred.resolve(null);
    await vi.waitFor(() => {
      expect(copyButton.disabled).toBe(false);
    });
    expect(target?.querySelector(".copy-status")?.textContent).toContain(
      "URL copied"
    );
  });

  it("copies the original URL even when title or author are missing or cleared", async () => {
    const writeText = stubClipboard();
    await mountApp();
    await deliverResult({
      author: null,
      coverUrl: null,
      series: null,
      sourcePageUrl: "https://helsbib.dk/work/example",
      title: null,
      url: streamUrl,
    });

    setFieldValue("title-field", "");
    setFieldValue("author-field", "");
    const copyButton = buttonByText("Copy URL");
    expect(copyButton.disabled).toBe(false);
    copyButton.click();

    await vi.waitFor(() => {
      expect(target?.querySelector(".copy-status")?.textContent).toContain(
        "URL copied"
      );
    });
    expect(writeText).toHaveBeenCalledWith(streamUrl);
    expect(writeText).toHaveBeenCalledTimes(1);
  });

  it("keeps edits and allows retry after a clipboard rejection", async () => {
    const writeText = stubClipboard();
    writeText
      .mockRejectedValueOnce(new Error("denied"))
      .mockResolvedValue(null);
    await mountApp();
    await deliverResult();
    setFieldValue("title-field", "Edited Title");
    setFieldValue("cover-url-field", "https://example.test/edited.jpg");
    const copyButton = buttonByText("Copy URL");

    copyButton.click();
    await vi.waitFor(() => {
      expect(target?.querySelector(".copy-status")?.textContent).toContain(
        "Copy failed. Try Copy URL again."
      );
    });
    expect(field("title-field").value).toBe("Edited Title");
    expect(field("cover-url-field").value).toBe(
      "https://example.test/edited.jpg"
    );
    expect(copyButton.disabled).toBe(false);

    copyButton.click();
    await vi.waitFor(() => {
      expect(target?.querySelector(".copy-status")?.textContent).toContain(
        "URL copied"
      );
    });
    expect(writeText).toHaveBeenCalledTimes(2);
    expect(writeText).toHaveBeenLastCalledWith(streamUrl);
  });

  it("reports failure when the clipboard API is unavailable", async () => {
    Object.defineProperty(window.navigator, "clipboard", {
      configurable: true,
      value: undefined,
    });
    await mountApp();
    await deliverResult();

    buttonByText("Copy URL").click();
    await vi.waitFor(() => {
      expect(target?.querySelector(".copy-status")?.textContent).toContain(
        "Copy failed. Try Copy URL again."
      );
    });
  });

  it("shows the content-script error without a retry request", async () => {
    await mountApp();
    port.emit({
      code: "page-access",
      message: "The page changed during extraction.",
      type: "error",
    });
    await tick();

    expect(target?.querySelector('[role="alert"]')?.textContent).toContain(
      "The page changed during extraction."
    );
    expect(port.postedMessages).toEqual([{ type: "extract" }]);
  });

  it.each([
    { expected: "Dune 3", series: { name: "Dune", number: "3" } },
    { expected: "Dune", series: { name: "Dune", number: null } },
    { expected: "12", series: { name: null, number: "12" } },
    { expected: "", series: null },
    { expected: "", series: { name: null, number: null } },
  ])(
    "fills the series draft from series case %#",
    async ({ expected, series }) => {
      await mountApp();
      await deliverResult({ ...completeResult, series });

      expect(field("series-field").value).toBe(expected);
    }
  );

  it("logs only safe facts and no payload values for a successful result", async () => {
    const spies = spyOnConsole();
    await mountApp();
    await deliverResult();

    const loggedText = allLoggedText(spies);
    expect(loggedText).toContain("extraction result received");
    expect(loggedText).toContain('"hasAuthor":true');
    for (const sensitive of [
      uuid,
      "playlist.m3u8",
      "dune-messiah.jpg",
      "synthetic",
      "Dune Messiah",
      "Frank Herbert",
      "Dune",
      "work-of:example",
    ]) {
      expect(loggedText).not.toContain(sensitive);
    }
  });

  it("logs only safe facts and no payload values when a clipboard write fails", async () => {
    const spies = spyOnConsole();
    const writeText = stubClipboard();
    writeText.mockRejectedValue(new Error("denied"));
    await mountApp();
    await deliverResult();

    buttonByText("Copy URL").click();
    await vi.waitFor(() => {
      expect(target?.querySelector(".copy-status")?.textContent).toContain(
        "Copy failed. Try Copy URL again."
      );
    });

    const loggedText = allLoggedText(spies);
    expect(loggedText).toContain("clipboard write failed");
    expect(loggedText).toContain('"stage":"clipboard-write"');
    for (const sensitive of [
      uuid,
      "playlist.m3u8",
      "dune-messiah.jpg",
      "Dune Messiah",
      "denied",
    ]) {
      expect(loggedText).not.toContain(sensitive);
    }
  });

  it("shows the page-access message and logs no payload for a malformed message", async () => {
    const spies = spyOnConsole();
    await mountApp();
    port.emit({ data: { note: "sentinel-payload" }, type: "result" });
    await tick();

    expect(target?.querySelector('[role="alert"]')?.textContent).toContain(
      "The page could not be read. Reload the page and try again."
    );
    const loggedText = allLoggedText(spies);
    expect(loggedText).toContain("rejected malformed extraction message");
    expect(loggedText).not.toContain("sentinel-payload");
  });

  it("shows the identifier message and logs no payload for an invalid stream URL", async () => {
    const spies = spyOnConsole();
    await mountApp();
    await deliverResult({ ...completeResult, url: "https://invalid.test/x" });

    expect(target?.querySelector('[role="alert"]')?.textContent).toContain(
      "The stream identifier could not be extracted."
    );
    const loggedText = allLoggedText(spies);
    expect(loggedText).toContain("rejected invalid stream URL");
    expect(loggedText).not.toContain("invalid.test");
  });

  it("disconnects the content-script port when unmounted", async () => {
    const mounted = await mountApp();
    await deliverResult();
    expect(port.disconnect).not.toHaveBeenCalled();

    await unmount(mounted);
    app = undefined;

    expect(port.disconnect).toHaveBeenCalledTimes(1);
  });
});

describe("App import submission", () => {
  const backendOrigin = "https://sound.test:8443";
  const acceptedId = "01900000-0000-7000-8000-000000000001";

  const acceptedResponse = () =>
    jsonApiResponse(
      {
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
      },
      201
    );

  const stubBackend = (origin: string | undefined = backendOrigin) => {
    if (origin === undefined) {
      vi.stubEnv("WXT_SOUND_SHELF_BACKEND_ORIGIN", "");
    } else {
      vi.stubEnv("WXT_SOUND_SHELF_BACKEND_ORIGIN", origin);
    }
  };

  type FetchImpl = (url: string, init: RequestInit) => Promise<Response>;

  type FetchStub = (
    url: string,
    init: RequestInit
  ) => Promise<Response> | Response;

  const stubImportFetch = (implementation?: FetchStub) => {
    const mock = vi.fn<FetchImpl>(async (url, init) =>
      implementation === undefined
        ? await Promise.resolve(acceptedResponse())
        : await Promise.resolve(implementation(url, init))
    );
    vi.stubGlobal("fetch", mock);
    return mock;
  };

  it("never requests on mount, extraction, or editing", async () => {
    const fetchMock = stubImportFetch();
    stubBackend();
    await mountApp();
    await deliverResult();
    setFieldValue("title-field", "Edited");
    setFieldValue("author-field", "Edited");
    await tick();

    expect(fetchMock).not.toHaveBeenCalled();
  });

  it("enables Import with the explicit approval note once configured", async () => {
    stubBackend();
    await mountApp();
    await deliverResult();

    const button = importButton();
    expect(button.disabled).toBe(false);
    expect(target?.querySelector("#import-note")?.textContent).toContain(
      "Clicking Import sends this audiobook to Sound Shelf"
    );
  });

  it("disables Import and explains an invalid configured origin", async () => {
    stubBackend("https://sound.test/bad-path");
    await mountApp();
    await deliverResult();

    expect(importButton().disabled).toBe(true);
    expect(target?.querySelector("#import-note")?.textContent).toContain(
      "configured backend origin is invalid"
    );
  });

  it("disables Import while a required field is blank and re-enables on entry", async () => {
    stubBackend();
    await mountApp();
    await deliverResult();

    setFieldValue("title-field", "   ");
    await tick();
    expect(importButton().disabled).toBe(true);
    expect(buttonByText("Copy URL").disabled).toBe(false);

    setFieldValue("title-field", "Restored");
    await tick();
    expect(importButton().disabled).toBe(false);
  });

  it("posts the reviewed draft once to the configured endpoint", async () => {
    const fetchMock = stubImportFetch();
    stubBackend();
    await mountApp();
    await deliverResult();
    setFieldValue("title-field", "Edited Title");
    setFieldValue("cover-url-field", "");
    setFieldValue("source-page-url-field", "https://helsbib.dk/work/edited");

    importButton().click();
    await tick();

    expect(fetchMock).toHaveBeenCalledTimes(1);
    const [call] = fetchMock.mock.calls;
    if (call === undefined) {
      throw new Error("expected one fetch call");
    }
    const [url, init] = call;
    expect(url).toBe(`${backendOrigin}/api/audiobooks`);
    expect(init.method).toBe("POST");
    expect(init.headers).toMatchObject({
      Accept: "application/vnd.api+json",
      "Content-Type": "application/vnd.api+json",
      "X-Sound-Shelf-Client": "extension",
    });
    if (!isRequestBodyString(init.body)) {
      throw new TypeError("expected a serialized request body");
    }
    const parsed: unknown = JSON.parse(init.body);
    if (!isSentDocument(parsed) || parsed.data === undefined) {
      throw new TypeError("expected a JSON:API resource document");
    }
    const body = parsed.data;
    expect(body.type).toBe("audiobooks");
    expect(body.attributes).toEqual({
      author: "Frank Herbert",
      cover_image_url: null,
      playlist_url: streamUrl,
      series: "Dune 3",
      source_url: "https://helsbib.dk/work/edited",
      title: "Edited Title",
    });
  });

  it("collapses rapid activations into one pending request", async () => {
    const deferred = Promise.withResolvers<Response>();
    const fetchMock = stubImportFetch(async () => await deferred.promise);
    stubBackend();
    await mountApp();
    await deliverResult();

    const button = importButton();
    button.click();
    button.click();
    button.click();
    await tick();

    expect(fetchMock).toHaveBeenCalledTimes(1);
    expect(button.disabled).toBe(true);
    expect(field("title-field").disabled).toBe(true);
    expect(field("cover-url-field").disabled).toBe(true);
    expect(target?.querySelector('[role="status"]')?.textContent).toContain(
      "Submitting the import to Sound Shelf"
    );

    deferred.resolve(acceptedResponse());
    await vi.waitFor(() => {
      expect(target?.querySelector(".submit-status")?.textContent).toContain(
        "Import accepted"
      );
    });
    expect(field("title-field").disabled).toBe(false);
  });

  it("locks out after acceptance, keeps the popup open, and offers the item link", async () => {
    const fetchMock = stubImportFetch();
    stubBackend();
    await mountApp();
    await deliverResult();

    importButton().click();
    await vi.waitFor(() => {
      expect(target?.querySelector(".submit-status")?.textContent).toContain(
        "Import accepted"
      );
    });

    const status = target?.querySelector(".submit-status");
    expect(status?.textContent).toContain("Import accepted");
    expect(status?.textContent?.replaceAll(/\s+/gu, " ")).toContain(
      "audio is not ready yet"
    );
    const link = target?.querySelector<HTMLAnchorElement>(".submit-link a");
    expect(link?.getAttribute("href")).toBe(
      `${backendOrigin}/audiobooks/${acceptedId}`
    );
    expect(link?.getAttribute("target")).toBe("_blank");
    expect(link?.getAttribute("rel")).toContain("noopener");
    expect(importButton().disabled).toBe(true);
    expect(field("title-field").readOnly).toBe(true);
    expect(field("title-field").disabled).toBe(false);
    // The popup stays open with the review visible; Copy URL still works.
    expect(buttonByText("Copy URL").disabled).toBe(false);

    setFieldValue("title-field", "Post-acceptance edit");
    await tick();
    expect(importButton().disabled).toBe(true);
    importButton().click();
    await tick();
    expect(fetchMock).toHaveBeenCalledTimes(1);
  });

  it("maps validation pointers to fields, preserves edits, and refocuses", async () => {
    stubImportFetch(() =>
      jsonApiResponse(
        {
          errors: [
            {
              detail: "private detail text",
              source: { pointer: "/data/attributes/cover_image_url" },
            },
            { source: { pointer: "/data/attributes/unknown" } },
          ],
        },
        400
      )
    );
    stubBackend();
    await mountApp();
    await deliverResult();
    setFieldValue("cover-url-field", "https://example.test/edited.jpg");

    importButton().click();
    await vi.waitFor(() => {
      expect(target?.querySelector('[role="alert"]')?.textContent).toContain(
        "Sound Shelf rejected this import"
      );
    });

    const alert = target?.querySelector('[role="alert"]');
    expect(alert?.textContent).toContain("Review the highlighted fields");
    expect(alert?.textContent).not.toContain("private detail text");
    const cover = field("cover-url-field");
    expect(cover.getAttribute("aria-invalid")).toBe("true");
    expect(cover.getAttribute("aria-describedby")).toBe(
      "cover-url-field-error"
    );
    expect(
      target?.querySelector("#cover-url-field-error")?.textContent
    ).toContain("Sound Shelf rejected this value");
    expect(field("title-field").getAttribute("aria-invalid")).toBeNull();
    expect(field("title-field").disabled).toBe(false);
    expect(cover.value).toBe("https://example.test/edited.jpg");
    expect(document.activeElement).toBe(cover);
    expect(importButton().disabled).toBe(false);
  });

  it("explains a playlist rejection at form level without exposing it", async () => {
    stubImportFetch(() =>
      jsonApiResponse(
        {
          errors: [{ source: { pointer: "/data/attributes/playlist_url" } }],
        },
        400
      )
    );
    stubBackend();
    await mountApp();
    await deliverResult();

    importButton().click();
    await vi.waitFor(() => {
      expect(target?.querySelector('[role="alert"]')?.textContent).toContain(
        "extracted stream was rejected"
      );
    });

    expect(target?.innerHTML ?? "").not.toContain("playlist.m3u8");
  });

  it("uses a generic validation summary when no known field is named", async () => {
    stubImportFetch(() =>
      jsonApiResponse(
        {
          errors: [
            { source: { pointer: "/data/type" } },
            { detail: "server detail not echoed" },
          ],
        },
        400
      )
    );
    stubBackend();
    await mountApp();
    await deliverResult();

    importButton().click();
    await vi.waitFor(() => {
      expect(target?.querySelector('[role="alert"]')?.textContent).toContain(
        "Sound Shelf rejected this import"
      );
    });
    const alert = target?.querySelector('[role="alert"]');
    expect(alert?.textContent).not.toContain("highlighted");
    expect(alert?.textContent).not.toContain("server detail not echoed");
    expect(target?.querySelector('[aria-invalid="true"]')).toBeNull();
    expect(target?.querySelector(".field-error")).toBeNull();
    expect(field("title-field").disabled).toBe(false);
  });

  it("distinguishes forbidden and refused responses from validation", async () => {
    stubImportFetch(() => jsonApiResponse({ errors: [{ title: "x" }] }, 403));
    stubBackend();
    await mountApp();
    await deliverResult();

    importButton().click();
    await vi.waitFor(() => {
      expect(target?.querySelector('[role="alert"]')?.textContent).toContain(
        "Sound Shelf refused this import request"
      );
    });
    expect(field("title-field").getAttribute("aria-invalid")).toBeNull();

    if (app) {
      await unmount(app);
      app = undefined;
    }

    stubImportFetch(() => jsonApiResponse({ errors: [{ title: "x" }] }, 404));
    stubBackend();
    await remount();
    await deliverResult();
    importButton().click();
    await vi.waitFor(() => {
      expect(target?.querySelector('[role="alert"]')?.textContent).toContain(
        "backend refused the request"
      );
    });
  });

  it("reports unreachable and server-error outcomes as unconfirmed", async () => {
    stubImportFetch(() => {
      throw new TypeError("failed to fetch");
    });
    stubBackend();
    await mountApp();
    await deliverResult();

    importButton().click();
    await vi.waitFor(() => {
      expect(target?.querySelector('[role="alert"]')?.textContent).toContain(
        "backend could not be reached"
      );
    });

    const alert = target?.querySelector('[role="alert"]');
    expect(alert?.textContent).toContain(
      "couldn't confirm whether Sound Shelf accepted this import"
    );
    const link = alert?.querySelector<HTMLAnchorElement>("a");
    expect(link?.getAttribute("href")).toBe(`${backendOrigin}/audiobooks`);
    expect(importButton().disabled).toBe(false);
    // The warning stays visible while the user edits; nothing replays.
    setFieldValue("title-field", "Another edit");
    await tick();
    expect(target?.querySelector('[role="alert"]')?.textContent).toContain(
      "couldn't confirm"
    );
  });

  it("treats a malformed 201 as unconfirmed, never as acceptance", async () => {
    stubImportFetch(() =>
      jsonApiResponse(
        {
          data: {
            attributes: {
              state: "processing",
              web_path: "/audiobooks/wrong",
            },
            id: "not-a-uuid",
            type: "audiobooks",
          },
        },
        201
      )
    );
    stubBackend();
    await mountApp();
    await deliverResult();

    importButton().click();
    await vi.waitFor(() => {
      expect(target?.querySelector('[role="alert"]')?.textContent).toContain(
        "couldn't confirm whether Sound Shelf accepted"
      );
    });
    expect(target?.textContent).not.toContain("Import accepted");
  });

  it("permits a separate explicit approval after an uncertain outcome", async () => {
    const fetchMock = stubImportFetch(() =>
      jsonApiResponse({ errors: [{ title: "x" }] }, 500)
    );
    stubBackend();
    await mountApp();
    await deliverResult();

    importButton().click();
    await vi.waitFor(() => {
      expect(target?.querySelector('[role="alert"]')?.textContent).toContain(
        "reported a server error"
      );
    });

    fetchMock.mockImplementation(
      async () => await Promise.resolve(acceptedResponse())
    );
    importButton().click();
    await vi.waitFor(() => {
      expect(target?.querySelector(".submit-status")?.textContent).toContain(
        "Import accepted"
      );
    });
    expect(fetchMock).toHaveBeenCalledTimes(2);
  });

  it("surfaces a request timeout as unconfirmed, preserves the draft, and never replays", async () => {
    vi.useFakeTimers();
    const fetchMock = stubImportFetch(async (_url, init) => {
      const deferred = Promise.withResolvers<Response>();
      init.signal?.addEventListener("abort", () => {
        deferred.reject(new DOMException("aborted", "AbortError"));
      });
      return await deferred.promise;
    });
    stubBackend();
    await mountApp();
    await deliverResult();
    setFieldValue("title-field", "Edited Title");

    importButton().click();
    await tick();
    expect(field("title-field").disabled).toBe(true);
    expect(fetchMock).toHaveBeenCalledTimes(1);

    await vi.advanceTimersByTimeAsync(SUBMIT_IMPORT_TIMEOUT_MS);
    await tick();

    const alert = target?.querySelector('[role="alert"]');
    expect(alert?.textContent).toContain("timed out");
    expect(alert?.textContent?.replaceAll(/\s+/gu, " ")).toContain(
      "couldn't confirm whether Sound Shelf accepted this import"
    );
    expect(target?.textContent).not.toContain("Import accepted");
    expect(target?.textContent).not.toContain("rejected this import");
    const link = alert?.querySelector<HTMLAnchorElement>("a");
    expect(link?.getAttribute("href")).toBe(`${backendOrigin}/audiobooks`);
    expect(link?.getAttribute("href")).not.toContain("/api/");

    // The draft survives for review; a further timeout fires nothing.
    expect(field("title-field").disabled).toBe(false);
    expect(field("title-field").value).toBe("Edited Title");
    expect(field("author-field").value).toBe("Frank Herbert");
    await vi.advanceTimersByTimeAsync(SUBMIT_IMPORT_TIMEOUT_MS * 4);
    setFieldValue("author-field", "Different Author");
    await tick();
    expect(fetchMock).toHaveBeenCalledTimes(1);
    expect(target?.querySelector('[role="alert"]')).not.toBeNull();

    // Only a separate explicit approval submits again.
    importButton().click();
    await tick();
    expect(fetchMock).toHaveBeenCalledTimes(2);
  });

  it("ignores a late completion after the popup unmounts", async () => {
    const deferred = Promise.withResolvers<Response>();
    const fetchMock = stubImportFetch(async () => await deferred.promise);
    stubBackend();
    const mounted = await mountApp();
    await deliverResult();

    importButton().click();
    await tick();
    expect(fetchMock).toHaveBeenCalledTimes(1);

    await unmount(mounted);
    app = undefined;
    deferred.resolve(acceptedResponse());
    await tick();
    // Unmounted: the late resolution is discarded without error.
    expect(port.postedMessages).toEqual([{ type: "extract" }]);
  });

  it("ignores late extraction messages once a result is under review", async () => {
    stubBackend();
    await mountApp();
    await deliverResult();
    setFieldValue("title-field", "Edited Title");

    port.emit({
      data: toSerializedResult({ ...completeResult, title: "Replacement" }),
      type: "result",
    });
    port.emit({
      code: "page-access",
      message: "late failure",
      type: "error",
    });
    await tick();

    expect(field("title-field").value).toBe("Edited Title");
    expect(target?.querySelector('[role="alert"]')).toBeNull();
  });

  it("re-extracts on a fresh mount and never replays a submission", async () => {
    const fetchMock = stubImportFetch();
    stubBackend();
    const first = await mountApp();
    await deliverResult();
    importButton().click();
    await vi.waitFor(() => {
      expect(target?.querySelector(".submit-status")?.textContent).toContain(
        "Import accepted"
      );
    });
    await unmount(first);
    app = undefined;

    await remount();
    await deliverResult();

    expect(fetchMock).toHaveBeenCalledTimes(1);
    expect(port.postedMessages).toEqual([{ type: "extract" }]);
    expect(importButton().disabled).toBe(false);
  });
});
