import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";

import { normalizePlayerModalUrl } from "../lib/audiobook";
import type { extractAudiobook, SerializedValue } from "../lib/audiobook";
import { createLogger } from "../lib/log";
import type { Logger } from "../lib/log";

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
  send: (message: SerializedValue) => void;
}

const createSpyLogger = () => ({
  debug: vi.fn<Logger["debug"]>(),
  error: vi.fn<Logger["error"]>(),
  info: vi.fn<Logger["info"]>(),
  warn: vi.fn<Logger["warn"]>(),
});

const createFakePort = (): FakePort => {
  const onDisconnect = new FakeEvent<null>();
  const onMessage = new FakeEvent<SerializedValue>();
  const postedMessages: SerializedValue[] = [];
  return {
    disconnect: () => {
      onDisconnect.emit(null);
    },
    name: "audiobook-extractor",
    onDisconnect,
    onMessage,
    postMessage: (message) => {
      postedMessages.push(message);
    },
    postedMessages,
    send: (message) => {
      onMessage.emit(message);
    },
  };
};
interface FakeRuntime {
  readonly onConnect: FakeEvent<FakePort>;
}

let runtime: FakeRuntime;
let contentMounted = false;
let contentLogger: ReturnType<typeof createSpyLogger>;
let effectiveContentLogger: Logger;
let contentExtractor: typeof extractAudiobook | undefined;

const addPlayerButton = (): HTMLButtonElement => {
  if (document.querySelector('[data-cy="material-header-content"]') === null) {
    const header = document.createElement("div");
    header.dataset.cy = "material-header-content";
    document.body.prepend(header);
  }
  const button = document.createElement("button");
  button.dataset.cy = "material-header-buttons-online-internal-player";
  document.body.append(button);
  return button;
};

const addLivePlayerModalDescription = (uuid: string): void => {
  const modal = document.createElement("div");
  modal.className = "modal modal-show modal--center";
  for (const _ of [0, 1]) {
    const description = document.createElement("div");
    description.className = "modal__screen-reader-description";
    description.id = `modal-player-modal-${uuid}-description`;
    description.textContent = "Afspiller modal";
    modal.append(description);
  }
  document.body.append(modal);
};

const createResult = (uuid: string) => ({
  author: null,
  coverUrl: null,
  series: null,
  sourcePageUrl: normalizePlayerModalUrl(window.location.href),
  title: null,
  url: `https://audio.api.streaming.pubhub.dk/v1/stream/hls/${uuid}/playlist.m3u8`,
});

type TestContentContext = AbortController;

interface ContentScriptEntry {
  main: (context: TestContentContext) => void;
}

let contentContext: TestContentContext | undefined;

const connect = async (port: FakePort): Promise<void> => {
  const content = await import("./content");
  if (!contentMounted) {
    contentContext = new AbortController();
    const dependencies =
      contentExtractor === undefined
        ? { logger: effectiveContentLogger }
        : {
            extractAudiobook: contentExtractor,
            logger: effectiveContentLogger,
          };
    content.initializeContentScript(contentContext, dependencies);
    contentMounted = true;
  }
  runtime.onConnect.emit(port);
};

beforeEach(() => {
  vi.resetModules();
  runtime = { onConnect: new FakeEvent<FakePort>() };
  contentMounted = false;
  contentLogger = createSpyLogger();
  effectiveContentLogger = contentLogger;
  contentExtractor = undefined;
  vi.stubGlobal("browser", { runtime });
  vi.stubGlobal(
    "defineContentScript",
    (definition: ContentScriptEntry) => definition
  );
});

afterEach(() => {
  vi.useRealTimers();
  contentContext?.abort();
  // SAFETY: initializeContentScript installs this extension-owned window property.
  Reflect.deleteProperty(window, "__bibGrabberActivationQuarantine");
  vi.restoreAllMocks();
  vi.unstubAllGlobals();
  document.body.replaceChildren();
  history.replaceState({}, "", "/");
});

