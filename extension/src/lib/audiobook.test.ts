import { afterEach, describe, expect, it, vi } from "vitest";

import {
  extractAudiobook,
  extractAudiobookMetadata,
  extractCoverUrl,
  isValidAudiobookUrl,
  normalizePlayerModalUrl,
  parseAudiobookResult,
  parseExtractionMessage,
} from "./audiobook";
import type { AudiobookResult } from "./audiobook";
import { createLogger } from "./log";
import type { Logger } from "./log";

const uuid = "123e4567-e89b-12d3-a456-426614174000";
const modalId = `modal-player-modal-${uuid}`;
const streamUrl = `https://audio.api.streaming.pubhub.dk/v1/stream/hls/${uuid}/playlist.m3u8`;

const createThrowingWarnLogger = (): Logger =>
  createLogger({
    debug: () => {},
    error: () => {},
    info: () => {},
    warn: () => {
      throw new Error("sink failed");
    },
  });

const createSpyLogger = () => ({
  debug: vi.fn<Logger["debug"]>(),
  error: vi.fn<Logger["error"]>(),
  info: vi.fn<Logger["info"]>(),
  warn: vi.fn<Logger["warn"]>(),
});

const allLoggedText = (log: ReturnType<typeof createSpyLogger>): string =>
  JSON.stringify([
    ...log.debug.mock.calls,
    ...log.error.mock.calls,
    ...log.info.mock.calls,
    ...log.warn.mock.calls,
  ]);

const sourcePage = "http://localhost:3000/";
const expectedResult = (
  overrides: Partial<AudiobookResult> = {}
): AudiobookResult => ({
  author: null,
  coverUrl: null,
  series: null,
  sourcePageUrl: sourcePage,
  title: null,
  url: streamUrl,
  ...overrides,
});

const addCoverImage = (src: string | null): HTMLImageElement => {
  const region = document.createElement("div");
  region.className = "material-header__cover";
  const image = document.createElement("img");
  image.className = "cover__img";
  if (src !== null) {
    image.setAttribute("src", src);
  }
  region.append(image);
  document.body.append(region);
  return image;
};

const hasCensusEntry = (
  log: ReturnType<typeof createSpyLogger>,
  id: string,
  kind: string,
  visible?: boolean
): boolean =>
  log.debug.mock.calls.some(([message, context]) => {
    const serialized = JSON.stringify(context);
    return (
      message === "player modal census" &&
      serialized?.includes(`"id":"${id}"`) &&
      serialized.includes(`"kind":"${kind}"`) &&
      (visible === undefined || serialized.includes(`"visible":${visible}`))
    );
  });

const addButton = (doc: Document): HTMLButtonElement => {
  if (doc.querySelector('[data-cy="material-header-content"]') === null) {
    const header = doc.createElement("div");
    header.dataset.cy = "material-header-content";
    doc.body.prepend(header);
  }
  const button = doc.createElement("button");
  button.dataset.cy = "material-header-buttons-online-internal-player";
  doc.body.append(button);
  return button;
};

const mockHeaderQuerySelector = (
  header: HTMLElement,
  beforeQuery: () => void
) => {
  Object.defineProperty(header, "querySelector", {
    configurable: true,
    value: (selector: string) => {
      beforeQuery();
      return document.querySelector(
        `[data-cy="material-header-content"] ${selector}`
      );
    },
  });
};

const addModalOnClick = (button: HTMLButtonElement, id = modalId) => {
  button.addEventListener("click", () => {
    const modal = document.createElement("div");
    modal.id = id;
    document.body.append(modal);
  });
};

const addLivePlayerModal = (identifier = uuid): HTMLElement => {
  const modal = document.createElement("div");
  modal.className = "modal modal-show modal--center";
  for (const _ of [0, 1]) {
    const description = document.createElement("div");
    description.className = "modal__screen-reader-description";
    description.id = `modal-player-modal-${identifier}-description`;
    description.textContent = "Afspiller modal";
    modal.append(description);
  }
  document.body.append(modal);
  return modal;
};

afterEach(() => {
  vi.useRealTimers();
  document.body.replaceChildren();
  history.replaceState({}, "", "/");
});

describe("normalizePlayerModalUrl", () => {
  const before =
    "https://helsbib.dk/work-of%3A870970-basis%3A04910567?type=lydbog+(online)";

  it("normalizes the live modal URL despite query re-encoding", () => {
    const after =
      "https://helsbib.dk/work-of%3A870970-basis%3A04910567?type=lydbog+%28online%29&modal=player-modal-123e4567-e89b-12d3-a456-426614174000";

    expect(normalizePlayerModalUrl(after)).toBe(
      normalizePlayerModalUrl(before)
    );
  });

  it("ignores query parameter order and the player modal parameter", () => {
    expect(normalizePlayerModalUrl("https://helsbib.dk/book?a=1&b=two")).toBe(
      normalizePlayerModalUrl("https://helsbib.dk/book?b=two&a=1")
    );
    expect(
      normalizePlayerModalUrl(
        "https://helsbib.dk/book?a=1&modal=player-modal-id"
      )
    ).toBe(normalizePlayerModalUrl("https://helsbib.dk/book?a=1"));
  });

  it("keeps path, other query parameter, and hash changes significant", () => {
    const url = "https://helsbib.dk/book?a=1#section";

    expect(normalizePlayerModalUrl(url)).not.toBe(
      normalizePlayerModalUrl("https://helsbib.dk/other?a=1#section")
    );
    expect(normalizePlayerModalUrl(url)).not.toBe(
      normalizePlayerModalUrl("https://helsbib.dk/book?a=2#section")
    );
    expect(normalizePlayerModalUrl(url)).not.toBe(
      normalizePlayerModalUrl("https://helsbib.dk/book?a=1#other")
    );
  });
});

