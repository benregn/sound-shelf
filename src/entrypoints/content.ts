import {
  EXTRACTION_TIMEOUT_MS,
  ExtractionError,
  extractAudiobook,
  hasValidPlayerModalIdentifier,
  isVisiblePlayerModal,
  extractAudiobookMetadata,
  isExtractRequest,
} from "../lib/audiobook";
import type { ExtractionErrorCode, SerializedValue } from "../lib/audiobook";
import { logger as defaultLogger } from "../lib/log";
import type { Logger } from "../lib/log";

interface ActiveRequest {
  cancelForReplacement: () => void;
}

interface PortRequest {
  cancelForReplacement: () => void;
  disconnect: (reason: "disconnect" | "invalidation") => void;
}

interface ContentScriptDependencies {
  readonly extractAudiobook?: typeof extractAudiobook;
  readonly logger?: Logger;
}

type AbortReason =
  | "disconnect"
  | "invalidation"
  | "material-change"
  | "navigation"
  | "replacement";

interface NavigationTimer {
  id?: number;
}

interface ContentScriptLifecycle {
  signal: AbortSignal;
}

interface ActivationQuarantineState {
  activationInFlight: boolean;
  activationStartedAt: number | undefined;
  modalObserver: MutationObserver | undefined;
  quarantineBaseline: Set<Element>;
  quarantineStaleBaseline: Set<Element>;
  quarantined: boolean;
  staleModals: Set<Element>;
}

interface WindowWithActivationQuarantine extends Window {
  __bibGrabberActivationQuarantine?: ActivationQuarantineState;
}

const PAGE_ACCESS_MESSAGE =
  "The page could not be read. Reopen the popup to try again.";
const PAGE_CHANGED_MESSAGE =
  "The page changed during extraction. Reopen the popup to try again.";
const MATERIAL_HEADER_SELECTOR = '[data-cy="material-header-content"]';
const PLAYER_BUTTON_SELECTOR =
  '[data-cy="material-header-buttons-online-internal-player"]';
const PLAYER_MODAL_SELECTOR = '[id^="modal-player-modal-"]';
const QUARANTINE_MESSAGE =
  "A cancelled player activation may still change this page. Reload the page, then try again.";

const getActivationQuarantineState = (): ActivationQuarantineState => {
  // SAFETY: WXT contexts for this extension share this isolated-world window.
  const isolatedWindow = window as WindowWithActivationQuarantine;
  const existingState = isolatedWindow.__bibGrabberActivationQuarantine;
  if (existingState !== undefined) {
    return existingState;
  }
  const newState: ActivationQuarantineState = {
    activationInFlight: false,
    activationStartedAt: undefined,
    modalObserver: undefined,
    quarantineBaseline: new Set(),
    quarantineStaleBaseline: new Set(),
    quarantined: false,
    staleModals: new Set(),
  };
  Object.defineProperty(isolatedWindow, "__bibGrabberActivationQuarantine", {
    configurable: true,
    value: newState,
  });
  return newState;
};

