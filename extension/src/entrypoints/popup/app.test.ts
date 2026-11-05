import { mount, tick, unmount } from "svelte";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";

import type { AudiobookResult, SerializedValue } from "../../lib/audiobook";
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
  vi.unstubAllGlobals();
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

  it("shows a disabled primary Import action with a visible explanation", async () => {
    await mountApp();
    await deliverResult();

    const importButton = buttonByText("Import");
    expect(importButton.disabled).toBe(true);
    expect(importButton.classList.contains("primary")).toBe(true);
    expect(importButton.getAttribute("type")).toBe("button");
    const note = target?.querySelector("#import-note");
    expect(note?.textContent).toContain("Import is not available yet.");
    expect(importButton.getAttribute("aria-describedby")).toBe("import-note");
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
