import { afterEach, describe, expect, it, vi } from "vitest";

import {
  buildFilename,
  extractAudiobook,
  extractAudiobookMetadata,
  isValidAudiobookUrl,
  parseAudiobookResult,
  parseExtractionMessage,
} from "./audiobook";

const uuid = "123e4567-e89b-12d3-a456-426614174000";
const modalId = `modal-player-modal-${uuid}`;
const streamUrl = `https://audio.api.streaming.pubhub.dk/v1/stream/hls/${uuid}/playlist.m3u8`;

const addButton = (doc: Document): HTMLButtonElement => {
  const button = doc.createElement("button");
  button.dataset.cy = "material-header-buttons-online-internal-player";
  doc.body.append(button);
  return button;
};

const addModalOnClick = (button: HTMLButtonElement, id = modalId) => {
  button.addEventListener("click", () => {
    const modal = document.createElement("div");
    modal.id = id;
    document.body.append(modal);
  });
};

afterEach(() => {
  vi.useRealTimers();
  document.body.replaceChildren();
});

describe("extractAudiobook", () => {
  it("dispatches the exact mouse sequence and returns the new modal URL", async () => {
    const button = addButton(document);
    const events: {
      bubbles: boolean;
      cancelable: boolean;
      type: string;
      view: Window | null;
    }[] = [];
    for (const type of ["mousedown", "mouseup", "click"]) {
      button.addEventListener(type, (event) => {
        if (!(event instanceof MouseEvent)) {
          throw new Error("Expected a mouse event");
        }
        events.push({
          bubbles: event.bubbles,
          cancelable: event.cancelable,
          type: event.type,
          view: event.view,
        });
      });
    }
    addModalOnClick(button);

    await expect(
      extractAudiobook(document, new AbortController().signal)
    ).resolves.toMatchObject({ url: streamUrl });
    expect(events).toEqual(
      ["mousedown", "mouseup", "click"].map((type) => ({
        bubbles: true,
        cancelable: true,
        type,
        view: window,
      }))
    );
  });

  it("returns metadata, filename and URL together", async () => {
    document.body.innerHTML = `
      <div data-cy="material-header-content">
        <h1>Dune Messiah</h1>
        <a href="/author">Frank Herbert</a>
      </div>
      <div data-cy="material-description-series-1">
        <a href="/series">Dune</a><span> · del 3</span>
      </div>`;
    addModalOnClick(addButton(document));

    await expect(
      extractAudiobook(document, new AbortController().signal)
    ).resolves.toEqual({
      author: "Frank Herbert",
      filename: "Frank Herbert - Dune 3 - Dune Messiah.ts",
      series: { name: "Dune", number: "3" },
      title: "Dune Messiah",
      url: streamUrl,
    });
  });

  it("extracts a no-series book with an author-title filename", async () => {
    document.body.innerHTML = `
      <div data-cy="material-header-content">
        <h1>Dune Messiah</h1>
        <a href="/author">Frank Herbert</a>
      </div>`;
    addModalOnClick(addButton(document));

    await expect(
      extractAudiobook(document, new AbortController().signal)
    ).resolves.toEqual({
      author: "Frank Herbert",
      filename: "Frank Herbert - Dune Messiah.ts",
      series: null,
      title: "Dune Messiah",
      url: streamUrl,
    });
  });

  it("returns a valid URL with null metadata when the page has no metadata", async () => {
    addModalOnClick(addButton(document));

    await expect(
      extractAudiobook(document, new AbortController().signal)
    ).resolves.toEqual({
      author: null,
      filename: "Audiobook.ts",
      series: null,
      title: null,
      url: streamUrl,
    });
  });

  it("observes a modal created asynchronously after activation", async () => {
    vi.useFakeTimers();
    addButton(document).addEventListener("click", () => {
      window.setTimeout(() => {
        const modal = document.createElement("div");
        modal.id = modalId;
        document.body.append(modal);
      }, 250);
    });

    const result = extractAudiobook(document, new AbortController().signal);
    await vi.advanceTimersByTimeAsync(250);
    await expect(result).resolves.toMatchObject({ url: streamUrl });
  });

  it("times out at the explicit ten-second deadline", async () => {
    vi.useFakeTimers();
    addButton(document);
    const result = expect(
      extractAudiobook(document, new AbortController().signal)
    ).rejects.toMatchObject({ code: "timeout" });
    await vi.advanceTimersByTimeAsync(10_000);
    await result;
  });

  it("reports a missing player button", async () => {
    await expect(
      extractAudiobook(document, new AbortController().signal)
    ).rejects.toMatchObject({ code: "missing-button" });
  });

  it("does not reuse a stale modal that existed before activation", async () => {
    vi.useFakeTimers();
    const staleModal = document.createElement("div");
    staleModal.id = modalId;
    document.body.append(staleModal);
    addButton(document);

    const result = expect(
      extractAudiobook(document, new AbortController().signal)
    ).rejects.toMatchObject({ code: "timeout" });
    await vi.advanceTimersByTimeAsync(10_000);
    await result;
  });

  it("rejects an invalid UUID rather than constructing a URL", async () => {
    addModalOnClick(addButton(document), "modal-player-modal-not-a-uuid");

    await expect(
      extractAudiobook(document, new AbortController().signal)
    ).rejects.toMatchObject({ code: "invalid-identifier" });
  });

  it("rejects multiple newly activated modals as ambiguous", async () => {
    addButton(document).addEventListener("click", () => {
      for (const id of [
        modalId,
        `modal-player-modal-${uuid.replace("123e", "223e")}`,
      ]) {
        const modal = document.createElement("div");
        modal.id = id;
        document.body.append(modal);
      }
    });

    await expect(
      extractAudiobook(document, new AbortController().signal)
    ).rejects.toMatchObject({ code: "ambiguous-identifier" });
  });

  it("does not dispatch events when already cancelled", async () => {
    let clickCount = 0;
    addButton(document).addEventListener("click", () => {
      clickCount += 1;
    });
    const controller = new AbortController();
    controller.abort();

    await expect(
      extractAudiobook(document, controller.signal)
    ).rejects.toMatchObject({ code: "page-access" });
    expect(clickCount).toBe(0);
  });

  it("cancels promptly and clears timers when the signal aborts", async () => {
    vi.useFakeTimers();
    addButton(document);
    const controller = new AbortController();
    const result = extractAudiobook(document, controller.signal);
    controller.abort();
    await expect(result).rejects.toMatchObject({ code: "page-access" });
    expect(vi.getTimerCount()).toBe(0);
  });
});