describe("extractAudiobook", () => {
  it("dispatches the exact mouse sequence and returns the new modal URL", async () => {
    const log = createSpyLogger();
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
      extractAudiobook(
        document,
        new AbortController().signal,
        10_000,
        new Set(),
        log
      )
    ).resolves.toMatchObject({ url: streamUrl });
    expect(log.warn).not.toHaveBeenCalled();
    expect(log.error).not.toHaveBeenCalled();
    expect(log.debug).toHaveBeenCalledWith("player button found", {
      buttonFound: true,
    });
    expect(log.debug).toHaveBeenCalledWith(
      "player activation click sequence dispatched",
      { eventCount: 3 }
    );
    expect(log.debug).toHaveBeenCalledWith("player modal candidate accepted", {
      candidateCount: 1,
      id: modalId,
      identifier: uuid,
      uuid,
      visible: true,
    });
    expect(log.info).toHaveBeenCalledWith(
      "player stream extracted",
      expect.objectContaining({
        identifier: uuid,
        modalId,
        source: "activated",
        uuid,
      })
    );
    expect(allLoggedText(log)).not.toContain(streamUrl);
    expect(events).toEqual(
      ["mousedown", "mouseup", "click"].map((type) => ({
        bubbles: true,
        cancelable: true,
        type,
        view: window,
      }))
    );
  });

  it("extracts metadata, the normalized source page, and a blank cover", async () => {
    const log = createSpyLogger();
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
      extractAudiobook(
        document,
        new AbortController().signal,
        10_000,
        new Set(),
        log
      )
    ).resolves.toEqual(
      expectedResult({
        author: "Frank Herbert",
        series: { name: "Dune", number: "3" },
        title: "Dune Messiah",
      })
    );
    expect(log.info).toHaveBeenCalledWith(
      "player stream extracted",
      expect.objectContaining({
        identifier: uuid,
        modalId,
        source: "activated",
        uuid,
      })
    );
    expect(allLoggedText(log)).not.toContain("Dune Messiah");
    expect(allLoggedText(log)).not.toContain(streamUrl);
    expect(log.warn).not.toHaveBeenCalled();
  });

  it("extracts a no-series book with null series and no filename", async () => {
    document.body.innerHTML = `
      <div data-cy="material-header-content">
        <h1>Dune Messiah</h1>
        <a href="/author">Frank Herbert</a>
      </div>`;
    addModalOnClick(addButton(document));

    const result = await extractAudiobook(
      document,
      new AbortController().signal
    );

    expect(result).toEqual(
      expectedResult({
        author: "Frank Herbert",
        title: "Dune Messiah",
      })
    );
    expect(result).not.toHaveProperty("filename");
  });

  it("logs a metadata getter error without blocking a valid URL", async () => {
    const log = createSpyLogger();
    const metadataError = new Error("metadata getter failed");
    document.body.innerHTML = `
      <div data-cy="material-header-content">
        <h1>Unreadable title</h1><a href="/author">Unreadable author</a>
      </div>`;
    const header = document.querySelector(
      '[data-cy="material-header-content"]'
    );
    if (header === null) {
      throw new Error("Expected material header fixture");
    }
    vi.spyOn(header, "querySelector").mockImplementation(() => {
      throw metadataError;
    });
    addModalOnClick(addButton(document));

    await expect(
      extractAudiobook(
        document,
        new AbortController().signal,
        10_000,
        new Set(),
        log
      )
    ).resolves.toEqual(expectedResult());
    expect(log.error).toHaveBeenCalledWith(
      "metadata extraction failed",
      expect.objectContaining({
        stage: "metadata-extraction",
        thrownKind: "error-object",
      })
    );
    expect(allLoggedText(log)).not.toContain(metadataError.message);
  });

  it("returns a valid URL with null metadata when the page has no metadata", async () => {
    addModalOnClick(addButton(document));

    await expect(
      extractAudiobook(document, new AbortController().signal)
    ).resolves.toEqual(expectedResult());
  });

  it("reads an already-open root without classifying it as stale", async () => {
    const log = createSpyLogger();
    const modal = document.createElement("div");
    modal.id = modalId;
    document.body.append(modal);
    addButton(document);

    await expect(
      extractAudiobook(
        document,
        new AbortController().signal,
        10_000,
        new Set(),
        log
      )
    ).resolves.toMatchObject({ url: streamUrl });
    expect(log.debug).not.toHaveBeenCalledWith(
      "player modal candidate rejected",
      expect.anything()
    );
  });

  it("reuses one visible UUID candidate without dispatching events", async () => {
    const button = addButton(document);
    const events = vi.fn<() => void>(() => {});
    button.addEventListener("mousedown", events);
    button.addEventListener("mouseup", events);
    button.addEventListener("click", events);
    const root = document.createElement("div");
    root.id = modalId;
    document.body.append(root);
    const log = createSpyLogger();

    await expect(
      extractAudiobook(
        document,
        new AbortController().signal,
        10_000,
        new Set(),
        log
      )
    ).resolves.toMatchObject({ url: streamUrl });
    expect(events).not.toHaveBeenCalled();
    expect(log.debug).toHaveBeenCalledWith(
      "player activation click sequence dispatched",
      { eventCount: 0, source: "already-open" }
    );
  });

  it("normalizes uppercase root UUIDs for grouping and URL output", async () => {
    addButton(document);
    const root = document.createElement("div");
    root.id = `modal-player-modal-${uuid.toUpperCase()}`;
    document.body.append(root);

    await expect(
      extractAudiobook(document, new AbortController().signal)
    ).resolves.toMatchObject({ url: streamUrl });
  });

  it("reuses duplicate visible roots with the same UUID without dispatching", async () => {
    const button = addButton(document);
    const events = vi.fn<() => void>(() => {});
    button.addEventListener("click", events);
    for (let index = 0; index < 2; index += 1) {
      const root = document.createElement("div");
      root.id =
        index === 0 ? modalId : `modal-player-modal-${uuid.toUpperCase()}`;
      document.body.append(root);
    }

    await expect(
      extractAudiobook(document, new AbortController().signal)
    ).resolves.toMatchObject({ url: streamUrl });
    expect(events).not.toHaveBeenCalled();
  });

  it("rejects distinct visible UUIDs without dispatching", async () => {
    const button = addButton(document);
    const events = vi.fn<() => void>(() => {});
    button.addEventListener("click", events);
    for (const identifier of [uuid, uuid.replace("123e", "223e")]) {
      const root = document.createElement("div");
      root.id = `modal-player-modal-${identifier}`;
      document.body.append(root);
    }

    await expect(
      extractAudiobook(document, new AbortController().signal)
    ).rejects.toMatchObject({ code: "ambiguous-identifier" });
    expect(events).not.toHaveBeenCalled();
  });

  it("reuses the live suffixed duplicate-description modal without dispatching", async () => {
    const button = addButton(document);
    const events = vi.fn<() => void>(() => {});
    button.addEventListener("mousedown", events);
    button.addEventListener("mouseup", events);
    button.addEventListener("click", events);
    const modal = addLivePlayerModal();

    await expect(
      extractAudiobook(document, new AbortController().signal)
    ).resolves.toMatchObject({ url: streamUrl });
    expect(events).not.toHaveBeenCalled();
    expect(modal.parentElement).toBe(document.body);
    expect(modal.className).toBe("modal modal-show modal--center");
    expect(modal.querySelector(`[id="${modalId}"]`)).toBeNull();
    expect(
      [...modal.children].filter(
        (element) =>
          element.className === "modal__screen-reader-description" &&
          element.id === `${modalId}-description` &&
          element.textContent === "Afspiller modal"
      )
    ).toHaveLength(2);
  });

  it("resolves the live suffixed duplicate-description modal after activation", async () => {
    const button = addButton(document);
    button.addEventListener("click", () => {
      addLivePlayerModal();
    });

    await expect(
      extractAudiobook(document, new AbortController().signal)
    ).resolves.toMatchObject({ url: streamUrl });
  });

  it("allows the player modal query parameter during extraction", async () => {
    history.replaceState(
      {},
      "",
      "/material/book?type=lydbog&check_logged_in=1"
    );
    addButton(document).addEventListener("click", () => {
      history.pushState(
        {},
        "",
        `${location.pathname}${location.search}&modal=player-modal-${uuid}`
      );
      addLivePlayerModal();
    });

    await expect(
      extractAudiobook(document, new AbortController().signal)
    ).resolves.toMatchObject({ url: streamUrl });
  });

  it("allows React to replace player and header elements with identical content", async () => {
    const header = document.createElement("div");
    header.dataset.cy = "material-header-content";
    header.innerHTML = "<h1>Book</h1><a>Author</a>";
    document.body.append(header);
    const button = addButton(document);
    button.addEventListener("click", () => {
      const replacementHeader = document.createElement("div");
      replacementHeader.dataset.cy = "material-header-content";
      replacementHeader.innerHTML = header.innerHTML;
      header.replaceWith(replacementHeader);
      const replacementButton = document.createElement("button");
      replacementButton.dataset.cy =
        "material-header-buttons-online-internal-player";
      button.replaceWith(replacementButton);
      addLivePlayerModal();
    });

    await expect(
      extractAudiobook(document, new AbortController().signal)
    ).resolves.toMatchObject({ url: streamUrl });
  });

  it("fails closed when the header text changes during activation", async () => {
    const log = createSpyLogger();
    const header = document.createElement("div");
    header.dataset.cy = "material-header-content";
    header.innerHTML = "<h1>Book One</h1><a>Author</a>";
    document.body.append(header);
    addButton(document).addEventListener("click", () => {
      const title = document.querySelector(
        '[data-cy="material-header-content"] h1'
      );
      if (title === null) {
        throw new Error("Expected material header title");
      }
      title.textContent = "Book Two";
      addLivePlayerModal();
    });

    await expect(
      extractAudiobook(
        document,
        new AbortController().signal,
        10_000,
        new Set(),
        log
      )
    ).rejects.toMatchObject({ code: "page-access" });
    expect(log.warn).toHaveBeenCalledWith(
      "player activation anchor check failed",
      expect.objectContaining({ check: "header-text-changed" })
    );
    expect(allLoggedText(log)).not.toContain("Book TwoAuthor");
    expect(log.warn).toHaveBeenCalledWith(
      "player modal revalidation failed",
      expect.objectContaining({
        candidateCount: 2,
        rawMatches: 2,
        reason: "anchor-mismatch",
        winningUuid: uuid,
      })
    );
  });

  it("fails closed when the material header disappears during activation", async () => {
    const log = createSpyLogger();
    const header = document.createElement("div");
    header.dataset.cy = "material-header-content";
    header.textContent = "Book title";
    document.body.append(header);
    addButton(document).addEventListener("click", () => {
      header.remove();
      addLivePlayerModal();
    });

    await expect(
      extractAudiobook(
        document,
        new AbortController().signal,
        10_000,
        new Set(),
        log
      )
    ).rejects.toMatchObject({ code: "page-access" });
    expect(log.warn).toHaveBeenCalledWith(
      "player activation anchor check failed",
      expect.objectContaining({ check: "header-missing" })
    );
  });

  it("fails closed when the player button is removed during activation", async () => {
    const log = createSpyLogger();
    const button = addButton(document);
    button.addEventListener("click", () => {
      button.remove();
      addLivePlayerModal();
    });

    await expect(
      extractAudiobook(
        document,
        new AbortController().signal,
        10_000,
        new Set(),
        log
      )
    ).rejects.toMatchObject({ code: "page-access" });
    expect(log.warn).toHaveBeenCalledWith(
      "player activation anchor check failed",
      expect.objectContaining({ check: "button-missing" })
    );
  });

  it("fails closed when the URL path changes during activation", async () => {
    const log = createSpyLogger();
    addButton(document).addEventListener("click", () => {
      history.pushState({}, "", "/another-material");
      addLivePlayerModal();
    });

    await expect(
      extractAudiobook(
        document,
        new AbortController().signal,
        10_000,
        new Set(),
        log
      )
    ).rejects.toMatchObject({ code: "page-access" });
    expect(log.warn).toHaveBeenCalledWith(
      "player activation anchor check failed",
      expect.objectContaining({ check: "url-changed" })
    );
  });

  it("logs a revalidation census mismatch when the candidate disappears", async () => {
    const log = createSpyLogger();
    const header = document.createElement("div");
    header.dataset.cy = "material-header-content";
    header.innerHTML = "<h1>Book</h1><a>Author</a>";
    document.body.append(header);
    let candidate: HTMLElement | undefined;
    mockHeaderQuerySelector(header, () => candidate?.remove());
    addButton(document).addEventListener("click", () => {
      candidate = document.createElement("div");
      candidate.id = modalId;
      document.body.append(candidate);
    });

    await expect(
      extractAudiobook(
        document,
        new AbortController().signal,
        10_000,
        new Set(),
        log
      )
    ).rejects.toMatchObject({ code: "page-access" });
    expect(log.warn).toHaveBeenCalledWith(
      "player modal revalidation failed",
      expect.objectContaining({
        candidateCount: 0,
        rawMatches: 0,
        reason: "census-mismatch",
        winningUuid: uuid,
      })
    );
  });

  it("logs ambiguity discovered during candidate revalidation", async () => {
    const log = createSpyLogger();
    const header = document.createElement("div");
    header.dataset.cy = "material-header-content";
    header.innerHTML = "<h1>Book</h1><a>Author</a>";
    document.body.append(header);
    const otherUuid = uuid.replace("123e", "223e");
    let inserted = false;
    mockHeaderQuerySelector(header, () => {
      if (!inserted) {
        inserted = true;
        const otherCandidate = document.createElement("div");
        otherCandidate.id = `modal-player-modal-${otherUuid}`;
        document.body.append(otherCandidate);
      }
    });
    addButton(document).addEventListener("click", () => {
      const candidate = document.createElement("div");
      candidate.id = modalId;
      document.body.append(candidate);
    });

    await expect(
      extractAudiobook(
        document,
        new AbortController().signal,
        10_000,
        new Set(),
        log
      )
    ).rejects.toMatchObject({ code: "ambiguous-identifier" });
    expect(log.warn).toHaveBeenCalledWith(
      "player modal revalidation failed",
      expect.objectContaining({
        candidateCount: 2,
        rawMatches: 2,
        reason: "ambiguous-at-revalidation",
        winningUuid: uuid,
      })
    );
  });

  it("logs an aborted candidate revalidation with its census", async () => {
    const log = createSpyLogger();
    const controller = new AbortController();
    const header = document.createElement("div");
    header.dataset.cy = "material-header-content";
    header.innerHTML = "<h1>Book</h1><a>Author</a>";
    document.body.append(header);
    let aborted = false;
    mockHeaderQuerySelector(header, () => {
      if (!aborted) {
        aborted = true;
        controller.abort();
      }
    });
    addButton(document).addEventListener("click", () => {
      const candidate = document.createElement("div");
      candidate.id = modalId;
      document.body.append(candidate);
    });

    await expect(
      extractAudiobook(document, controller.signal, 10_000, new Set(), log)
    ).rejects.toMatchObject({ code: "page-access" });
    expect(log.warn).toHaveBeenCalledWith(
      "player modal revalidation failed",
      expect.objectContaining({
        candidateCount: 1,
        rawMatches: 1,
        reason: "aborted",
        winningUuid: uuid,
      })
    );
  });

  it("rechecks a newly inserted root's current UUID before resolving", async () => {
    const button = addButton(document);
    button.addEventListener("click", () => {
      const root = document.createElement("div");
      root.id = `modal-player-modal-${uuid}`;
      document.body.append(root);
      root.id = `modal-player-modal-${uuid.replace("123e", "223e")}`;
    });

    await expect(
      extractAudiobook(document, new AbortController().signal)
    ).resolves.toMatchObject({
      url: `https://audio.api.streaming.pubhub.dk/v1/stream/hls/${uuid.replace("123e", "223e")}/playlist.m3u8`,
    });
  });

  it("waits past stale candidates for a delayed new modal", async () => {
    vi.useFakeTimers();
    const staleModal = document.createElement("div");
    staleModal.id = `modal-player-modal-${uuid.replace("123e", "223e")}`;
    staleModal.hidden = true;
    document.body.append(staleModal);
    addButton(document).addEventListener("click", () => {
      window.setTimeout(() => {
        const modal = document.createElement("div");
        modal.id = `modal-player-modal-${uuid.replace("123e", "323e")}`;
        document.body.append(modal);
      }, 250);
    });
    const extraction = extractAudiobook(document, new AbortController().signal);

    await vi.advanceTimersByTimeAsync(250);
    await expect(extraction).resolves.toMatchObject({
      url: `https://audio.api.streaming.pubhub.dk/v1/stream/hls/${uuid.replace("123e", "323e")}/playlist.m3u8`,
    });
  });

  it("reuses a visible pre-existing player instead of toggling it", async () => {
    const staleId = `modal-player-modal-${uuid.replace("123e", "223e")}`;
    const staleModal = document.createElement("div");
    staleModal.id = staleId;
    staleModal.style.display = "block";
    document.body.append(staleModal);
    addModalOnClick(
      addButton(document),
      `modal-player-modal-${uuid.replace("123e", "323e")}`
    );

    await expect(
      extractAudiobook(document, new AbortController().signal)
    ).resolves.toMatchObject({
      url: `https://audio.api.streaming.pubhub.dk/v1/stream/hls/${uuid.replace("123e", "223e")}/playlist.m3u8`,
    });
  });

  it("does not fail early because a hidden pre-existing player exists", async () => {
    vi.useFakeTimers();
    const modal = document.createElement("div");
    modal.id = modalId;
    modal.hidden = true;
    document.body.append(modal);
    addButton(document);
    const extraction = extractAudiobook(document, new AbortController().signal);
    const settled = extraction.then(
      () => true,
      () => true
    );

    await vi.advanceTimersByTimeAsync(9999);
    expect(await Promise.race([settled, Promise.resolve(false)])).toBe(false);
    await vi.advanceTimersByTimeAsync(1);
    await expect(extraction).rejects.toMatchObject({ code: "timeout" });
  });

  it("rejects distinct visible pre-existing players without dispatching", async () => {
    for (const id of [
      modalId,
      `modal-player-modal-${uuid.replace("123e", "223e")}`,
    ]) {
      const modal = document.createElement("div");
      modal.id = id;
      modal.style.display = "block";
      document.body.append(modal);
    }
    addButton(document);

    await expect(
      extractAudiobook(document, new AbortController().signal)
    ).rejects.toMatchObject({ code: "ambiguous-identifier" });
  });

  it("does not accept a pre-existing hidden candidate when the click makes it visible", async () => {
    vi.useFakeTimers();
    const ancestor = document.createElement("section");
    ancestor.hidden = true;
    const modal = document.createElement("div");
    modal.id = `${modalId}-description`;
    ancestor.append(modal);
    document.body.append(ancestor);
    addButton(document).addEventListener("click", () => {
      window.setTimeout(() => {
        ancestor.hidden = false;
      }, 25);
    });

    const extraction = extractAudiobook(document, new AbortController().signal);
    const rejection = expect(extraction).rejects.toMatchObject({
      code: "timeout",
    });
    await vi.advanceTimersByTimeAsync(10_000);
    await rejection;
  });

  it("reuses a pre-existing visible modal before any activation", async () => {
    vi.useFakeTimers();
    const modal = document.createElement("div");
    modal.id = modalId;
    document.body.append(modal);
    addButton(document);
    await expect(
      extractAudiobook(document, new AbortController().signal)
    ).resolves.toMatchObject({ url: streamUrl });
  });

  it("does not accept multiple pre-existing hidden roots after activation", async () => {
    vi.useFakeTimers();
    const otherUuid = uuid.replace("123e", "223e");
    const modals = [uuid, otherUuid].map((identifier) => {
      const modal = document.createElement("div");
      modal.id = `modal-player-modal-${identifier}`;
      modal.hidden = true;
      document.body.append(modal);
      return modal;
    });
    addButton(document).addEventListener("click", () => {
      for (const modal of modals) {
        modal.hidden = false;
      }
    });

    const extraction = extractAudiobook(document, new AbortController().signal);
    const rejection = expect(extraction).rejects.toMatchObject({
      code: "timeout",
    });
    await vi.advanceTimersByTimeAsync(10_000);
    await rejection;
  });

  it("prefers a new visible modal over a pre-existing hidden modal that stays hidden", async () => {
    const oldModal = document.createElement("div");
    oldModal.id = modalId;
    oldModal.hidden = true;
    document.body.append(oldModal);
    addModalOnClick(
      addButton(document),
      `modal-player-modal-${uuid.replace("123e", "223e")}`
    );

    await expect(
      extractAudiobook(document, new AbortController().signal)
    ).resolves.toMatchObject({
      url: `https://audio.api.streaming.pubhub.dk/v1/stream/hls/${uuid.replace("123e", "223e")}/playlist.m3u8`,
    });
  });

  it("times out when a pre-existing hidden modal does not transition", async () => {
    vi.useFakeTimers();
    const modal = document.createElement("div");
    modal.id = modalId;
    modal.hidden = true;
    document.body.append(modal);
    addButton(document);
    const extraction = extractAudiobook(document, new AbortController().signal);
    const rejection = expect(extraction).rejects.toMatchObject({
      code: "timeout",
    });

    await vi.advanceTimersByTimeAsync(10_000);
    await rejection;
  });

  it("accepts a newly inserted hidden modal once it becomes visible", async () => {
    vi.useFakeTimers();
    const log = createSpyLogger();
    addButton(document).addEventListener("click", () => {
      const modal = document.createElement("div");
      modal.id = modalId;
      modal.hidden = true;
      modal.style.display = "none";
      document.body.append(modal);
      window.setTimeout(() => {
        modal.hidden = false;
        modal.style.removeProperty("display");
      }, 250);
    });
    const extraction = extractAudiobook(
      document,
      new AbortController().signal,
      10_000,
      new Set(),
      log
    );

    await vi.advanceTimersByTimeAsync(250);
    await expect(extraction).resolves.toMatchObject({ url: streamUrl });
    expect(hasCensusEntry(log, modalId, "candidate", false)).toBe(true);
    expect(log.warn).not.toHaveBeenCalled();
  });

  it("logs hidden candidates and still waits for visible activation evidence", async () => {
    vi.useFakeTimers();
    const log = createSpyLogger();
    addButton(document).addEventListener("click", () => {
      const modal = document.createElement("div");
      modal.id = modalId;
      modal.setAttribute("aria-hidden", "true");
      modal.style.display = "none";
      document.body.append(modal);
    });
    const extraction = extractAudiobook(
      document,
      new AbortController().signal,
      10_000,
      new Set(),
      log
    );
    const settled = extraction.then(
      () => true,
      () => true
    );

    await vi.advanceTimersByTimeAsync(9999);
    expect(await Promise.race([settled, Promise.resolve(false)])).toBe(false);
    await vi.advanceTimersByTimeAsync(1);
    await expect(extraction).rejects.toMatchObject({ code: "timeout" });
    expect(hasCensusEntry(log, modalId, "candidate", false)).toBe(true);
  });

  it("times out when no modal candidates appear after activation", async () => {
    vi.useFakeTimers();
    const log = createSpyLogger();
    addButton(document);
    const extraction = extractAudiobook(
      document,
      new AbortController().signal,
      100,
      new Set(),
      log
    );
    const rejection = expect(extraction).rejects.toMatchObject({
      code: "timeout",
    });

    await vi.advanceTimersByTimeAsync(100);
    await rejection;
    expect(
      log.debug.mock.calls.some(
        ([message, context]) =>
          message === "player modal census" &&
          (JSON.stringify(context)?.includes('"rawMatches":0') ?? false)
      )
    ).toBe(true);
  });

  it("accepts duplicate candidates including the real modal description", async () => {
    const log = createSpyLogger();
    addButton(document).addEventListener("click", () => {
      const description = document.createElement("div");
      description.id = `${modalId}-description`;
      document.body.append(description);
      const modal = document.createElement("div");
      modal.id = modalId;
      document.body.append(modal);
    });

    await expect(
      extractAudiobook(
        document,
        new AbortController().signal,
        10_000,
        new Set(),
        log
      )
    ).resolves.toMatchObject({ url: streamUrl });
    expect(log.debug).toHaveBeenCalledWith("player modal candidate accepted", {
      candidateCount: 2,
      id: `${modalId}-description`,
      identifier: uuid,
      uuid,
      visible: true,
    });
    expect(log.debug).toHaveBeenCalledWith(
      "player modal resolution census",
      expect.objectContaining({
        candidateIds: [`${modalId}-description`, modalId],
        winningUuid: uuid,
      })
    );
  });

  it("waits until the deadline before rejecting candidates without a UUID", async () => {
    vi.useFakeTimers();
    const log = createSpyLogger();
    addButton(document).addEventListener("click", () => {
      for (const id of ["modal-player-modal-not-a-uuid", `${modalId}-`]) {
        const modal = document.createElement("div");
        modal.id = id;
        document.body.append(modal);
      }
    });
    const extraction = extractAudiobook(
      document,
      new AbortController().signal,
      10_000,
      new Set(),
      log
    );
    const settled = extraction.then(
      () => true,
      () => true
    );

    expect(
      hasCensusEntry(log, "modal-player-modal-not-a-uuid", "malformed", true)
    ).toBe(true);
    await vi.advanceTimersByTimeAsync(9999);
    expect(await Promise.race([settled, Promise.resolve(false)])).toBe(false);
    await vi.advanceTimersByTimeAsync(1);
    await expect(extraction).rejects.toMatchObject({
      code: "invalid-identifier",
    });
  });

  it("logs a throwing modal id getter and returns a page-access error", async () => {
    const log = createSpyLogger();
    const getterError = new Error("malformed id getter");
    addButton(document).addEventListener("click", () => {
      const modal = document.createElement("div");
      modal.id = modalId;
      Object.defineProperty(modal, "id", {
        get() {
          throw getterError;
        },
      });
      document.body.append(modal);
    });

    await expect(
      extractAudiobook(
        document,
        new AbortController().signal,
        10_000,
        new Set(),
        log
      )
    ).rejects.toMatchObject({ code: "page-access" });
    expect(log.error).toHaveBeenCalledWith(
      "player modal inspection failed",
      expect.objectContaining({
        stage: "post-dispatch-census",
        thrownKind: "error-object",
      })
    );
    expect(allLoggedText(log)).not.toContain(getterError.message);
  });

  it("reaches observer setup with a window-backed document whose root is unavailable", async () => {
    addButton(document);
    const originalDescriptor = Object.getOwnPropertyDescriptor(
      document,
      "documentElement"
    );
    let documentElementReads = 0;
    Object.defineProperty(document, "documentElement", {
      configurable: true,
      get: () => {
        documentElementReads += 1;
        return null;
      },
    });

    try {
      expect(document.defaultView).toBe(window);
      await expect(
        extractAudiobook(document, new AbortController().signal)
      ).rejects.toMatchObject({ code: "page-access" });
      expect(documentElementReads).toBeGreaterThan(0);
    } finally {
      if (originalDescriptor) {
        Object.defineProperty(document, "documentElement", originalDescriptor);
      } else {
        Reflect.deleteProperty(document, "documentElement");
      }
    }
  });

  it("cleans up the observer, timers and abort listener after successful extraction", async () => {
    vi.useFakeTimers();
    const disconnect = vi.spyOn(MutationObserver.prototype, "disconnect");
    const button = addButton(document);
    addModalOnClick(button);
    const controller = new AbortController();
    const addAbortListener = vi.spyOn(controller.signal, "addEventListener");
    const removeAbortListener = vi.spyOn(
      controller.signal,
      "removeEventListener"
    );

    await extractAudiobook(document, controller.signal);

    expect(disconnect).toHaveBeenCalledOnce();
    expect(vi.getTimerCount()).toBe(0);
    expect(addAbortListener).toHaveBeenCalledWith(
      "abort",
      expect.any(Function),
      { once: true }
    );
    expect(removeAbortListener).toHaveBeenCalledWith(
      "abort",
      expect.any(Function)
    );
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

  it("uses an actionable timeout message", async () => {
    vi.useFakeTimers();
    addButton(document);
    const result = expect(
      extractAudiobook(document, new AbortController().signal)
    ).rejects.toThrow(/sign-in|sign in/iu);
    await vi.advanceTimersByTimeAsync(10_000);
    await result;
  });

  it("logs when the extraction deadline fires", async () => {
    vi.useFakeTimers();
    const log = createSpyLogger();
    addButton(document);
    const extraction = extractAudiobook(
      document,
      new AbortController().signal,
      1000,
      new Set(),
      log
    );
    const settled = extraction.then(
      () => true,
      () => true
    );

    await vi.advanceTimersByTimeAsync(999);
    expect(await Promise.race([settled, Promise.resolve(false)])).toBe(false);
    await vi.advanceTimersByTimeAsync(1);
    await expect(extraction).rejects.toMatchObject({ code: "timeout" });
    expect(log.warn).toHaveBeenCalledWith(
      "player activation timed out",
      expect.objectContaining({
        invalidCandidateIds: [],
        mutationSummary: { insertions: 0, removals: 0 },
        reason: "timeout",
        timeoutMs: 1000,
      })
    );
    const dispatchDiagnostic = JSON.stringify(
      log.info.mock.calls.find(
        ([message]) => message === "player activation dispatching"
      )?.[1]
    );
    expect(dispatchDiagnostic).toContain('"documentReadyState":"complete"');
    expect(dispatchDiagnostic).toContain('"matchingButtonCount":1');
    expect(dispatchDiagnostic).toContain('"rawPrefixMatchCount":0');
    expect(dispatchDiagnostic).toContain('"connected":true');
    expect(dispatchDiagnostic).toContain('"disabled":false');
    expect(dispatchDiagnostic).toContain('"visible":true');
    expect(
      log.info.mock.calls.some(
        ([message, context]) =>
          message === "player activation dispatch outcomes" &&
          (JSON.stringify(context)?.includes('"type":"click"') ?? false)
      )
    ).toBe(true);
    expect(
      log.debug.mock.calls.some(
        ([message, context]) =>
          message === "player modal census" &&
          (JSON.stringify(context)?.includes('"rawMatches":0') ?? false)
      )
    ).toBe(true);
  });

  it("still times out and cleans up when the logger sink throws", async () => {
    vi.useFakeTimers();
    const disconnect = vi.spyOn(MutationObserver.prototype, "disconnect");
    addButton(document);
    const extraction = extractAudiobook(
      document,
      new AbortController().signal,
      30,
      new Set(),
      createThrowingWarnLogger()
    );
    const settled = extraction.then(
      () => true,
      () => true
    );

    await vi.advanceTimersByTimeAsync(30);
    expect(await Promise.race([settled, Promise.resolve(false)])).toBe(true);
    await expect(extraction).rejects.toMatchObject({ code: "timeout" });
    expect(vi.getTimerCount()).toBe(0);
    expect(disconnect).toHaveBeenCalledOnce();
  });

  it("reports and logs a missing player button", async () => {
    const log = createSpyLogger();
    await expect(
      extractAudiobook(
        document,
        new AbortController().signal,
        10_000,
        new Set(),
        log
      )
    ).rejects.toMatchObject({ code: "missing-button" });
    expect(log.warn).toHaveBeenCalledWith(
      "player button not found",
      expect.objectContaining({ buttonFound: false, reason: "missing-button" })
    );
  });

  it("never accepts a pre-existing hidden candidate on the activation path", async () => {
    vi.useFakeTimers();
    const staleModal = document.createElement("div");
    staleModal.id = `${modalId}-description`;
    staleModal.hidden = true;
    document.body.append(staleModal);
    addButton(document);

    const extraction = extractAudiobook(document, new AbortController().signal);
    const rejection = expect(extraction).rejects.toMatchObject({
      code: "timeout",
    });
    await vi.advanceTimersByTimeAsync(10_000);
    await rejection;
  });

  it("logs valid UUID suffixes as ordinary candidate details", async () => {
    const log = createSpyLogger();
    addButton(document).addEventListener("click", () => {
      addLivePlayerModal();
    });

    await expect(
      extractAudiobook(
        document,
        new AbortController().signal,
        10_000,
        new Set(),
        log
      )
    ).resolves.toMatchObject({ url: streamUrl });
    expect(
      log.debug.mock.calls.some(
        ([message, context]) =>
          message === "player modal census" &&
          (JSON.stringify(context)?.includes('"suffix":"-description"') ??
            false) &&
          (JSON.stringify(context)?.includes('"kind":"candidate"') ?? false)
      )
    ).toBe(true);
  });

  it("prefers the only visible candidate when another new candidate is hidden", async () => {
    addButton(document).addEventListener("click", () => {
      const hiddenModal = document.createElement("div");
      hiddenModal.id = `modal-player-modal-${uuid.replace("123e", "223e")}`;
      hiddenModal.hidden = true;
      document.body.append(hiddenModal);
      const visibleModal = document.createElement("div");
      visibleModal.id = `modal-player-modal-${uuid.replace("123e", "323e")}`;
      document.body.append(visibleModal);
    });

    await expect(
      extractAudiobook(document, new AbortController().signal)
    ).resolves.toMatchObject({
      url: `https://audio.api.streaming.pubhub.dk/v1/stream/hls/${uuid.replace("123e", "323e")}/playlist.m3u8`,
    });
  });

  it("accepts synchronous visible duplicate modals with the same UUID", async () => {
    const log = createSpyLogger();
    addButton(document).addEventListener("click", () => {
      for (const _ of [0, 1]) {
        const modal = document.createElement("div");
        modal.id = modalId;
        document.body.append(modal);
      }
      const hiddenModal = document.createElement("div");
      hiddenModal.id = `modal-player-modal-${uuid.replace("123e", "223e")}`;
      hiddenModal.hidden = true;
      document.body.append(hiddenModal);
    });

    await expect(
      extractAudiobook(
        document,
        new AbortController().signal,
        10_000,
        new Set(),
        log
      )
    ).resolves.toMatchObject({ url: streamUrl });
    expect(log.debug).toHaveBeenCalledWith("player modal candidate accepted", {
      candidateCount: 2,
      id: modalId,
      identifier: uuid,
      uuid,
      visible: true,
    });
    expect(log.warn).not.toHaveBeenCalledWith(
      "player modal candidates rejected",
      expect.objectContaining({ reason: "ambiguous" })
    );
  });

  it("accepts observer-delivered visible duplicate modals with the same UUID", async () => {
    vi.useFakeTimers();
    addButton(document).addEventListener("click", () => {
      window.setTimeout(() => {
        for (const _ of [0, 1]) {
          const modal = document.createElement("div");
          modal.id = modalId;
          document.body.append(modal);
        }
      }, 25);
    });
    const extraction = extractAudiobook(document, new AbortController().signal);
    const settled = Promise.allSettled([extraction]);

    await vi.advanceTimersByTimeAsync(25);
    expect(await settled).toMatchObject([
      { status: "fulfilled", value: { url: streamUrl } },
    ]);
  });

  it("rejects observer-delivered visible duplicates with different UUIDs as ambiguous", async () => {
    vi.useFakeTimers();
    const otherUuid = uuid.replace("123e", "223e");
    addButton(document).addEventListener("click", () => {
      window.setTimeout(() => {
        for (const id of [
          `${modalId}-description`,
          `modal-player-modal-${otherUuid}-description`,
        ]) {
          const modal = document.createElement("div");
          modal.id = id;
          document.body.append(modal);
        }
      }, 25);
    });
    const extraction = extractAudiobook(document, new AbortController().signal);
    const settled = Promise.allSettled([extraction]);

    await vi.advanceTimersByTimeAsync(25);
    expect(await settled).toMatchObject([
      { reason: { code: "ambiguous-identifier" }, status: "rejected" },
    ]);
  });

  it("logs each ambiguous candidate with its id and UUID", async () => {
    const log = createSpyLogger();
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
      extractAudiobook(
        document,
        new AbortController().signal,
        10_000,
        new Set(),
        log
      )
    ).rejects.toMatchObject({ code: "ambiguous-identifier" });
    expect(log.warn).toHaveBeenCalledWith(
      "player modal candidates rejected",
      expect.objectContaining({
        identifiers: [uuid, uuid.replace("123e", "223e")],
        reason: "ambiguous",
      })
    );
    expect(hasCensusEntry(log, modalId, "candidate", true)).toBe(true);
  });

  it("logs an already-cancelled extraction without dispatching events", async () => {
    const log = createSpyLogger();
    let clickCount = 0;
    addButton(document).addEventListener("click", () => {
      clickCount += 1;
    });
    const controller = new AbortController();
    controller.abort();

    await expect(
      extractAudiobook(document, controller.signal, 10_000, new Set(), log)
    ).rejects.toMatchObject({ code: "page-access" });
    expect(clickCount).toBe(0);
    expect(log.warn).toHaveBeenCalledWith(
      "extraction aborted",
      expect.objectContaining({ reason: "already-aborted" })
    );
  });

  it("still aborts and cleans up when the logger sink throws", async () => {
    vi.useFakeTimers();
    const disconnect = vi.spyOn(MutationObserver.prototype, "disconnect");
    addButton(document);
    const controller = new AbortController();
    const extraction = extractAudiobook(
      document,
      controller.signal,
      10_000,
      new Set(),
      createThrowingWarnLogger()
    );

    expect(() => {
      controller.abort();
    }).not.toThrow();
    await expect(extraction).rejects.toMatchObject({ code: "page-access" });
    expect(vi.getTimerCount()).toBe(0);
    expect(disconnect).toHaveBeenCalledOnce();
  });

  it("logs cancellation and clears timers when the signal aborts", async () => {
    vi.useFakeTimers();
    const log = createSpyLogger();
    addButton(document);
    const disconnect = vi.spyOn(MutationObserver.prototype, "disconnect");
    const controller = new AbortController();
    const removeAbortListener = vi.spyOn(
      controller.signal,
      "removeEventListener"
    );
    const result = extractAudiobook(
      document,
      controller.signal,
      10_000,
      new Set(),
      log
    );
    controller.abort();
    await expect(result).rejects.toMatchObject({ code: "page-access" });
    expect(log.warn).toHaveBeenCalledWith(
      "extraction aborted",
      expect.objectContaining({ reason: "signal-aborted" })
    );
    expect(vi.getTimerCount()).toBe(0);
    expect(disconnect).toHaveBeenCalledOnce();
    expect(removeAbortListener).toHaveBeenCalledWith(
      "abort",
      expect.any(Function)
    );
  });

  it("returns the normalized book-details URL and cover for an activated player", async () => {
    history.replaceState(
      {},
      "",
      "/work/work-of:x?type=lydbog&check_logged_in=1#details"
    );
    addCoverImage("https://example.test/covers/book-1.jpg?size=large&token=t");
    addButton(document).addEventListener("click", () => {
      history.pushState(
        {},
        "",
        `${location.pathname}${location.search}&modal=player-modal-${uuid}${location.hash}`
      );
      addLivePlayerModal();
    });

    await expect(
      extractAudiobook(document, new AbortController().signal)
    ).resolves.toEqual(
      expectedResult({
        coverUrl: "https://example.test/covers/book-1.jpg?size=large&token=t",
        sourcePageUrl:
          "http://localhost:3000/work/work-of:x?check_logged_in=1&type=lydbog#details",
      })
    );
  });

  it("returns source page and cover for an already-open player", async () => {
    history.replaceState(
      {},
      "",
      `/work/work-of:x?modal=player-modal-${uuid}&type=lydbog`
    );
    addCoverImage("/covers/book-1.jpg");
    const modal = document.createElement("div");
    modal.id = modalId;
    document.body.append(modal);
    addButton(document);

    await expect(
      extractAudiobook(document, new AbortController().signal)
    ).resolves.toEqual(
      expectedResult({
        coverUrl: "http://localhost:3000/covers/book-1.jpg",
        sourcePageUrl: "http://localhost:3000/work/work-of:x?type=lydbog",
      })
    );
  });

  it("rejects when the header changes during the cover read", async () => {
    const header = document.createElement("div");
    header.dataset.cy = "material-header-content";
    header.innerHTML = "<h1>Book One</h1><a>Author</a>";
    document.body.append(header);
    const title = header.querySelector("h1");
    if (title === null) {
      throw new Error("Expected material header title");
    }
    const image = addCoverImage("https://example.test/cover.jpg");
    const realGetAttribute = image.getAttribute.bind(image);
    vi.spyOn(image, "getAttribute").mockImplementation((name: string) => {
      if (name === "src") {
        title.textContent = "Book Two";
      }
      return realGetAttribute(name);
    });
    addButton(document).addEventListener("click", () => {
      const modal = document.createElement("div");
      modal.id = modalId;
      document.body.append(modal);
    });

    await expect(
      extractAudiobook(document, new AbortController().signal)
    ).rejects.toMatchObject({ code: "page-access" });
  });

  it("rejects when the page URL changes during the cover read", async () => {
    const image = addCoverImage("https://example.test/cover.jpg");
    const realGetAttribute = image.getAttribute.bind(image);
    vi.spyOn(image, "getAttribute").mockImplementation((name: string) => {
      if (name === "src") {
        history.pushState({}, "", "/another-material");
      }
      return realGetAttribute(name);
    });
    addButton(document).addEventListener("click", () => {
      const modal = document.createElement("div");
      modal.id = modalId;
      document.body.append(modal);
    });

    await expect(
      extractAudiobook(document, new AbortController().signal)
    ).rejects.toMatchObject({ code: "page-access" });
  });

  it("rejects when the signal aborts during the cover read", async () => {
    const controller = new AbortController();
    const image = addCoverImage("https://example.test/cover.jpg");
    const realGetAttribute = image.getAttribute.bind(image);
    vi.spyOn(image, "getAttribute").mockImplementation((name: string) => {
      if (name === "src") {
        controller.abort();
      }
      return realGetAttribute(name);
    });
    addButton(document).addEventListener("click", () => {
      const modal = document.createElement("div");
      modal.id = modalId;
      document.body.append(modal);
    });

    await expect(
      extractAudiobook(document, controller.signal)
    ).rejects.toMatchObject({ code: "page-access" });
  });

  it("makes no fetch or XHR calls while extracting a result", async () => {
    const fetchSpy = vi.spyOn(window, "fetch");
    const xhrOpenSpy = vi.spyOn(window.XMLHttpRequest.prototype, "open");
    const imageCount = document.querySelectorAll("img").length;
    addCoverImage("https://example.test/cover.jpg");
    addModalOnClick(addButton(document));

    await expect(
      extractAudiobook(document, new AbortController().signal)
    ).resolves.toMatchObject({ coverUrl: "https://example.test/cover.jpg" });
    expect(fetchSpy).not.toHaveBeenCalled();
    expect(xhrOpenSpy).not.toHaveBeenCalled();
    expect(document.querySelectorAll("img")).toHaveLength(imageCount + 1);
  });
});

