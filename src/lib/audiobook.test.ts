import { afterEach, describe, expect, it, vi } from "vitest";

import { extractAudiobookUrl } from "./audiobook";

const uuid = "123e4567-e89b-12d3-a456-426614174000";
const modalId = `modal-player-modal-${uuid}`;

const addButton = (doc: Document): HTMLButtonElement => {
  const button = doc.createElement("button");
  button.dataset.cy = "material-header-buttons-online-internal-player";
  doc.body.append(button);
  return button;
};

afterEach(() => {
  vi.useRealTimers();
  document.body.replaceChildren();
});

describe("extractAudiobookUrl", () => {
  it("dispatches the exact mouse sequence and returns the new modal URL", async () => {
    const button = addButton(document);
    const events: {
      type: string;
      bubbles: boolean;
      cancelable: boolean;
      view: Window | null;
    }[] = [];
    for (const type of ["mousedown", "mouseup", "click"]) {
      button.addEventListener(type, (event) => {
        if (!(event instanceof MouseEvent)) {
          throw new Error("Expected a mouse event");
        }
        const mouseEvent = event;
        events.push({
          bubbles: mouseEvent.bubbles,
          cancelable: mouseEvent.cancelable,
          type: mouseEvent.type,
          view: mouseEvent.view,
        });
      });
    }
    button.addEventListener("click", () => {
      const modal = document.createElement("div");
      modal.id = modalId;
      document.body.append(modal);
    });

    await expect(
      extractAudiobookUrl(document, new AbortController().signal)
    ).resolves.toBe(
      `https://audio.api.streaming.pubhub.dk/v1/stream/hls/${uuid}/playlist.m3u8`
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

  it("observes a modal created asynchronously after activation", async () => {
    vi.useFakeTimers();
    addButton(document).addEventListener("click", () => {
      window.setTimeout(() => {
        const modal = document.createElement("div");
        modal.id = modalId;
        document.body.append(modal);
      }, 250);
    });

    const result = extractAudiobookUrl(document, new AbortController().signal);
    await vi.advanceTimersByTimeAsync(250);
    await expect(result).resolves.toContain(`/${uuid}/playlist.m3u8`);
  });

  it("times out at the explicit ten-second deadline", async () => {
    vi.useFakeTimers();
    addButton(document);
    const result = expect(
      extractAudiobookUrl(document, new AbortController().signal)
    ).rejects.toMatchObject({ code: "timeout" });
    await vi.advanceTimersByTimeAsync(10_000);
    await result;
  });

  it("reports a missing player button", async () => {
    await expect(
      extractAudiobookUrl(document, new AbortController().signal)
    ).rejects.toMatchObject({
      code: "missing-button",
    });
  });

  it("does not reuse a stale modal that existed before activation", async () => {
    vi.useFakeTimers();
    const staleModal = document.createElement("div");
    staleModal.id = modalId;
    document.body.append(staleModal);
    addButton(document);

    const result = expect(
      extractAudiobookUrl(document, new AbortController().signal)
    ).rejects.toMatchObject({ code: "timeout" });
    await vi.advanceTimersByTimeAsync(10_000);
    await result;
  });

  it("rejects an invalid UUID rather than constructing a URL", async () => {
    addButton(document).addEventListener("click", () => {
      const modal = document.createElement("div");
      modal.id = "modal-player-modal-not-a-uuid";
      document.body.append(modal);
    });

    await expect(
      extractAudiobookUrl(document, new AbortController().signal)
    ).rejects.toMatchObject({
      code: "invalid-identifier",
    });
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
      extractAudiobookUrl(document, new AbortController().signal)
    ).rejects.toMatchObject({
      code: "ambiguous-identifier",
    });
  });

  it("does not dispatch events when already cancelled", async () => {
    const button = addButton(document);
    let clickCount = 0;
    button.addEventListener("click", () => {
      clickCount += 1;
    });
    const controller = new AbortController();
    controller.abort();

    await expect(
      extractAudiobookUrl(document, controller.signal)
    ).rejects.toMatchObject({
      code: "page-access",
    });
    expect(clickCount).toBe(0);
  });

  it("cancels promptly when the signal aborts", async () => {
    vi.useFakeTimers();
    addButton(document);
    const controller = new AbortController();
    const result = extractAudiobookUrl(document, controller.signal);
    controller.abort();
    await expect(result).rejects.toMatchObject({ code: "page-access" });
    expect(vi.getTimerCount()).toBe(0);
  });
});
