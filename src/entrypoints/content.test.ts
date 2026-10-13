import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";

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
  const button = document.createElement("button");
  button.dataset.cy = "material-header-buttons-online-internal-player";
  document.body.append(button);
  return button;
};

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
  const quarantineState = (
    window as Window & {
      __bibGrabberActivationQuarantine?: {
        modalObserver?: MutationObserver;
      };
    }
  ).__bibGrabberActivationQuarantine;
  quarantineState?.modalObserver?.disconnect();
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

  it("logs full page URLs and extraction message payloads", async () => {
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
      { payload: null, tabUrl: window.location.href }
    );
    expect(contentLogger.debug).toHaveBeenCalledWith(
      "extraction request received",
      { payload: { type: "extract" }, tabUrl: window.location.href }
    );
    expect(contentLogger.info).toHaveBeenCalledWith("extraction started", {
      materialIdentity:
        '{"author":"Logged author","hasPlayerButton":true,"headerText":"Logged titleLogged author","series":null,"title":"Logged title"}',
      metadata: {
        author: "Logged author",
        series: null,
        title: "Logged title",
      },
      payload: { type: "extract" },
      tabUrl: "http://localhost:3000/material/book?session=diagnostic-value",
    });
    expect(contentLogger.info).toHaveBeenCalledWith("extraction result sent", {
      payload: {
        data: {
          author: "Logged author",
          filename: "Logged author - Logged title.ts",
          series: null,
          title: "Logged title",
          url: "https://audio.api.streaming.pubhub.dk/v1/stream/hls/123e4567-e89b-12d3-a456-426614174000/playlist.m3u8",
        },
        type: "result",
      },
      tabUrl: "http://localhost:3000/material/book?session=diagnostic-value",
    });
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
    await vi.advanceTimersByTimeAsync(100);
    expect(clickCount).toBe(2);
    expect(recoveredPort.postedMessages).toEqual([
      expect.objectContaining({ type: "result" }),
    ]);
  });

  it("keeps quarantine through a hidden precursor until a visible valid modal arrives", async () => {
    vi.useFakeTimers();
    let clickCount = 0;
    addPlayerButton().addEventListener("click", () => {
      clickCount += 1;
      if (clickCount === 1) {
        window.setTimeout(() => {
          const precursor = document.createElement("div");
          precursor.id =
            "modal-player-modal-323e4567-e89b-12d3-a456-426614174000";
          const hiddenAncestor = document.createElement("section");
          hiddenAncestor.hidden = true;
          hiddenAncestor.append(precursor);
          document.body.append(hiddenAncestor);
        }, 40);
        window.setTimeout(() => {
          const malformedModal = document.createElement("div");
          malformedModal.id = "modal-player-modal-not-a-uuid";
          document.body.append(malformedModal);
        }, 80);
        window.setTimeout(() => {
          const cancelledModal = document.createElement("div");
          cancelledModal.id =
            "modal-player-modal-123e4567-e89b-12d3-a456-426614174000";
          document.body.append(cancelledModal);
        }, 100);
      } else {
        window.setTimeout(() => {
          const currentModal = document.createElement("div");
          currentModal.id =
            "modal-player-modal-223e4567-e89b-12d3-a456-426614174000";
          document.body.append(currentModal);
        }, 150);
      }
    });
    const firstPort = createFakePort();
    await connect(firstPort);
    firstPort.send({ type: "extract" });
    firstPort.disconnect();

    await vi.advanceTimersByTimeAsync(60);
    const earlyRetry = createFakePort();
    await connect(earlyRetry);
    earlyRetry.send({ type: "extract" });

    expect(clickCount).toBe(1);
    expect(earlyRetry.postedMessages).toEqual([
      expect.objectContaining({ code: "page-access", type: "error" }),
    ]);
    expect(contentLogger.info).not.toHaveBeenCalledWith(
      "activation quarantine lifted",
      expect.anything()
    );

    await vi.advanceTimersByTimeAsync(20);
    const invalidRetry = createFakePort();
    await connect(invalidRetry);
    invalidRetry.send({ type: "extract" });
    expect(clickCount).toBe(1);
    expect(invalidRetry.postedMessages).toEqual([
      expect.objectContaining({ code: "page-access", type: "error" }),
    ]);
    expect(contentLogger.info).not.toHaveBeenCalledWith(
      "activation quarantine lifted",
      expect.anything()
    );

    await vi.advanceTimersByTimeAsync(20);
    expect(contentLogger.info).toHaveBeenCalledWith(
      "activation quarantine lifted",
      expect.objectContaining({ reason: "visible-valid-terminal-modal" })
    );
    const currentPort = createFakePort();
    await connect(currentPort);
    currentPort.send({ type: "extract" });
    await vi.advanceTimersByTimeAsync(150);

    expect(clickCount).toBe(2);
    expect(currentPort.postedMessages[0]).toMatchObject({
      data: {
        url: "https://audio.api.streaming.pubhub.dk/v1/stream/hls/223e4567-e89b-12d3-a456-426614174000/playlist.m3u8",
      },
      type: "result",
    });
  });

  it("lifts quarantine on a suffixed terminal modal and marks same-UUID elements stale", async () => {
    vi.useFakeTimers();
    let clickCount = 0;
    const duplicateModals: HTMLDivElement[] = [];
    addPlayerButton().addEventListener("click", () => {
      clickCount += 1;
      if (clickCount === 1) {
        window.setTimeout(() => {
          const description = document.createElement("div");
          description.id =
            "modal-player-modal-123e4567-e89b-12d3-a456-426614174000-description";
          duplicateModals.push(description);
          document.body.append(description);
          const modal = document.createElement("div");
          modal.id = "modal-player-modal-123e4567-e89b-12d3-a456-426614174000";
          duplicateModals.push(modal);
          document.body.append(modal);
        }, 100);
      } else {
        const currentModal = document.createElement("div");
        currentModal.id =
          "modal-player-modal-223e4567-e89b-12d3-a456-426614174000";
        document.body.append(currentModal);
      }
    });
    const firstPort = createFakePort();
    await connect(firstPort);
    firstPort.send({ type: "extract" });
    firstPort.disconnect();

    await vi.advanceTimersByTimeAsync(100);

    // SAFETY: initializeContentScript installs this quarantine property on the test window.
    const quarantineState = (
      window as Window & {
        __bibGrabberActivationQuarantine?: {
          quarantined: boolean;
          staleModals: Set<Element>;
        };
      }
    ).__bibGrabberActivationQuarantine;
    expect(quarantineState?.quarantined).toBe(false);
    expect(duplicateModals).toHaveLength(2);
    expect(quarantineState?.staleModals).toBeDefined();
    for (const modal of duplicateModals) {
      expect(quarantineState?.staleModals.has(modal)).toBe(true);
    }
    expect(contentLogger.info).toHaveBeenCalledWith(
      "activation quarantine lifted",
      expect.objectContaining({ reason: "visible-valid-terminal-modal" })
    );

    const retryPort = createFakePort();
    await connect(retryPort);
    retryPort.send({ type: "extract" });

    expect(clickCount).toBe(2);
    await vi.waitFor(() => {
      expect(retryPort.postedMessages).toHaveLength(1);
    });
    expect(retryPort.postedMessages).toEqual([
      expect.objectContaining({
        data: {
          author: null,
          filename: "Audiobook.ts",
          series: null,
          title: null,
          url: "https://audio.api.streaming.pubhub.dk/v1/stream/hls/223e4567-e89b-12d3-a456-426614174000/playlist.m3u8",
        },
        type: "result",
      }),
    ]);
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

  it("keeps quarantine until the late modal is stale, then accepts a new activation", async () => {
    vi.useFakeTimers();
    let clickCount = 0;
    const lateModal = document.createElement("div");
    lateModal.id = "modal-player-modal-123e4567-e89b-12d3-a456-426614174000";
    addPlayerButton().addEventListener("click", () => {
      clickCount += 1;
      if (clickCount === 1) {
        window.setTimeout(() => {
          document.body.append(lateModal);
        }, 10_400);
      } else {
        // Reinsert the exact observed stale element after the next request's snapshot.
        document.body.append(lateModal);
        window.setTimeout(() => {
          const currentModal = document.createElement("div");
          currentModal.id =
            "modal-player-modal-223e4567-e89b-12d3-a456-426614174000";
          document.body.append(currentModal);
        }, 1000);
      }
    });
    const firstPort = createFakePort();
    await connect(firstPort);
    firstPort.send({ type: "extract" });
    firstPort.disconnect();

    await vi.advanceTimersByTimeAsync(10_154);
    const refusedPort = createFakePort();
    await connect(refusedPort);
    refusedPort.send({ type: "extract" });
    expect(clickCount).toBe(1);
    expect(refusedPort.postedMessages).toEqual([
      {
        code: "page-access",
        message:
          "A cancelled player activation may still change this page. Reload the page, then try again.",
        type: "error",
      },
    ]);

    await vi.advanceTimersByTimeAsync(246);
    expect(lateModal.isConnected).toBe(true);
    expect(refusedPort.postedMessages).toHaveLength(1);
    lateModal.remove();

    const currentPort = createFakePort();
    await connect(currentPort);
    currentPort.send({ type: "extract" });
    await vi.advanceTimersByTimeAsync(1000);

    expect(clickCount).toBe(2);
    expect(contentLogger.warn).toHaveBeenCalledWith(
      "activation refused during quarantine",
      expect.objectContaining({ reason: "prior-activation-pending" })
    );
    expect(contentLogger.info).toHaveBeenCalledWith(
      "activation quarantine lifted",
      expect.objectContaining({ reason: "visible-valid-terminal-modal" })
    );
    expect(currentPort.postedMessages).toEqual([
      expect.objectContaining({
        data: {
          author: null,
          filename: "Audiobook.ts",
          series: null,
          title: null,
          url: "https://audio.api.streaming.pubhub.dk/v1/stream/hls/223e4567-e89b-12d3-a456-426614174000/playlist.m3u8",
        },
        type: "result",
      }),
    ]);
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

  it("detects button-only replacement when both material fingerprints are null", async () => {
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
      expect.objectContaining({ code: "page-access", type: "error" }),
    ]);
    expect(port.postedMessages).not.toContainEqual(
      expect.objectContaining({ type: "result" })
    );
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

  it("logs unexpected extraction exceptions with the actual error", async () => {
    const extractionError = new Error(
      "extractor failed with diagnostic details"
    );
    contentExtractor = async () => {
      await Promise.resolve();
      throw extractionError;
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
        error: extractionError,
        message: extractionError.message,
        thrownKind: "error-object",
      })
    );
    expect(contentLogger.warn).toHaveBeenCalledWith(
      "extraction failed",
      expect.objectContaining({ code: "page-access" })
    );
    expect(JSON.stringify(contentLogger.error.mock.calls)).toContain(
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