describe("extractAudiobookMetadata", () => {
  it("extracts normalized title, first author link and series", () => {
    document.body.innerHTML = `
      <div data-cy="material-header-content">
        <h1>  The   Long
          Title </h1>
        <a href="/author">Some Author</a>
        <a href="/other">Another Link</a>
      </div>
      <div data-cy="material-description-series-42">
        <a href="/series">Series Name</a><span>, del 3 af 5</span>
      </div>`;

    expect(extractAudiobookMetadata(document)).toEqual({
      author: "Some Author",
      series: { name: "Series Name", number: "3" },
      title: "The Long Title",
    });
  });

  it("returns null fields when metadata elements are missing", () => {
    document.body.innerHTML = "<p>unrelated content</p>";
    expect(extractAudiobookMetadata(document)).toEqual({
      author: null,
      series: null,
      title: null,
    });
  });

  it("treats missing title and author as optional", () => {
    document.body.innerHTML = '<div data-cy="material-header-content"></div>';
    expect(extractAudiobookMetadata(document)).toEqual({
      author: null,
      series: null,
      title: null,
    });
  });

  it("finds the first number in visible series text, ignoring hidden content", () => {
    document.body.innerHTML = `
      <div data-cy="material-description-series-x">
        <a href="/series">Series Name</a>
        <span hidden>99</span>
        <span> · del 3</span>
      </div>`;

    expect(extractAudiobookMetadata(document).series).toEqual({
      name: "Series Name",
      number: "3",
    });
  });

  it("keeps the series name when no numeric match exists", () => {
    document.body.innerHTML = `
      <div data-cy="material-description-series-x">
        <a href="/series">Series Name</a><span>, udgave uden nummer</span>
      </div>`;

    expect(extractAudiobookMetadata(document).series).toEqual({
      name: "Series Name",
      number: null,
    });
  });

  it("keeps the series number when the name link is missing", () => {
    document.body.innerHTML =
      '<div data-cy="material-description-series-x">Del 12</div>';
    expect(extractAudiobookMetadata(document).series).toEqual({
      name: null,
      number: "12",
    });
  });

  it("returns a series object with null fields for an empty container", () => {
    document.body.innerHTML =
      '<div data-cy="material-description-series"></div>';
    expect(extractAudiobookMetadata(document).series).toEqual({
      name: null,
      number: null,
    });
  });

  it("does not throw on malformed DOM", () => {
    document.body.innerHTML =
      '<div data-cy="material-header-content"><h1></h1><a></a></div>';
    expect(() => extractAudiobookMetadata(document)).not.toThrow();
    expect(extractAudiobookMetadata(document)).toEqual({
      author: null,
      series: null,
      title: null,
    });
  });
});

