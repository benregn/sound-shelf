import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";

import type { SerializedValue } from "../lib/audiobook";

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
    content.initializeContentScript(contentContext);
    contentMounted = true;
  }
  runtime.onConnect.emit(port);
};

beforeEach(() => {
  vi.resetModules();
  runtime = { onConnect: new FakeEvent<FakePort>() };
  contentMounted = false;
  vi.stubGlobal("browser", { runtime });
  vi.stubGlobal(
    "defineContentScript",
    (definition: ContentScriptEntry) => definition
  );
});

afterEach(() => {
  vi.useRealTimers();
  contentContext?.abort();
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

  it("ignores malformed requests and handles one valid extract request", async () => {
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
          "A previous player activation may still open the player. Wait a few seconds, then reopen the popup.",
        type: "error",
      },
    ]);
    expect(reopenedPort.postedMessages).not.toContainEqual(
      expect.objectContaining({ type: "result" })
    );
  });

  it("quarantines after an activation error until the original latency budget expires", async () => {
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
    await vi.waitFor(() => {
      expect(firstPort.postedMessages).toHaveLength(1);
    });

    const retryPort = createFakePort();
    await connect(retryPort);
    retryPort.send({ type: "extract" });

    expect(clickCount).toBe(1);
    expect(firstPort.postedMessages[0]).toMatchObject({
      code: "invalid-identifier",
      type: "error",
    });
    expect(retryPort.postedMessages).toEqual([
      {
        code: "page-access",
        message:
          "A previous player activation may still open the player. Wait a few seconds, then reopen the popup.",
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
          "A previous player activation may still open the player. Wait a few seconds, then reopen the popup.",
        type: "error",
      },
    ]);
    expect(reopenedPort.postedMessages).not.toContainEqual(
      expect.objectContaining({ type: "result" })
    );
  });

  it("expires quarantine ten seconds after the cancelled activation was dispatched", async () => {
    vi.useFakeTimers();
    let clickCount = 0;
    addPlayerButton().addEventListener("click", () => {
      clickCount += 1;
      if (clickCount === 2) {
        const modal = document.createElement("div");
        modal.id = "modal-player-modal-223e4567-e89b-12d3-a456-426614174000";
        document.body.append(modal);
      }
    });
    const firstPort = createFakePort();
    await connect(firstPort);
    firstPort.send({ type: "extract" });
    await vi.advanceTimersByTimeAsync(9000);
    firstPort.disconnect();

    const earlyRetry = createFakePort();
    await connect(earlyRetry);
    earlyRetry.send({ type: "extract" });
    expect(earlyRetry.postedMessages).toHaveLength(1);
    expect(clickCount).toBe(1);

    await vi.advanceTimersByTimeAsync(1000);
    const expiredRetry = createFakePort();
    await connect(expiredRetry);
    expiredRetry.send({ type: "extract" });
    await vi.waitFor(() => {
      expect(expiredRetry.postedMessages).toHaveLength(1);
    });

    expect(clickCount).toBe(2);
    expect(expiredRetry.postedMessages[0]).toMatchObject({ type: "result" });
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
    expect(replacementPort.postedMessages).toEqual([
      expect.objectContaining({ code: "page-access", type: "error" }),
    ]);
    expect(thirdPort.postedMessages).toEqual([
      {
        code: "page-access",
        message:
          "A previous player activation may still open the player. Wait a few seconds, then reopen the popup.",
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
          "A previous player activation is still pending. Wait a few seconds, then reopen the popup.",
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
