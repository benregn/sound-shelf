import { afterEach, describe, expect, it, vi } from "vitest";

import {
  buildFilename,
  extractAudiobook,
  extractAudiobookMetadata,
  isValidAudiobookUrl,
  parseAudiobookResult,
  parseExtractionMessage,
} from "./audiobook";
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
        filename: "Audiobook.ts",
        identifier: uuid,
        metadata: { author: null, series: null, title: null },
        modalId,
        url: streamUrl,
        uuid,
      })
    );
    expect(events).toEqual(
      ["mousedown", "mouseup", "click"].map((type) => ({
        bubbles: true,
        cancelable: true,
        type,
        view: window,
      }))
    );
  });

  it("logs extracted metadata, UUID, and stream URL on success", async () => {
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
    ).resolves.toEqual({
      author: "Frank Herbert",
      filename: "Frank Herbert - Dune 3 - Dune Messiah.ts",
      series: { name: "Dune", number: "3" },
      title: "Dune Messiah",
      url: streamUrl,
    });
    expect(log.info).toHaveBeenCalledWith("player stream extracted", {
      filename: "Frank Herbert - Dune 3 - Dune Messiah.ts",
      identifier: uuid,
      metadata: {
        author: "Frank Herbert",
        series: { name: "Dune", number: "3" },
        title: "Dune Messiah",
      },
      modalId,
      url: streamUrl,
      uuid,
    });
    expect(log.warn).not.toHaveBeenCalled();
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
    ).resolves.toEqual({
      author: null,
      filename: "Audiobook.ts",
      series: null,
      title: null,
      url: streamUrl,
    });
    expect(log.error).toHaveBeenCalledWith(
      "metadata extraction failed",
      expect.objectContaining({
        error: metadataError,
        message: metadataError.message,
      })
    );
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

  it("logs stale modal id and visibility before timing out", async () => {
    vi.useFakeTimers();
    const log = createSpyLogger();
    const modal = document.createElement("div");
    modal.id = modalId;
    document.body.append(modal);
    addButton(document);
    const extraction = extractAudiobook(
      document,
      new AbortController().signal,
      10_000,
      new Set(),
      log
    );
    const rejection = expect(extraction).rejects.toMatchObject({
      code: "timeout",
    });

    expect(log.debug).toHaveBeenCalledWith("player modal candidate rejected", {
      id: modalId,
      identifier: uuid,
      reason: "stale",
      uuid,
      visible: true,
    });
    await vi.advanceTimersByTimeAsync(10_000);
    await rejection;
  });

  it("times out rather than reusing an uncorrelated pre-existing player", async () => {
    vi.useFakeTimers();
    const modal = document.createElement("div");
    modal.id = modalId;
    modal.style.display = "block";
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
    expect(vi.getTimerCount()).toBe(0);
  });

  it("waits past stale candidates for a delayed new modal", async () => {
    vi.useFakeTimers();
    const staleModal = document.createElement("div");
    staleModal.id = `modal-player-modal-${uuid.replace("123e", "223e")}`;
    staleModal.style.display = "block";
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

  it("prefers the new modal over a visible pre-existing player", async () => {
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
      url: `https://audio.api.streaming.pubhub.dk/v1/stream/hls/${uuid.replace("123e", "323e")}/playlist.m3u8`,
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

  it("times out rather than selecting among multiple pre-existing players", async () => {
    vi.useFakeTimers();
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
    expect(log.debug).toHaveBeenCalledWith("player modal candidate rejected", {
      id: modalId,
      identifier: uuid,
      reason: "hidden",
      uuid,
      visible: false,
    });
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
    expect(log.debug).toHaveBeenCalledWith("player modal candidate rejected", {
      id: modalId,
      identifier: uuid,
      reason: "hidden",
      uuid,
      visible: false,
    });
  });

  it("accepts a suffixed modal candidate before the real modal root appears", async () => {
    vi.useFakeTimers();
    addButton(document).addEventListener("click", () => {
      window.setTimeout(() => {
        const description = document.createElement("div");
        description.id = `${modalId}-description`;
        document.body.append(description);
      }, 25);
      window.setTimeout(() => {
        const modal = document.createElement("div");
        modal.id = modalId;
        document.body.append(modal);
      }, 50);
    });
    const extraction = extractAudiobook(document, new AbortController().signal);

    await vi.advanceTimersByTimeAsync(25);
    await expect(extraction).resolves.toMatchObject({ url: streamUrl });
    await vi.advanceTimersByTimeAsync(25);
  });

  it("accepts a real modal root and its suffixed description arriving together", async () => {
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

    expect(log.warn).toHaveBeenCalledWith("player modal candidate rejected", {
      id: "modal-player-modal-not-a-uuid",
      identifier: "not-a-uuid",
      reason: "invalid-uuid",
      uuid: null,
      visible: true,
    });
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
        error: getterError,
        message: getterError.message,
      })
    );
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
    expect(log.warn).toHaveBeenCalledWith("player activation timed out", {
      invalidCandidateIds: [],
      reason: "timeout",
      timeoutMs: 1000,
    });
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
    expect(log.warn).toHaveBeenCalledWith("player button not found", {
      buttonFound: false,
      reason: "missing-button",
    });
  });

  it("treats any pre-existing modal as stale until the ten-second timeout", async () => {
    vi.useFakeTimers();
    const staleModal = document.createElement("div");
    staleModal.id = modalId;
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

  it("accepts a UUID prefix followed by a modal child suffix", async () => {
    const log = createSpyLogger();
    addModalOnClick(addButton(document), `${modalId}-description`);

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
      candidateCount: 1,
      id: `${modalId}-description`,
      identifier: uuid,
      uuid,
      visible: true,
    });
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
        for (const id of [modalId, `modal-player-modal-${otherUuid}`]) {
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
    expect(log.warn).toHaveBeenCalledWith("player modal candidates rejected", {
      candidateCount: 2,
      identifiers: [uuid, uuid.replace("123e", "223e")],
      ids: [modalId, `modal-player-modal-${uuid.replace("123e", "223e")}`],
      reason: "ambiguous",
    });
    expect(log.warn).toHaveBeenCalledWith("player modal candidate rejected", {
      id: modalId,
      identifier: uuid,
      reason: "ambiguous",
      uuid,
      visible: true,
    });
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
    expect(log.warn).toHaveBeenCalledWith("extraction aborted", {
      reason: "already-aborted",
    });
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
    expect(log.warn).toHaveBeenCalledWith("extraction aborted", {
      reason: "signal-aborted",
    });
    expect(vi.getTimerCount()).toBe(0);
    expect(disconnect).toHaveBeenCalledOnce();
    expect(removeAbortListener).toHaveBeenCalledWith(
      "abort",
      expect.any(Function)
    );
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