describe("buildFilename", () => {
  it.each([
    {
      expected: "Frank Herbert - Dune 3 - Dune Messiah.ts",
      input: {
        author: "Frank Herbert",
        series: { name: "Dune", number: "3" },
        title: "Dune Messiah",
      },
    },
    {
      expected: "Frank Herbert - Dune Messiah.ts",
      input: { author: "Frank Herbert", series: null, title: "Dune Messiah" },
    },
    {
      expected: "Frank Herbert - Dune - Dune Messiah.ts",
      input: {
        author: "Frank Herbert",
        series: { name: "Dune", number: null },
        title: "Dune Messiah",
      },
    },
    {
      expected: "Dune 3 - Dune Messiah.ts",
      input: {
        author: null,
        series: { name: "Dune", number: "3" },
        title: "Dune Messiah",
      },
    },
    {
      expected: "Frank Herbert.ts",
      input: { author: "Frank Herbert", series: null, title: null },
    },
    {
      expected: "Dune Messiah.ts",
      input: { author: null, series: null, title: "Dune Messiah" },
    },
    {
      expected: "Audiobook.ts",
      input: { author: null, series: null, title: null },
    },
    {
      expected: "Audiobook.ts",
      input: { author: null, series: null, title: "   " },
    },
    {
      expected: "A B C - T i t le.ts",
      input: {
        author: "A/B:C",
        series: null,
        title: 'T<i>t"le\\/|?*',
      },
    },
    {
      expected: "A B C.ts",
      input: { author: null, series: null, title: "A\u0007B\nC" },
    },
    {
      expected: "Ok - Name.ts",
      input: { author: "Ok", series: null, title: "Name." },
    },
    {
      expected: "Ok.ts",
      input: { author: "Ok", series: null, title: "." },
    },
  ])("builds $expected", ({ input, expected }) => {
    expect(buildFilename(input)).toBe(expected);
  });
});

describe("parseAudiobookResult", () => {
  const validResult = {
    author: "Frank Herbert",
    filename: "Frank Herbert - Dune 3 - Dune Messiah.ts",
    series: { name: "Dune", number: "3" },
    title: "Dune Messiah",
    url: streamUrl,
  };

  it("accepts a complete result", () => {
    expect(parseAudiobookResult(validResult)).toEqual(validResult);
  });

  it("accepts null metadata and a null series", () => {
    const data = { ...validResult, author: null, series: null, title: null };
    expect(parseAudiobookResult(data)).toEqual(data);
  });

  it.each([
    null,
    "a string",
    { ...validResult, url: 42 },
    { ...validResult, filename: null },
    { ...validResult, title: ["array"] },
    { ...validResult, series: "Dune" },
    { ...validResult, series: { name: "Dune" } },
    { ...validResult, series: { name: 1, number: "3" } },
  ])("rejects malformed data: %j", (data) => {
    expect(parseAudiobookResult(data)).toBeNull();
  });
});

describe("isValidAudiobookUrl", () => {
  it("accepts only the fixed PubHub stream URL shape", () => {
    expect(isValidAudiobookUrl(streamUrl)).toBe(true);
  });

  it.each([
    "https://example.com/v1/stream/hls/123e4567-e89b-12d3-a456-426614174000/playlist.m3u8",
    `${streamUrl}?extra=1`,
    `${streamUrl}#fragment`,
    streamUrl.replace(uuid, "not-a-uuid"),
  ])("rejects an unexpected URL: %s", (url) => {
    expect(isValidAudiobookUrl(url)).toBe(false);
  });
});

describe("parseExtractionMessage", () => {
  const validResult = {
    author: null,
    filename: "Audiobook.ts",
    series: null,
    title: null,
    url: streamUrl,
  };

  it("accepts a valid result message", () => {
    expect(
      parseExtractionMessage({ data: validResult, type: "result" })
    ).toEqual({
      data: validResult,
      type: "result",
    });
  });

  it("accepts a valid error message", () => {
    expect(
      parseExtractionMessage({
        code: "timeout",
        message: "Timed out",
        type: "error",
      })
    ).toEqual({ code: "timeout", message: "Timed out", type: "error" });
  });

  it.each([
    null,
    { type: "result" },
    { data: { ...validResult, url: 4 }, type: "result" },
    { code: "unknown", message: "failed", type: "error" },
    { code: "timeout", message: 4, type: "error" },
  ])("rejects malformed messages: %j", (payload) => {
    expect(parseExtractionMessage(payload)).toBeNull();
  });
});
