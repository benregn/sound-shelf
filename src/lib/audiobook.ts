export type ExtractionErrorCode =
  | "missing-button"
  | "timeout"
  | "invalid-identifier"
  | "ambiguous-identifier"
  | "page-access";

export class ExtractionError extends Error {
  readonly code: ExtractionErrorCode;

  constructor(code: ExtractionErrorCode, message: string) {
    super(message);
    this.code = code;
    this.name = "ExtractionError";
  }
}

const MODAL_SELECTOR = '[id^="modal-player-modal-"]';
const UUID_PATTERN =
  /^[\da-f]{8}-[\da-f]{4}-[\da-f]{4}-[\da-f]{4}-[\da-f]{12}$/iu;
const DEFAULT_TIMEOUT_MS = 10_000;

export const extractAudiobookUrl = async (
  doc: Document,
  signal: AbortSignal,
  timeoutMs = DEFAULT_TIMEOUT_MS
): Promise<string> => {
  const deferred = Promise.withResolvers<string>();
  const { promise, reject, resolve } = deferred;
  let timer: number | undefined;
  let observer: MutationObserver | undefined;
  let settled = false;
  let onAbort: () => void = () => {
    signal.throwIfAborted();
  };
  const view = doc.defaultView;

  const cleanup = () => {
    if (timer !== undefined && view !== null) {
      view.clearTimeout(timer);
    }
    observer?.disconnect();
    signal.removeEventListener("abort", onAbort);
  };
  const fail = (error: ExtractionError) => {
    if (settled) {
      return;
    }
    settled = true;
    cleanup();
    reject(error);
  };
  const succeed = (url: string) => {
    if (settled) {
      return;
    }
    settled = true;
    cleanup();
    resolve(url);
  };
  onAbort = () => {
    fail(new ExtractionError("page-access", "Page access was cancelled."));
  };

  if (signal.aborted) {
    onAbort();
    return await promise;
  }
  if (view === null || view.MutationObserver === undefined) {
    fail(new ExtractionError("page-access", "The page could not be read."));
    return await promise;
  }

  try {
    const button = doc.querySelector<HTMLButtonElement>(
      '[data-cy="material-header-buttons-online-internal-player"]'
    );
    if (button === null) {
      fail(
        new ExtractionError(
          "missing-button",
          "No audiobook player button found on this page."
        )
      );
      return await promise;
    }

    const existingModals = new Set(doc.querySelectorAll(MODAL_SELECTOR));
    const inspectNewModals = () => {
      const newModals = [...doc.querySelectorAll(MODAL_SELECTOR)].filter(
        (modal) => !existingModals.has(modal)
      );
      if (newModals.length > 1) {
        fail(
          new ExtractionError(
            "ambiguous-identifier",
            "The stream identifier is ambiguous."
          )
        );
        return;
      }
      const [modal] = newModals;
      if (!modal) {
        return;
      }

      const match = /^modal-player-modal-(?<identifier>.+)$/iu.exec(modal.id);
      const identifier = match?.groups?.identifier;
      if (identifier === undefined || !UUID_PATTERN.test(identifier)) {
        fail(
          new ExtractionError(
            "invalid-identifier",
            "The stream identifier could not be extracted."
          )
        );
        return;
      }
      succeed(
        `https://audio.api.streaming.pubhub.dk/v1/stream/hls/${identifier}/playlist.m3u8`
      );
    };

    observer = new view.MutationObserver(inspectNewModals);
    observer.observe(doc.documentElement, {
      attributeFilter: ["id"],
      attributes: true,
      childList: true,
      subtree: true,
    });
    signal.addEventListener("abort", onAbort, { once: true });
    timer = view.setTimeout(() => {
      fail(
        new ExtractionError(
          "timeout",
          "The player did not open within 10 seconds."
        )
      );
    }, timeoutMs);

    for (const type of ["mousedown", "mouseup", "click"] as const) {
      if (signal.aborted) {
        onAbort();
        break;
      }
      button.dispatchEvent(
        new view.MouseEvent(type, { bubbles: true, cancelable: true, view })
      );
    }
    inspectNewModals();
  } catch {
    fail(new ExtractionError("page-access", "The page could not be read."));
  }
  return await promise;
};