const observeQuarantinedActivation = (
  state: ActivationQuarantineState,
  doc: Document,
  log: Logger
) => {
  if (!state.quarantined) {
    return;
  }
  const view = doc.defaultView;
  if (view === null || view.MutationObserver === undefined) {
    log.error("quarantine observer unavailable", { reason: "missing-window" });
    return;
  }

  state.modalObserver?.disconnect();
  const inspectForLateModals = () => {
    try {
      const lateModals = [
        ...doc.querySelectorAll(PLAYER_MODAL_SELECTOR),
      ].filter((modal) => !state.quarantineBaseline.has(modal));
      if (lateModals.length === 0) {
        return;
      }
      // Live helsbib.dk inserts duplicate elements with one UUID
      // (see docs/verification.md); mark every observed late element stale.
      for (const modal of lateModals) {
        state.staleModals.add(modal);
      }
      // A visible modal with a valid UUID is the site's terminal response to the
      // cancelled click. Hidden or malformed precursors are stale, not terminal;
      // if no terminal response ever appears, reloading the page remains recovery.
      const terminalModals = lateModals.filter(
        (modal) =>
          !state.quarantineStaleBaseline.has(modal) &&
          isVisiblePlayerModal(modal, view) &&
          hasValidPlayerModalIdentifier(modal)
      );
      if (terminalModals.length === 0) {
        return;
      }
      state.quarantined = false;
      state.modalObserver?.disconnect();
      state.modalObserver = undefined;
      log.info("activation quarantine lifted", {
        modalCount: terminalModals.length,
        reason: "visible-valid-terminal-modal",
      });
    } catch {
      log.error("quarantine observer inspection failed", {
        reason: "page-access",
      });
      // Unreadable page state cannot establish that the cancelled work settled.
    }
  };
  const observer = new view.MutationObserver(inspectForLateModals);
  state.modalObserver = observer;
  try {
    const root = doc.documentElement;
    if (root === null) {
      log.error("quarantine observer unavailable", { reason: "missing-root" });
      return;
    }
    observer.observe(root, {
      attributeFilter: ["aria-hidden", "class", "hidden", "id", "style"],
      attributes: true,
      childList: true,
      subtree: true,
    });
    inspectForLateModals();
  } catch {
    observer.disconnect();
    if (state.modalObserver === observer) {
      state.modalObserver = undefined;
    }
    log.error("quarantine observer setup failed", { reason: "page-access" });
    // Remain quarantined when page access is unavailable.
  }
};

const quarantineActivation = (
  state: ActivationQuarantineState,
  doc: Document,
  log: Logger
) => {
  if (!state.activationInFlight) {
    return;
  }
  state.activationInFlight = false;
  state.quarantined = true;
  log.debug("activation quarantined", {
    elapsedMs:
      state.activationStartedAt === undefined
        ? 0
        : Math.max(0, Date.now() - state.activationStartedAt),
  });
  state.activationStartedAt = undefined;
  state.quarantineStaleBaseline = new Set(state.staleModals);
  try {
    state.quarantineBaseline = new Set(
      doc.querySelectorAll(PLAYER_MODAL_SELECTOR)
    );
    for (const modal of state.quarantineBaseline) {
      state.staleModals.add(modal);
    }
  } catch {
    state.quarantineBaseline = new Set();
  }
  observeQuarantinedActivation(state, doc, log);
};

const isPlayerButtonFound = (): boolean => {
  try {
    return document.querySelector(PLAYER_BUTTON_SELECTOR) !== null;
  } catch {
    return false;
  }
};

const getMaterialIdentity = (): string | null => {
  try {
    const metadata = extractAudiobookMetadata(document);
    const headerText = document
      .querySelector(MATERIAL_HEADER_SELECTOR)
      ?.textContent?.replaceAll(/\s+/gu, " ")
      .trim();
    const hasPlayerButton =
      document.querySelector(PLAYER_BUTTON_SELECTOR) !== null;
    if (
      (headerText === undefined || headerText.length === 0) &&
      metadata.author === null &&
      metadata.title === null &&
      metadata.series === null
    ) {
      return null;
    }
    return JSON.stringify({
      author: metadata.author,
      hasPlayerButton,
      headerText: headerText ?? null,
      series: metadata.series,
      title: metadata.title,
    });
  } catch {
    return null;
  }
};