describe("content script connection lifetime", () => {
  it("does not extract when the page loads or when a port connects without a request", async () => {
    let eventCount = 0;
    addPlayerButton().addEventListener("mousedown", () => {
      eventCount += 1;
    });
    const port = createFakePort();

    await connect(port);

    expect(eventCount).toBe(0);
    expect(port.postedMessages).toEqual([]);
    expect(port.onMessage.listenerCount).toBe(1);
  });

  it("logs only safe facts and no URLs, metadata, or payload details", async () => {
    history.replaceState({}, "", "/material/book?session=diagnostic-value");
    document.body.innerHTML = `
      <div data-cy="material-header-content">
        <h1>Logged title</h1><a href="/author">Logged author</a>
      </div>`;
    const button = addPlayerButton();
    let clickCount = 0;
    button.addEventListener("click", () => {
      clickCount += 1;
      const modal = document.createElement("div");
      modal.id = "modal-player-modal-123e4567-e89b-12d3-a456-426614174000";
      document.body.append(modal);
    });
    const port = createFakePort();
    await connect(port);

    port.send(null);
    port.send({ type: "other" });
    expect(clickCount).toBe(0);

    port.send({ type: "extract" });
    await vi.waitFor(() => {
      expect(port.postedMessages).toHaveLength(1);
    });
    expect(clickCount).toBe(1);
    expect(port.postedMessages[0]).toMatchObject({ type: "result" });
    expect(contentLogger.warn).toHaveBeenCalledWith(
      "ignored extraction request",
      { reason: "malformed-request" }
    );
    expect(contentLogger.debug).toHaveBeenCalledWith(
      "extraction request received"
    );
    expect(contentLogger.info).toHaveBeenCalledWith("extraction started", {
      buttonFound: true,
    });
    const resultSentContext = contentLogger.info.mock.calls.find(
      ([message]) => message === "extraction result sent"
    )?.[1];
    expect(resultSentContext?.elapsedMs).toBeTypeOf("number");
    const loggedText = JSON.stringify([
      contentLogger.debug.mock.calls,
      contentLogger.error.mock.calls,
      contentLogger.info.mock.calls,
      contentLogger.warn.mock.calls,
    ]);
    for (const sensitive of [
      "diagnostic-value",
      "Logged title",
      "Logged author",
      "playlist.m3u8",
    ]) {
      expect(loggedText).not.toContain(sensitive);
    }
    expect(port.onMessage.listenerCount).toBe(0);
  });

  it("aborts and releases listeners and timers when the port disconnects", async () => {
    vi.useFakeTimers();
    const removeWindowListener = vi.spyOn(window, "removeEventListener");
    const port = createFakePort();
    addPlayerButton();
    await connect(port);
    port.send({ type: "extract" });

    expect(vi.getTimerCount()).toBeGreaterThan(0);
    port.disconnect();
    expect(vi.getTimerCount()).toBe(0);
    expect(port.onMessage.listenerCount).toBe(0);
    expect(port.onDisconnect.listenerCount).toBe(0);
    for (const type of ["beforeunload", "pagehide", "popstate", "hashchange"]) {
      expect(removeWindowListener).toHaveBeenCalledWith(
        type,
        expect.any(Function)
      );
    }

    await vi.advanceTimersByTimeAsync(10_000);
    expect(port.postedMessages).toEqual([]);
    expect(contentLogger.warn).toHaveBeenCalledWith(
      "extraction aborted",
      expect.objectContaining({ reason: "disconnect" })
    );
  });

  it("disconnect cleanup survives a throwing logger sink", async () => {
    vi.useFakeTimers();
    effectiveContentLogger = createLogger({
      debug: () => {},
      error: () => {},
      info: () => {},
      warn: () => {
        throw new Error("sink failed");
      },
    });
    addPlayerButton();
    const port = createFakePort();
    await connect(port);
    port.send({ type: "extract" });

    let disconnectThrew = false;
    try {
      port.disconnect();
    } catch {
      disconnectThrew = true;
    }
    effectiveContentLogger = contentLogger;

    expect(disconnectThrew).toBe(false);
    expect(vi.getTimerCount()).toBe(0);
    expect(port.postedMessages).toEqual([]);
  });

  it("removes an idle port when WXT invalidates the content script", async () => {
    let clickCount = 0;
    addPlayerButton().addEventListener("click", () => {
      clickCount += 1;
    });
    const port = createFakePort();
    await connect(port);
    expect(port.onMessage.listenerCount).toBe(1);

    contentContext?.abort();
    port.send({ type: "extract" });

    expect(clickCount).toBe(0);
    expect(port.postedMessages).toEqual([]);
    expect(port.onMessage.listenerCount).toBe(0);
    expect(port.onDisconnect.listenerCount).toBe(0);
    expect(runtime.onConnect.listenerCount).toBe(0);
  });

  it("does not attach a handler when the content-script context is already aborted", async () => {
    let clickCount = 0;
    addPlayerButton().addEventListener("click", () => {
      clickCount += 1;
    });
    const content = await import("./content");
    contentContext = new AbortController();
    contentContext.abort();
    content.initializeContentScript(contentContext);
    const port = createFakePort();
    runtime.onConnect.emit(port);
    port.send({ type: "extract" });

    expect(clickCount).toBe(0);
    expect(port.postedMessages).toEqual([]);
    expect(port.onMessage.listenerCount).toBe(0);
    expect(runtime.onConnect.listenerCount).toBe(0);
  });

  it("aborts active extraction when WXT invalidates the content script", async () => {
    vi.useFakeTimers();
    const port = createFakePort();
    addPlayerButton();
    await connect(port);
    port.send({ type: "extract" });
    expect(vi.getTimerCount()).toBeGreaterThan(0);

    contentContext?.abort();

    expect(vi.getTimerCount()).toBe(0);
    expect(port.onMessage.listenerCount).toBe(0);
    expect(port.onDisconnect.listenerCount).toBe(0);
    expect(runtime.onConnect.listenerCount).toBe(0);
    await vi.advanceTimersByTimeAsync(10_000);
    expect(port.postedMessages).toEqual([]);
    expect(contentLogger.warn).toHaveBeenCalledWith(
      "extraction aborted",
      expect.objectContaining({ reason: "invalidation" })
    );
  });

  it("keeps quarantine across content-script invalidation", async () => {
    vi.useFakeTimers();
    let clickCount = 0;
    addPlayerButton().addEventListener("click", () => {
      clickCount += 1;
      window.setTimeout(() => {
        const modal = document.createElement("div");
        modal.id = "modal-player-modal-123e4567-e89b-12d3-a456-426614174000";
        document.body.append(modal);
      }, 100);
    });
    const firstPort = createFakePort();
    await connect(firstPort);
    firstPort.send({ type: "extract" });
    contentContext?.abort();

    contentMounted = false;
    const reopenedPort = createFakePort();
    await connect(reopenedPort);
    reopenedPort.send({ type: "extract" });
    await vi.advanceTimersByTimeAsync(100);

    expect(clickCount).toBe(1);
    expect(reopenedPort.postedMessages).toEqual([
      {
        code: "page-access",
        message:
          "A cancelled player activation may still change this page. Reload the page, then try again.",
        type: "error",
      },
    ]);
    expect(reopenedPort.postedMessages).not.toContainEqual(
      expect.objectContaining({ type: "result" })
    );

    const recoveredPort = createFakePort();
    await connect(recoveredPort);
    recoveredPort.send({ type: "extract" });
    expect(clickCount).toBe(1);
    expect(recoveredPort.postedMessages).toEqual([
      expect.objectContaining({ code: "page-access", type: "error" }),
    ]);
  });

  it("does not quarantine a cancelled no-click read of an already-open player", async () => {
    vi.useFakeTimers();
    const modal = document.createElement("div");
    modal.id = "modal-player-modal-123e4567-e89b-12d3-a456-426614174000";
    document.body.append(modal);
    const button = addPlayerButton();
    const click = vi.fn<() => void>(() => {});
    button.addEventListener("click", click);
    const firstPort = createFakePort();
    await connect(firstPort);
    firstPort.send({ type: "extract" });
    firstPort.disconnect();
    await vi.advanceTimersByTimeAsync(0);

    const retryPort = createFakePort();
    await connect(retryPort);
    retryPort.send({ type: "extract" });
    await vi.advanceTimersByTimeAsync(0);

    expect(click).not.toHaveBeenCalled();
    expect(retryPort.postedMessages).toEqual([
      expect.objectContaining({ type: "result" }),
    ]);
    expect(retryPort.postedMessages).not.toContainEqual(
      expect.objectContaining({ code: "page-access", type: "error" })
    );
  });

  it("keeps quarantine latched after a dispatched activation fails", async () => {
    vi.useFakeTimers();
    let clickCount = 0;
    addPlayerButton().addEventListener("click", () => {
      clickCount += 1;
    });
    const firstPort = createFakePort();
    await connect(firstPort);
    firstPort.send({ type: "extract" });
    await vi.advanceTimersByTimeAsync(10_000);
    expect(firstPort.postedMessages).toEqual([
      expect.objectContaining({ code: "timeout", type: "error" }),
    ]);

    const descriptionOnlyRetry = createFakePort();
    await connect(descriptionOnlyRetry);
    descriptionOnlyRetry.send({ type: "extract" });
    expect(clickCount).toBe(1);
    expect(descriptionOnlyRetry.postedMessages).toEqual([
      expect.objectContaining({ code: "page-access", type: "error" }),
    ]);

    contentContext?.abort();
    Reflect.deleteProperty(window, "__bibGrabberActivationQuarantine");
    contentMounted = false;
    document.body.replaceChildren();
    addPlayerButton().addEventListener("click", () => {
      clickCount += 1;
      const root = document.createElement("div");
      root.id = "modal-player-modal-223e4567-e89b-12d3-a456-426614174000";
      document.body.append(root);
    });
    const afterReloadPort = createFakePort();
    await connect(afterReloadPort);
    afterReloadPort.send({ type: "extract" });
    await vi.waitFor(() => {
      expect(afterReloadPort.postedMessages).toHaveLength(1);
    });
    expect(clickCount).toBe(2);
    expect(afterReloadPort.postedMessages).toEqual([
      expect.objectContaining({ type: "result" }),
    ]);
  });

  it("does not lift the reload latch based on late visible candidates", async () => {
    vi.useFakeTimers();
    let clickCount = 0;
    addPlayerButton().addEventListener("click", () => {
      clickCount += 1;
      window.setTimeout(() => {
        addLivePlayerModalDescription("123e4567-e89b-12d3-a456-426614174000");
      }, 100);
    });
    const firstPort = createFakePort();
    await connect(firstPort);
    firstPort.send({ type: "extract" });
    firstPort.disconnect();
    await vi.advanceTimersByTimeAsync(100);

    const retryPort = createFakePort();
    await connect(retryPort);
    retryPort.send({ type: "extract" });
    expect(clickCount).toBe(1);
    expect(retryPort.postedMessages).toEqual([
      expect.objectContaining({ code: "page-access", type: "error" }),
    ]);
    expect(contentLogger.info).not.toHaveBeenCalledWith(
      "activation quarantine lifted",
      expect.anything()
    );
  });

  it("never expires quarantine without observing a late player modal", async () => {
    vi.useFakeTimers();
    let clickCount = 0;
    addPlayerButton().addEventListener("click", () => {
      clickCount += 1;
    });
    const firstPort = createFakePort();
    await connect(firstPort);
    firstPort.send({ type: "extract" });
    firstPort.disconnect();

    await vi.advanceTimersByTimeAsync(20_000);
    const retryPort = createFakePort();
    await connect(retryPort);
    retryPort.send({ type: "extract" });

    expect(clickCount).toBe(1);
    expect(retryPort.postedMessages).toEqual([
      {
        code: "page-access",
        message:
          "A cancelled player activation may still change this page. Reload the page, then try again.",
        type: "error",
      },
    ]);
  });

  it("quarantines after a deadline activation error until its late modal is observed", async () => {
    vi.useFakeTimers();
    let clickCount = 0;
    addPlayerButton().addEventListener("click", () => {
      clickCount += 1;
      const modal = document.createElement("div");
      modal.id = "modal-player-modal-not-a-uuid";
      document.body.append(modal);
    });
    const firstPort = createFakePort();
    await connect(firstPort);
    firstPort.send({ type: "extract" });
    await vi.advanceTimersByTimeAsync(10_000);
    expect(firstPort.postedMessages).toHaveLength(1);

    const retryPort = createFakePort();
    await connect(retryPort);
    retryPort.send({ type: "extract" });

    expect(clickCount).toBe(1);
    expect(firstPort.postedMessages[0]).toMatchObject({
      code: "invalid-identifier",
      type: "error",
    });
    expect(contentLogger.warn).toHaveBeenCalledWith(
      "extraction failed",
      expect.objectContaining({ buttonFound: true, code: "invalid-identifier" })
    );
    expect(retryPort.postedMessages).toEqual([
      {
        code: "page-access",
        message:
          "A cancelled player activation may still change this page. Reload the page, then try again.",
        type: "error",
      },
    ]);
  });

  it("quarantines late site work after disconnect and popup reopen", async () => {
    vi.useFakeTimers();
    let clickCount = 0;
    addPlayerButton().addEventListener("click", () => {
      clickCount += 1;
      const id =
        clickCount === 1
          ? "modal-player-modal-123e4567-e89b-12d3-a456-426614174000"
          : "modal-player-modal-223e4567-e89b-12d3-a456-426614174000";
      window.setTimeout(
        () => {
          const modal = document.createElement("div");
          modal.id = id;
          document.body.append(modal);
        },
        clickCount === 1 ? 100 : 250
      );
    });
    const firstPort = createFakePort();
    await connect(firstPort);
    firstPort.send({ type: "extract" });
    firstPort.disconnect();

    const reopenedPort = createFakePort();
    await connect(reopenedPort);
    reopenedPort.send({ type: "extract" });
    await vi.advanceTimersByTimeAsync(100);

    expect(clickCount).toBe(1);
    expect(reopenedPort.postedMessages).toEqual([
      {
        code: "page-access",
        message:
          "A cancelled player activation may still change this page. Reload the page, then try again.",
        type: "error",
      },
    ]);
    expect(reopenedPort.postedMessages).not.toContainEqual(
      expect.objectContaining({ type: "result" })
    );
  });

  it("keeps the reload latch after late work appears and refuses all retries", async () => {
    vi.useFakeTimers();
    let clickCount = 0;
    addPlayerButton().addEventListener("click", () => {
      clickCount += 1;
      window.setTimeout(() => {
        const lateModal = document.createElement("div");
        lateModal.id =
          "modal-player-modal-123e4567-e89b-12d3-a456-426614174000";
        document.body.append(lateModal);
      }, 100);
    });
    const firstPort = createFakePort();
    await connect(firstPort);
    firstPort.send({ type: "extract" });
    firstPort.disconnect();
    await vi.advanceTimersByTimeAsync(100);

    const retryPort = createFakePort();
    await connect(retryPort);
    retryPort.send({ type: "extract" });

    expect(clickCount).toBe(1);
    expect(retryPort.postedMessages).toEqual([
      expect.objectContaining({ code: "page-access", type: "error" }),
    ]);
    expect(contentLogger.info).not.toHaveBeenCalledWith(
      "activation quarantine lifted",
      expect.anything()
    );
  });

  it("keeps quarantine after replacement rejection so a third port cannot claim late work", async () => {
    vi.useFakeTimers();
    let clickCount = 0;
    addPlayerButton().addEventListener("click", () => {
      clickCount += 1;
      if (clickCount === 1) {
        window.setTimeout(() => {
          const modal = document.createElement("div");
          modal.id = "modal-player-modal-123e4567-e89b-12d3-a456-426614174000";
          document.body.append(modal);
        }, 100);
      }
    });
    const firstPort = createFakePort();
    const replacementPort = createFakePort();
    const thirdPort = createFakePort();
    await connect(firstPort);
    firstPort.send({ type: "extract" });
    await connect(replacementPort);
    replacementPort.send({ type: "extract" });
    await connect(thirdPort);
    thirdPort.send({ type: "extract" });
    await vi.advanceTimersByTimeAsync(100);

    expect(clickCount).toBe(1);
    expect(contentLogger.warn).toHaveBeenCalledWith(
      "extraction aborted",
      expect.objectContaining({ reason: "replacement" })
    );
    expect(replacementPort.postedMessages).toEqual([
      expect.objectContaining({ code: "page-access", type: "error" }),
    ]);
    expect(thirdPort.postedMessages).toEqual([
      {
        code: "page-access",
        message:
          "A cancelled player activation may still change this page. Reload the page, then try again.",
        type: "error",
      },
    ]);
    expect(thirdPort.postedMessages).not.toContainEqual(
      expect.objectContaining({ type: "result" })
    );
  });

  it("fails closed on replacement while the first activation can still create a modal", async () => {
    vi.useFakeTimers();
    let clickCount = 0;
    addPlayerButton().addEventListener("click", () => {
      clickCount += 1;
      if (clickCount === 1) {
        window.setTimeout(() => {
          const staleModal = document.createElement("div");
          staleModal.id =
            "modal-player-modal-123e4567-e89b-12d3-a456-426614174000";
          staleModal.hidden = true;
          document.body.append(staleModal);
        }, 40);
        window.setTimeout(() => {
          const lateModal = document.createElement("div");
          lateModal.id =
            "modal-player-modal-223e4567-e89b-12d3-a456-426614174000";
          document.body.append(lateModal);
        }, 100);
      }
    });
    const firstPort = createFakePort();
    const secondPort = createFakePort();
    await connect(firstPort);
    firstPort.send({ type: "extract" });
    await vi.advanceTimersByTimeAsync(50);
    expect(
      document.querySelectorAll('[id^="modal-player-modal-"]')
    ).toHaveLength(1);

    await connect(secondPort);
    secondPort.send({ type: "extract" });
    await vi.advanceTimersByTimeAsync(50);

    expect(clickCount).toBe(1);
    expect(firstPort.postedMessages).toEqual([]);
    expect(secondPort.postedMessages).toEqual([
      {
        code: "page-access",
        message:
          "A cancelled player activation may still change this page. Reload the page, then try again.",
        type: "error",
      },
    ]);
    expect(secondPort.postedMessages).not.toContainEqual(
      expect.objectContaining({ type: "result" })
    );
  });

  it("allows identical React replacements of the player and material header", async () => {
    const uuid = "2d084d9b-6665-432c-bce8-06dc65688d44";
    const header = document.createElement("div");
    header.dataset.cy = "material-header-content";
    header.innerHTML = "<h1>Book</h1><a>Author</a>";
    document.body.append(header);
    const button = addPlayerButton();
    button.addEventListener("click", () => {
      const replacementHeader = document.createElement("div");
      replacementHeader.dataset.cy = "material-header-content";
      replacementHeader.innerHTML = header.innerHTML;
      header.replaceWith(replacementHeader);
      const replacementButton = document.createElement("button");
      replacementButton.dataset.cy =
        "material-header-buttons-online-internal-player";
      button.replaceWith(replacementButton);
      addLivePlayerModalDescription(uuid);
    });
    const port = createFakePort();
    await connect(port);
    port.send({ type: "extract" });
    await vi.waitFor(() => {
      expect(port.postedMessages).toHaveLength(1);
    });

    expect(port.postedMessages).toEqual([
      expect.objectContaining({
        data: {
          ...createResult(uuid),
          author: "Author",
          title: "Book",
        },
        type: "result",
      }),
    ]);
  });

  it("accepts the live duplicate-description candidate and modal URL update", async () => {
    const uuid = "2d084d9b-6665-432c-bce8-06dc65688d44";
    history.replaceState(
      {},
      "",
      "/material/book?type=lydbog&check_logged_in=1"
    );
    contentExtractor = async () => {
      await Promise.resolve();
      history.pushState(
        {},
        "",
        `${location.pathname}${location.search}&modal=player-modal-${uuid}`
      );
      addLivePlayerModalDescription(uuid);
      return createResult(uuid);
    };
    addPlayerButton();
    const port = createFakePort();
    await connect(port);
    port.send({ type: "extract" });
    await vi.waitFor(() => {
      expect(port.postedMessages).toHaveLength(1);
    });

    expect(
      document.querySelectorAll(`[id="modal-player-modal-${uuid}-description"]`)
    ).toHaveLength(2);
    expect(port.postedMessages).toEqual([
      expect.objectContaining({ data: createResult(uuid), type: "result" }),
    ]);
  });

  it("still rejects a URL change to an unrelated query parameter", async () => {
    history.replaceState({}, "", "/material/book?other=before");
    const uuid = "2d084d9b-6665-432c-bce8-06dc65688d44";
    contentExtractor = async () => {
      await Promise.resolve();
      history.pushState({}, "", "/material/book?other=after");
      addLivePlayerModalDescription(uuid);
      return createResult(uuid);
    };
    addPlayerButton();
    const port = createFakePort();
    await connect(port);
    port.send({ type: "extract" });
    await vi.waitFor(() => {
      expect(port.postedMessages).toHaveLength(1);
    });

    expect(port.postedMessages).toEqual([
      expect.objectContaining({ code: "page-access", type: "error" }),
    ]);
  });

  it("still rejects a hash change while allowing only the modal parameter", async () => {
    history.replaceState({}, "", "/material/book?other=unchanged");
    const uuid = "2d084d9b-6665-432c-bce8-06dc65688d44";
    contentExtractor = async () => {
      await Promise.resolve();
      history.pushState({}, "", "/material/book?other=unchanged#chapter");
      addLivePlayerModalDescription(uuid);
      return createResult(uuid);
    };
    addPlayerButton();
    const port = createFakePort();
    await connect(port);
    port.send({ type: "extract" });
    await vi.waitFor(() => {
      expect(port.postedMessages).toHaveLength(1);
    });

    expect(port.postedMessages).toEqual([
      expect.objectContaining({ code: "page-access", type: "error" }),
    ]);
  });

  it("rejects a result if the visible root UUID changes before port delivery", async () => {
    contentExtractor = async () => {
      await Promise.resolve();
      return {
        author: null,
        coverUrl: null,
        series: null,
        sourcePageUrl: normalizePlayerModalUrl(window.location.href),
        title: null,
        url: "https://audio.api.streaming.pubhub.dk/v1/stream/hls/123e4567-e89b-12d3-a456-426614174000/playlist.m3u8",
      };
    };
    const button = addPlayerButton();
    const root = document.createElement("div");
    root.id = "modal-player-modal-223e4567-e89b-12d3-a456-426614174000";
    document.body.append(root);
    const port = createFakePort();
    await connect(port);
    port.send({ type: "extract" });
    await vi.waitFor(() => {
      expect(port.postedMessages).toHaveLength(1);
    });

    expect(button.isConnected).toBe(true);
    expect(port.postedMessages).toEqual([
      expect.objectContaining({ code: "page-access", type: "error" }),
    ]);
    expect(port.postedMessages).not.toContainEqual(
      expect.objectContaining({ type: "result" })
    );
  });

  it("rejects a result whose source page no longer matches the current page", async () => {
    const uuid = "2d084d9b-6665-432c-bce8-06dc65688d44";
    contentExtractor = async () => {
      await Promise.resolve();
      const modalUrl = new URL(window.location.href);
      modalUrl.searchParams.set("modal", `player-modal-${uuid}`);
      history.pushState({}, "", modalUrl.toString());
      addLivePlayerModalDescription(uuid);
      return {
        ...createResult(uuid),
        sourcePageUrl: "http://localhost:3000/other-material",
      };
    };
    addPlayerButton();
    const port = createFakePort();
    await connect(port);
    port.send({ type: "extract" });
    await vi.waitFor(() => {
      expect(port.postedMessages).toHaveLength(1);
    });

    expect(port.postedMessages).toEqual([
      expect.objectContaining({ code: "page-access", type: "error" }),
    ]);
    expect(port.postedMessages).not.toContainEqual(
      expect.objectContaining({ type: "result" })
    );
  });

  it("rejects a result if the material changes without a URL change", async () => {
    document.body.innerHTML = `
      <div data-cy="material-header-content">
        <h1>Book One</h1><a href="/author">Author One</a>
      </div>`;
    addPlayerButton().addEventListener("click", () => {
      const title = document.querySelector("h1");
      if (title) {
        title.textContent = "Book Two";
      }
      const modal = document.createElement("div");
      modal.id = "modal-player-modal-123e4567-e89b-12d3-a456-426614174000";
      document.body.append(modal);
    });
    const port = createFakePort();
    await connect(port);
    port.send({ type: "extract" });
    await vi.waitFor(() => {
      expect(port.postedMessages).toHaveLength(1);
    });

    expect(port.postedMessages).toEqual([
      expect.objectContaining({ code: "page-access", type: "error" }),
    ]);
  });

  it("allows button replacement when the material fingerprint is unchanged", async () => {
    vi.useFakeTimers();
    const originalButton = addPlayerButton();
    originalButton.addEventListener("click", () => {
      window.setTimeout(() => {
        const modal = document.createElement("div");
        modal.id = "modal-player-modal-123e4567-e89b-12d3-a456-426614174000";
        document.body.append(modal);
      }, 100);
    });
    const port = createFakePort();
    await connect(port);
    port.send({ type: "extract" });

    originalButton.remove();
    addPlayerButton();
    await vi.advanceTimersByTimeAsync(100);

    expect(port.postedMessages).toEqual([
      expect.objectContaining({ type: "result" }),
    ]);
  });

  it("detects player and material replacement from a null starting fingerprint", async () => {
    vi.useFakeTimers();
    const originalButton = addPlayerButton();
    originalButton.addEventListener("click", () => {
      window.setTimeout(() => {
        const modal = document.createElement("div");
        modal.id = "modal-player-modal-123e4567-e89b-12d3-a456-426614174000";
        document.body.append(modal);
      }, 100);
    });
    const port = createFakePort();
    await connect(port);
    port.send({ type: "extract" });

    originalButton.remove();
    document.body.insertAdjacentHTML(
      "afterbegin",
      `<div data-cy="material-header-content">
        <h1>Book Two</h1><a href="/author">Author Two</a>
      </div>`
    );
    addPlayerButton();
    await vi.advanceTimersByTimeAsync(100);

    expect(port.postedMessages).toEqual([
      expect.objectContaining({ code: "page-access", type: "error" }),
    ]);
    expect(port.postedMessages).not.toContainEqual(
      expect.objectContaining({ type: "result" })
    );
    expect(vi.getTimerCount()).toBe(0);
  });

  it("logs unexpected extraction exceptions with a safe thrown kind", async () => {
    contentExtractor = async () => {
      await Promise.resolve();
      throw new Error("extractor failed with diagnostic details");
    };
    addPlayerButton();
    const port = createFakePort();
    await connect(port);
    port.send({ type: "extract" });
    await vi.waitFor(() => {
      expect(port.postedMessages).toHaveLength(1);
    });

    expect(contentLogger.error).toHaveBeenCalledWith(
      "unexpected extraction exception",
      expect.objectContaining({
        buttonFound: true,
        stage: "content-extraction",
        thrownKind: "error-object",
      })
    );
    expect(contentLogger.warn).toHaveBeenCalledWith(
      "extraction failed",
      expect.objectContaining({ code: "page-access" })
    );
    expect(JSON.stringify(contentLogger.error.mock.calls)).not.toContain(
      "extractor failed with diagnostic details"
    );
  });

  it("detects same-URL material replacement even when title and author are absent", async () => {
    vi.useFakeTimers();
    document.body.innerHTML = `
      <div data-cy="material-header-content">Unidentified item one</div>`;
    addPlayerButton();
    const port = createFakePort();
    await connect(port);
    port.send({ type: "extract" });

    const header = document.querySelector(
      '[data-cy="material-header-content"]'
    );
    if (header) {
      header.textContent = "Unidentified item two";
    }
    await vi.advanceTimersByTimeAsync(50);

    expect(port.postedMessages).toEqual([
      expect.objectContaining({ code: "page-access", type: "error" }),
    ]);
    expect(vi.getTimerCount()).toBe(0);
  });

  it("cancels pending extraction when the material changes without a URL change", async () => {
    vi.useFakeTimers();
    document.body.innerHTML = `
      <div data-cy="material-header-content">
        <h1>Book One</h1><a href="/author">Author One</a>
      </div>`;
    addPlayerButton();
    const port = createFakePort();
    await connect(port);
    port.send({ type: "extract" });

    const title = document.querySelector("h1");
    if (title) {
      title.textContent = "Book Two";
    }
    await vi.advanceTimersByTimeAsync(50);

    expect(port.postedMessages).toEqual([
      expect.objectContaining({ code: "page-access", type: "error" }),
    ]);
    expect(contentLogger.warn).toHaveBeenCalledWith(
      "extraction aborted",
      expect.objectContaining({ reason: "material-change" })
    );
    expect(vi.getTimerCount()).toBe(0);
  });

  it("aborts on pagehide even before the URL changes", async () => {
    const port = createFakePort();
    addPlayerButton();
    await connect(port);
    port.send({ type: "extract" });
    window.dispatchEvent(new Event("pagehide"));

    await vi.waitFor(() => {
      expect(port.postedMessages).toHaveLength(1);
    });
    expect(port.postedMessages[0]).toMatchObject({
      code: "page-access",
      type: "error",
    });
    expect(contentLogger.warn).toHaveBeenCalledWith(
      "extraction aborted",
      expect.objectContaining({ reason: "navigation" })
    );
  });

  it("aborts when the page URL changes during extraction", async () => {
    vi.useFakeTimers();
    const port = createFakePort();
    addPlayerButton();
    await connect(port);
    port.send({ type: "extract" });

    history.pushState({}, "", "/another-material");
    await vi.advanceTimersByTimeAsync(100);
    expect(port.postedMessages).toEqual([
      expect.objectContaining({ code: "page-access", type: "error" }),
    ]);
    expect(vi.getTimerCount()).toBe(0);
  });
});
