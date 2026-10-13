import {
  ExtractionError,
  extractAudiobook,
  extractAudiobookMetadata,
  isExtractRequest,
} from "../lib/audiobook";
import type { ExtractionErrorCode, SerializedValue } from "../lib/audiobook";

interface ActiveRequest {
  cancelForReplacement: () => void;
}

interface PortRequest {
  cancelForReplacement: () => void;
  disconnect: () => void;
}

interface NavigationTimer {
  id?: number;
}

interface ContentScriptLifecycle {
  signal: AbortSignal;
}

const PAGE_ACCESS_MESSAGE =
  "The page could not be read. Reopen the popup to try again.";
const PAGE_CHANGED_MESSAGE =
  "The page changed during extraction. Reopen the popup to try again.";
const getMaterialIdentity = (): string | null => {
  const { author, title } = extractAudiobookMetadata(document);
  if (author === null && title === null) {
    return null;
  }
  return `${author ?? ""}\u0000${title ?? ""}`;
};

export const initializeContentScript = (ctx: ContentScriptLifecycle) => {
  let activeRequest: ActiveRequest | undefined;
  type RuntimePort = Parameters<
    Parameters<typeof browser.runtime.onConnect.addListener>[0]
  >[0];

  const onConnect = (port: RuntimePort) => {
    if (port.name !== "audiobook-extractor") {
      return;
    }

    let request: PortRequest | undefined;
    let handled = false;
    let disconnected = false;
    let invalidated = false;
    const cleanupCallbacks = new Set<() => void>();
    const navigationTimer: NavigationTimer = {};
    let finished = false;
    let superseded = false;
    let navigationDetected = false;
    let controller: AbortController | undefined;
    let startingUrl = "";
    let startingMaterialIdentity: string | null = null;

    const cleanupRequest = () => {
      if (finished) {
        return;
      }
      finished = true;
      if (navigationTimer.id !== undefined) {
        window.clearInterval(navigationTimer.id);
      }
      for (const cleanupCallback of cleanupCallbacks) {
        cleanupCallback();
      }
      cleanupCallbacks.clear();
      if (activeRequest === request) {
        activeRequest = undefined;
      }
    };

    const abortForNavigation = () => {
      navigationDetected = true;
      controller?.abort();
    };
    const checkLocation = () => {
      try {
        if (
          window.location.href !== startingUrl ||
          (startingMaterialIdentity !== null &&
            getMaterialIdentity() !== startingMaterialIdentity)
        ) {
          abortForNavigation();
        }
      } catch {
        abortForNavigation();
      }
    };

    const onMessage = (payload: SerializedValue) => {
      if (disconnected || handled || !isExtractRequest(payload)) {
        return;
      }
      handled = true;
      port.onMessage.removeListener(onMessage);
      activeRequest?.cancelForReplacement();

      controller = new AbortController();
      startingUrl = window.location.href;
      startingMaterialIdentity = getMaterialIdentity();
      superseded = false;
      navigationDetected = false;
      finished = false;

      request = {
        cancelForReplacement: () => {
          superseded = true;
          controller?.abort();
          cleanupRequest();
        },
        disconnect: () => {
          disconnected = true;
          controller?.abort();
          cleanupRequest();
        },
      };
      activeRequest = request;

      const onHistoryChange = () => {
        checkLocation();
      };
      window.addEventListener("beforeunload", abortForNavigation);
      window.addEventListener("pagehide", abortForNavigation);
      window.addEventListener("popstate", onHistoryChange);
      window.addEventListener("hashchange", onHistoryChange);
      const onContextInvalidated = () => {
        invalidated = true;
        controller?.abort();
        cleanupRequest();
      };
      ctx.signal.addEventListener("abort", onContextInvalidated, {
        once: true,
      });
      cleanupCallbacks.add(() => {
        ctx.signal.removeEventListener("abort", onContextInvalidated);
      });
      cleanupCallbacks.add(() => {
        window.removeEventListener("beforeunload", abortForNavigation);
        window.removeEventListener("pagehide", abortForNavigation);
        window.removeEventListener("popstate", onHistoryChange);
        window.removeEventListener("hashchange", onHistoryChange);
      });
      navigationTimer.id = window.setInterval(checkLocation, 50);
      const isRequestStale = () =>
        disconnected || invalidated || superseded || activeRequest !== request;

      const postError = (code: ExtractionErrorCode, text: string) => {
        if (isRequestStale()) {
          return;
        }
        try {
          port.postMessage({ code, message: text, type: "error" });
        } catch {
          // The receiver may have disconnected while the response was being sent.
        }
      };

      void (async () => {
        try {
          const data = await extractAudiobook(document, controller.signal);
          if (isRequestStale()) {
            return;
          }
          if (controller.signal.aborted || navigationDetected) {
            postError("page-access", PAGE_CHANGED_MESSAGE);
            return;
          }
          const currentMaterialIdentity = getMaterialIdentity();
          if (
            window.location.href !== startingUrl ||
            (startingMaterialIdentity !== null &&
              currentMaterialIdentity !== startingMaterialIdentity)
          ) {
            navigationDetected = true;
            controller.abort();
            postError("page-access", PAGE_CHANGED_MESSAGE);
            return;
          }
          if (!isRequestStale()) {
            try {
              port.postMessage({ data, type: "result" });
            } catch {
              // The receiver may have disconnected while the response was being sent.
            }
          }
        } catch (error: unknown) {
          if (isRequestStale()) {
            return;
          }
          if (navigationDetected) {
            postError("page-access", PAGE_CHANGED_MESSAGE);
          } else if (error instanceof ExtractionError) {
            postError(error.code, error.message);
          } else {
            postError("page-access", PAGE_ACCESS_MESSAGE);
          }
        } finally {
          cleanupRequest();
        }
      })();
    };

    const onDisconnect = () => {
      disconnected = true;
      if (request) {
        request.disconnect();
        return;
      }
      port.onMessage.removeListener(onMessage);
      port.onDisconnect.removeListener(onDisconnect);
    };
    cleanupCallbacks.add(() => {
      port.onDisconnect.removeListener(onDisconnect);
    });
    port.onDisconnect.addListener(onDisconnect);
    port.onMessage.addListener(onMessage);
  };

  if (ctx.signal.aborted) {
    return;
  }
  browser.runtime.onConnect.addListener(onConnect);
  ctx.signal.addEventListener(
    "abort",
    () => {
      browser.runtime.onConnect.removeListener(onConnect);
    },
    { once: true }
  );
};

export default defineContentScript({
  allFrames: false,
  main: initializeContentScript,
  matches: ["https://helsbib.dk/*", "https://www.helsbib.dk/*"],
  runAt: "document_idle",
});