export const initializeContentScript = (
  ctx: ContentScriptLifecycle,
  dependencies: ContentScriptDependencies = {}
) => {
  const log = dependencies.logger ?? defaultLogger;
  const runExtraction = dependencies.extractAudiobook ?? extractAudiobook;
  let activeRequest: ActiveRequest | undefined;
  // Keep activation ownership in this extension isolated-world window so a WXT
  // context reinitialization cannot forget site work that is still pending.
  const activationQuarantine = getActivationQuarantineState();
  if (activationQuarantine.activationInFlight) {
    quarantineActivation(activationQuarantine, document, log);
  } else if (activationQuarantine.quarantined) {
    observeQuarantinedActivation(activationQuarantine, document, log);
  }
  type RuntimePort = Parameters<
    Parameters<typeof browser.runtime.onConnect.addListener>[0]
  >[0];

  const onConnect = (port: RuntimePort) => {
    if (port.name !== "audiobook-extractor") {
      return;
    }
    if (ctx.signal.aborted) {
      try {
        log.warn("connection rejected after context invalidation", {
          code: "page-access",
          reason: "invalidation",
        });
        port.postMessage({
          code: "page-access",
          message: PAGE_ACCESS_MESSAGE,
          type: "error",
        });
      } catch {
        // The receiver may already be gone.
      }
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
    let startingButton: Element | null = null;
    let startingHeader: Element | null = null;
    let extractionStartedAt: number | undefined;
    let abortReasonLogged = false;

    const elapsedMs = () =>
      extractionStartedAt === undefined
        ? 0
        : Math.max(0, Date.now() - extractionStartedAt);
    const logAbortReason = (reason: AbortReason) => {
      if (abortReasonLogged) {
        return;
      }
      abortReasonLogged = true;
      log.warn("extraction aborted", {
        buttonFound: startingButton !== null,
        elapsedMs: elapsedMs(),
        reason,
      });
    };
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

    const abortForNavigation = (reason: "material-change" | "navigation") => {
      navigationDetected = true;
      logAbortReason(reason);
      controller?.abort();
    };
    const checkLocation = () => {
      try {
        // If no metadata/header fingerprint exists, only URL changes are
        // observable; same-URL swaps without a DOM identity signal remain a limitation.
        if (window.location.href !== startingUrl) {
          abortForNavigation("navigation");
        } else if (
          (startingButton !== null && !startingButton.isConnected) ||
          (startingHeader !== null && !startingHeader.isConnected) ||
          getMaterialIdentity() !== startingMaterialIdentity
        ) {
          abortForNavigation("material-change");
        }
      } catch {
        abortForNavigation("material-change");
      }
    };

    const onMessage = (payload: SerializedValue) => {
      // Context invalidation removes this listener; this guard also handles a
      // callback already queued when the context was invalidated.
      if (
        disconnected ||
        invalidated ||
        ctx.signal.aborted ||
        handled ||
        !isExtractRequest(payload)
      ) {
        return;
      }
      handled = true;
      port.onMessage.removeListener(onMessage);
      const replacingRequest = activeRequest !== undefined;
      activeRequest?.cancelForReplacement();
      if (replacingRequest) {
        // Site-side work cannot be cancelled or attributed to a replacement.
        log.warn("activation refused during quarantine", {
          buttonFound: isPlayerButtonFound(),
          code: "page-access",
          reason: "replacement",
        });
        try {
          port.postMessage({
            code: "page-access",
            message: QUARANTINE_MESSAGE,
            type: "error",
          });
        } catch {
          // The receiver may have disconnected while the response was being sent.
        }
        cleanupRequest();
        return;
      }

      if (activationQuarantine.activationInFlight) {
        quarantineActivation(activationQuarantine, document, log);
      }
      if (activationQuarantine.quarantined) {
        log.warn("activation refused during quarantine", {
          buttonFound: isPlayerButtonFound(),
          code: "page-access",
          reason: "prior-activation-pending",
        });
        try {
          port.postMessage({
            code: "page-access",
            message: QUARANTINE_MESSAGE,
            type: "error",
          });
        } catch {
          // The receiver may have disconnected while the response was being sent.
        }
        cleanupRequest();
        return;
      }

      controller = new AbortController();
      startingUrl = window.location.href;
      startingButton = document.querySelector(PLAYER_BUTTON_SELECTOR);
      startingHeader = document.querySelector(MATERIAL_HEADER_SELECTOR);
      // The required player button is the identity anchor when optional metadata
      // is absent; retain both references to detect same-URL material replacement.
      startingMaterialIdentity = getMaterialIdentity();
      superseded = false;
      navigationDetected = false;
      finished = false;

      request = {
        cancelForReplacement: () => {
          superseded = true;
          logAbortReason("replacement");
          controller?.abort();
          quarantineActivation(activationQuarantine, document, log);
          cleanupRequest();
        },
        disconnect: (reason) => {
          disconnected = reason === "disconnect";
          invalidated = reason === "invalidation";
          logAbortReason(reason);
          controller?.abort();
          quarantineActivation(activationQuarantine, document, log);
          cleanupRequest();
        },
      };
      activeRequest = request;

      const onHistoryChange = () => {
        checkLocation();
      };
      const onPageNavigation = () => {
        navigationDetected = true;
        logAbortReason("navigation");
        controller?.abort();
      };
      window.addEventListener("beforeunload", onPageNavigation);
      window.addEventListener("pagehide", onPageNavigation);
      window.addEventListener("popstate", onHistoryChange);
      window.addEventListener("hashchange", onHistoryChange);
      cleanupCallbacks.add(() => {
        window.removeEventListener("beforeunload", onPageNavigation);
        window.removeEventListener("pagehide", onPageNavigation);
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
        log.warn("extraction failed", {
          buttonFound: startingButton !== null,
          code,
          elapsedMs: elapsedMs(),
        });
        try {
          port.postMessage({ code, message: text, type: "error" });
        } catch {
          log.error("extraction error response could not be delivered", {
            code,
          });
        }
      };

      void (async () => {
        try {
          extractionStartedAt = Date.now();
          abortReasonLogged = false;
          activationQuarantine.activationStartedAt = extractionStartedAt;
          if (startingButton !== null) {
            activationQuarantine.activationInFlight = true;
          }
          const data = await runExtraction(
            document,
            controller.signal,
            EXTRACTION_TIMEOUT_MS,
            activationQuarantine.staleModals,
            log
          );
          if (isRequestStale()) {
            return;
          }
          if (controller.signal.aborted || navigationDetected) {
            quarantineActivation(activationQuarantine, document, log);
            postError("page-access", PAGE_CHANGED_MESSAGE);
            return;
          }
          const currentMaterialIdentity = getMaterialIdentity();
          if (window.location.href !== startingUrl) {
            abortForNavigation("navigation");
            quarantineActivation(activationQuarantine, document, log);
            postError("page-access", PAGE_CHANGED_MESSAGE);
            return;
          }
          if (
            (startingButton !== null && !startingButton.isConnected) ||
            (startingHeader !== null && !startingHeader.isConnected) ||
            currentMaterialIdentity !== startingMaterialIdentity
          ) {
            abortForNavigation("material-change");
            quarantineActivation(activationQuarantine, document, log);
            postError("page-access", PAGE_CHANGED_MESSAGE);
            return;
          }
          if (!isRequestStale()) {
            try {
              port.postMessage({ data, type: "result" });
              activationQuarantine.activationInFlight = false;
              activationQuarantine.activationStartedAt = undefined;
            } catch {
              log.error("extraction result could not be delivered", {
                elapsedMs: elapsedMs(),
              });
              quarantineActivation(activationQuarantine, document, log);
            }
          }
        } catch (error: unknown) {
          if (isRequestStale()) {
            return;
          }
          quarantineActivation(activationQuarantine, document, log);
          if (navigationDetected) {
            postError("page-access", PAGE_CHANGED_MESSAGE);
          } else if (error instanceof ExtractionError) {
            postError(error.code, error.message);
          } else {
            log.error("unexpected extraction exception", {
              buttonFound: startingButton !== null,
              elapsedMs: elapsedMs(),
              thrownKind:
                error instanceof Error ? "error-object" : "non-error-value",
            });
            postError("page-access", PAGE_ACCESS_MESSAGE);
          }
        } finally {
          cleanupRequest();
        }
      })();
    };

    const onDisconnect = () => {
      if (request) {
        request.disconnect("disconnect");
        return;
      }
      cleanupRequest();
    };
    const onContextInvalidated = () => {
      invalidated = true;
      if (request) {
        request.disconnect("invalidation");
      } else {
        cleanupRequest();
      }
    };
    cleanupCallbacks.add(() => {
      ctx.signal.removeEventListener("abort", onContextInvalidated);
    });
    cleanupCallbacks.add(() => {
      port.onMessage.removeListener(onMessage);
    });
    cleanupCallbacks.add(() => {
      port.onDisconnect.removeListener(onDisconnect);
    });
    port.onDisconnect.addListener(onDisconnect);
    port.onMessage.addListener(onMessage);
    ctx.signal.addEventListener("abort", onContextInvalidated, {
      once: true,
    });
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