describe("extractCoverUrl", () => {
  it.each([
    {
      raw: "https://example.test/c.jpg",
      resolved: "https://example.test/c.jpg",
    },
    { raw: "/covers/c.jpg", resolved: "http://localhost:3000/covers/c.jpg" },
    {
      raw: "covers/c.jpg",
      resolved: "http://localhost:3000/work/covers/c.jpg",
    },
    {
      raw: "//cdn.example.test/c.jpg",
      resolved: "http://cdn.example.test/c.jpg",
    },
    {
      raw: "  https://example.test/spaced.jpg  ",
      resolved: "https://example.test/spaced.jpg",
    },
    {
      raw: "https://example.test/c.jpg?size=1&sig=abc",
      resolved: "https://example.test/c.jpg?size=1&sig=abc",
    },
  ])("resolves $raw against the source page", ({ raw, resolved }) => {
    history.replaceState({}, "", "/work/work-of:x?type=lydbog");
    addCoverImage(raw);

    expect(
      extractCoverUrl(
        document,
        "http://localhost:3000/work/work-of:x?type=lydbog"
      )
    ).toBe(resolved);
  });

  it.each([
    { name: "missing cover node", setup: () => {} },
    {
      name: "missing src attribute",
      setup: () => {
        addCoverImage(null);
      },
    },
    {
      name: "empty value",
      setup: () => {
        addCoverImage("");
      },
    },
    {
      name: "whitespace value",
      setup: () => {
        addCoverImage("   ");
      },
    },
    {
      name: "malformed URL",
      setup: () => {
        addCoverImage("https://");
      },
    },
    {
      name: "data scheme",
      setup: () => {
        addCoverImage("data:image/png;base64,x");
      },
    },
    {
      name: "blob scheme",
      setup: () => {
        addCoverImage("blob:https://x/y");
      },
    },
    {
      name: "ftp scheme",
      setup: () => {
        addCoverImage("ftp://example.test/c.jpg");
      },
    },
    {
      name: "file scheme",
      setup: () => {
        addCoverImage("file:///etc/passwd");
      },
    },
    {
      name: "credential-bearing URL",
      setup: () => {
        addCoverImage("https://user:pw@example.test/c.jpg");
      },
    },
  ])("returns null for $name", ({ setup }) => {
    setup();
    expect(
      extractCoverUrl(document, "http://localhost:3000/work/work-of:x")
    ).toBeNull();
  });

  it("returns null when distinct candidates compete", () => {
    addCoverImage("https://example.test/one.jpg");
    addCoverImage("https://example.test/two.jpg");

    expect(
      extractCoverUrl(document, "http://localhost:3000/work/work-of:x")
    ).toBeNull();
  });

  it("deduplicates representations resolving to the same URL", () => {
    addCoverImage("/covers/one.jpg");
    addCoverImage("http://localhost:3000/covers/one.jpg");

    expect(
      extractCoverUrl(document, "http://localhost:3000/work/work-of:x")
    ).toBe("http://localhost:3000/covers/one.jpg");
  });

  it("fails closed when one candidate is malformed", () => {
    addCoverImage("https://example.test/good.jpg");
    addCoverImage("data:image/png;base64,x");

    expect(
      extractCoverUrl(document, "http://localhost:3000/work/work-of:x")
    ).toBeNull();
  });

  it("ignores cover-classed images outside the material cover region", () => {
    document.body.innerHTML = `
      <div data-cy="material-editions-disclosure"><img class="cover__img" src="https://example.test/edition.jpg"></div>
      <div data-cy="link-no-style"><img class="cover__img" src="https://example.test/reco.jpg"></div>
      <img src="https://example.test/logo.png">`;
    addCoverImage("https://example.test/current.jpg");

    expect(
      extractCoverUrl(document, "http://localhost:3000/work/work-of:x")
    ).toBe("https://example.test/current.jpg");
  });

  it("returns null and logs safely when a cover getter throws", () => {
    const log = createSpyLogger();
    const sentinel = "cover-signed-secret-value";
    const image = addCoverImage("https://example.test/c.jpg");
    vi.spyOn(image, "getAttribute").mockImplementation(() => {
      throw new Error(`broken getter near ${sentinel}`);
    });

    expect(
      extractCoverUrl(document, "http://localhost:3000/work/work-of:x", log)
    ).toBeNull();
    expect(log.debug).toHaveBeenCalledWith(
      "cover extraction found no unambiguous cover",
      expect.objectContaining({ reason: "query-failed" })
    );
    expect(allLoggedText(log)).not.toContain(sentinel);
  });

  it("logs a safe reason for ambiguous candidates without values", () => {
    const log = createSpyLogger();
    addCoverImage("https://example.test/one.jpg");
    addCoverImage("https://example.test/two.jpg");

    expect(
      extractCoverUrl(document, "http://localhost:3000/work/work-of:x", log)
    ).toBeNull();
    expect(log.debug).toHaveBeenCalledWith(
      "cover extraction found no unambiguous cover",
      expect.objectContaining({ reason: "ambiguous-candidates" })
    );
    expect(allLoggedText(log)).not.toContain("one.jpg");
    expect(allLoggedText(log)).not.toContain("two.jpg");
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

  it("ignores series text when an ancestor is hidden", () => {
    document.body.innerHTML = `
      <section hidden>
        <div data-cy="material-description-series-x">
          <a href="/series">Hidden Series</a><span>Book 99</span>
        </div>
      </section>`;

    expect(extractAudiobookMetadata(document).series).toEqual({
      name: "Hidden Series",
      number: null,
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

  it("returns empty metadata when a malformed DOM getter throws", () => {
    document.body.innerHTML =
      '<div data-cy="material-header-content"><h1>Book</h1><a>Author</a></div>';
    const header = document.querySelector(
      '[data-cy="material-header-content"]'
    );
    if (header === null) {
      throw new Error("Expected metadata header fixture");
    }
    Object.defineProperty(header, "querySelector", {
      value: () => {
        throw new Error("malformed metadata DOM");
      },
    });

    expect(extractAudiobookMetadata(document)).toEqual({
      author: null,
      series: null,
      title: null,
    });
  });
});

describe("parseAudiobookResult", () => {
  const validResult = {
    author: "Frank Herbert",
    coverUrl: "https://example.test/cover.jpg",
    series: { name: "Dune", number: "3" },
    sourcePageUrl: "https://helsbib.dk/work/example",
    title: "Dune Messiah",
    url: streamUrl,
  };

  it("accepts a complete result", () => {
    expect(parseAudiobookResult(validResult)).toEqual(validResult);
  });

  it("accepts null metadata, a null series, and a null cover", () => {
    const data = {
      ...validResult,
      author: null,
      coverUrl: null,
      series: null,
      title: null,
    };
    expect(parseAudiobookResult(data)).toEqual(data);
  });

  it.each([
    null,
    "a string",
    { ...validResult, url: 42 },
    { ...validResult, title: ["array"] },
    { ...validResult, series: "Dune" },
    { ...validResult, series: { name: "Dune" } },
    { ...validResult, series: { name: 1, number: "3" } },
    { ...validResult, sourcePageUrl: null },
    { ...validResult, sourcePageUrl: 7 },
    { ...validResult, coverUrl: 7 },
    { ...validResult, coverUrl: undefined },
    { author: "a", filename: "a.ts", series: null, title: "t", url: streamUrl },
  ])("rejects malformed data: %j", (data) => {
    expect(parseAudiobookResult(data)).toBeNull();
  });

  it("returns only supported fields and no filename", () => {
    const parsed = parseAudiobookResult({
      ...validResult,
      extra: "ignored",
      filename: "legacy.ts",
    });

    expect(parsed).toEqual(validResult);
    expect(parsed).not.toHaveProperty("filename");
    expect(parsed).not.toHaveProperty("extra");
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
    coverUrl: null,
    series: null,
    sourcePageUrl: "https://helsbib.dk/work/example",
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
