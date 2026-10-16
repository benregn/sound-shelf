import {
  EXTRACTION_TIMEOUT_MS,
  ExtractionError,
  extractAudiobook,
  getValidPlayerModalIdentifier,
  isVisiblePlayerModal,
  normalizePlayerModalUrl,
  extractAudiobookMetadata,
  isExtractRequest,
} from "../lib/audiobook";
import type { ExtractionErrorCode, SerializedValue } from "../lib/audiobook";
import { getErrorLogDetails, logger as defaultLogger } from "../lib/log";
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
  quarantined: boolean;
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
    quarantined: false,
  };
  Object.defineProperty(isolatedWindow, "__bibGrabberActivationQuarantine", {
    configurable: true,
    value: newState,
  });
  return newState;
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
  log.warn("activation quarantine latched until document reload", {
    reason: "dispatched-activation-did-not-deliver-result",
    tabUrl: doc.location.href,
  });
};

const resultStillMatchesVisibleCandidate = (
  data: Awaited<ReturnType<typeof extractAudiobook>>,
  log: Logger
): boolean => {
  try {
    const view = document.defaultView;
    if (view === null) {
      return false;
    }
    const expectedUuid = /\/hls\/(?<uuid>[\da-f-]{36})\/playlist\.m3u8$/iu
      .exec(data.url)
      ?.groups?.uuid?.toLowerCase();
    if (expectedUuid === undefined) {
      return false;
    }
    const identifiers = new Set(
      [...document.querySelectorAll(PLAYER_MODAL_SELECTOR)]
        .filter((modal) => {
          const identifier = getValidPlayerModalIdentifier(modal);
          return identifier !== null && isVisiblePlayerModal(modal, view);
        })
        .map(getValidPlayerModalIdentifier)
        .filter((identifier): identifier is string => identifier !== null)
    );
    return identifiers.size === 1 && identifiers.has(expectedUuid);
  } catch (error: unknown) {
    log.error("result modal revalidation failed", {
      ...getErrorLogDetails(error instanceof Error ? error : String(error)),
      stage: "result-revalidation",
      tabUrl: window.location.href,
    });
    return false;
  }
};

const isPlayerButtonFound = (log: Logger): boolean => {
  try {
    return document.querySelector(PLAYER_BUTTON_SELECTOR) !== null;
  } catch (error: unknown) {
    log.error("player button inspection failed", {
      ...getErrorLogDetails(error instanceof Error ? error : String(error)),
      stage: "button-inspection",
      tabUrl: window.location.href,
    });
    return false;
  }
};

const getMaterialIdentity = (log: Logger): string | null => {
  try {
    const metadata = extractAudiobookMetadata(document, log);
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
  } catch (error: unknown) {
    log.error("material identity inspection failed", {
      ...getErrorLogDetails(error instanceof Error ? error : String(error)),
      stage: "material-identity",
      tabUrl: window.location.href,
    });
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
  }
  type RuntimePort = Parameters<
    Parameters<typeof browser.runtime.onConnect.addListener>[0]
  >[0];

  const onConnect = (port: RuntimePort) => {
    if (port.name !== "audiobook-extractor") {
      return;
    }
    log.debug("content script port connected", {
      portName: port.name,
      tabUrl: window.location.href,
    });
    if (ctx.signal.aborted) {
      const response = {
        code: "page-access",
        message: PAGE_ACCESS_MESSAGE,
        type: "error",
      } as const;
      try {
        log.warn("connection rejected after context invalidation", {
          code: "page-access",
          payload: response,
          reason: "invalidation",
          tabUrl: window.location.href,
        });
        port.postMessage(response);
      } catch (error: unknown) {
        log.error("invalidation error response could not be delivered", {
          ...getErrorLogDetails(error instanceof Error ? error : String(error)),
          payload: response,
          stage: "invalidation-error-delivery",
          tabUrl: window.location.href,
        });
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
        materialIdentity: startingMaterialIdentity,
        reason,
        tabUrl: startingUrl || window.location.href,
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
        if (
          normalizePlayerModalUrl(window.location.href) !==
          normalizePlayerModalUrl(startingUrl)
        ) {
          abortForNavigation("navigation");
        } else if (
          (startingButton !== null &&
            document.querySelector(PLAYER_BUTTON_SELECTOR) === null) ||
          (startingHeader !== null &&
            document.querySelector(MATERIAL_HEADER_SELECTOR) === null) ||
          getMaterialIdentity(log) !== startingMaterialIdentity
        ) {
          abortForNavigation("material-change");
        }
      } catch (error: unknown) {
        log.error("page identity check failed", {
          ...getErrorLogDetails(error instanceof Error ? error : String(error)),
          materialIdentity: startingMaterialIdentity,
          stage: "page-identity-check",
          tabUrl: startingUrl,
        });
        abortForNavigation("material-change");
      }
    };

    const onMessage = (payload: SerializedValue) => {
      // Context invalidation removes this listener; this guard also handles a
      // callback already queued when the context was invalidated.
      if (disconnected || invalidated || ctx.signal.aborted || handled) {
        return;
      }
      if (!isExtractRequest(payload)) {
        log.warn("ignored extraction request", {
          payload,
          tabUrl: window.location.href,
        });
        return;
      }
      log.debug("extraction request received", {
        payload,
        tabUrl: window.location.href,
      });
      handled = true;
      port.onMessage.removeListener(onMessage);
      const replacingRequest = activeRequest !== undefined;
      activeRequest?.cancelForReplacement();
      if (replacingRequest) {
        // Site-side work cannot be cancelled or attributed to a replacement.
        const response = {
          code: "page-access",
          message: QUARANTINE_MESSAGE,
          type: "error",
        } as const;
        log.warn("activation refused during quarantine", {
          buttonFound: isPlayerButtonFound(log),
          code: "page-access",
          payload: response,
          reason: "replacement",
          tabUrl: window.location.href,
        });
        try {
          port.postMessage(response);
        } catch (error: unknown) {
          log.error("quarantine error response could not be delivered", {
            ...getErrorLogDetails(
              error instanceof Error ? error : String(error)
            ),
            payload: response,
            stage: "replacement-error-delivery",
            tabUrl: window.location.href,
          });
        }
        cleanupRequest();
        return;
      }

      if (activationQuarantine.activationInFlight) {
        quarantineActivation(activationQuarantine, document, log);
      }
      if (activationQuarantine.quarantined) {
        const response = {
          code: "page-access",
          message: QUARANTINE_MESSAGE,
          type: "error",
        } as const;
        log.warn("activation refused during quarantine", {
          buttonFound: isPlayerButtonFound(log),
          code: "page-access",
          payload: response,
          reason: "prior-activation-pending",
          tabUrl: window.location.href,
        });
        try {
          port.postMessage(response);
        } catch (error: unknown) {
          log.error("quarantine error response could not be delivered", {
            ...getErrorLogDetails(
              error instanceof Error ? error : String(error)
            ),
            payload: response,
            stage: "quarantine-error-delivery",
            tabUrl: window.location.href,
          });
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
      startingMaterialIdentity = getMaterialIdentity(log);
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

      const postError = (
        code: ExtractionErrorCode,
        text: string,
        error?: Error
      ) => {
        if (isRequestStale()) {
          return;
        }
        const errorPayload = { code, message: text, type: "error" } as const;
        log.warn("extraction failed", {
          buttonFound: startingButton !== null,
          code,
          elapsedMs: elapsedMs(),
          error,
          message: error?.message ?? text,
          name: error?.name,
          payload: errorPayload,
          stack: error?.stack,
          tabUrl: startingUrl,
          userMessage: text,
        });
        try {
          port.postMessage(errorPayload);
        } catch (deliveryError: unknown) {
          log.error("extraction error response could not be delivered", {
            ...getErrorLogDetails(
              deliveryError instanceof Error
                ? deliveryError
                : String(deliveryError)
            ),
            code,
            payload: errorPayload,
            stage: "error-response-delivery",
            tabUrl: startingUrl,
          });
        }
      };

      void (async () => {
        try {
          extractionStartedAt = Date.now();
          abortReasonLogged = false;
          log.info("extraction started", {
            materialIdentity: startingMaterialIdentity,
            metadata: extractAudiobookMetadata(document, log),
            payload,
            tabUrl: startingUrl,
          });
          const data = await runExtraction(
            document,
            controller.signal,
            EXTRACTION_TIMEOUT_MS,
            new Set(),
            log,
            () => {
              activationQuarantine.activationInFlight = true;
            }
          );
          if (isRequestStale()) {
            return;
          }
          checkLocation();
          if (!resultStillMatchesVisibleCandidate(data, log)) {
            quarantineActivation(activationQuarantine, document, log);
            postError("page-access", PAGE_CHANGED_MESSAGE);
            return;
          }
          if (controller.signal.aborted || navigationDetected) {
            quarantineActivation(activationQuarantine, document, log);
            postError("page-access", PAGE_CHANGED_MESSAGE);
            return;
          }
          if (!isRequestStale()) {
            const response = { data, type: "result" } as const;
            try {
              port.postMessage(response);
              log.info("extraction result sent", {
                payload: response,
                tabUrl: startingUrl,
              });
              activationQuarantine.activationInFlight = false;
            } catch (error: unknown) {
              log.error("extraction result could not be delivered", {
                ...getErrorLogDetails(
                  error instanceof Error ? error : String(error)
                ),
                elapsedMs: elapsedMs(),
                payload: response,
                stage: "result-delivery",
                tabUrl: startingUrl,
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
            log.error("navigation extraction failed", {
              ...getErrorLogDetails(
                error instanceof Error ? error : String(error)
              ),
              stage: "navigation-extraction",
              tabUrl: startingUrl,
            });
            postError(
              "page-access",
              PAGE_CHANGED_MESSAGE,
              error instanceof Error ? error : undefined
            );
          } else if (error instanceof ExtractionError) {
            postError(error.code, error.message, error);
          } else {
            log.error("unexpected extraction exception", {
              ...getErrorLogDetails(
                error instanceof Error ? error : String(error)
              ),
              buttonFound: startingButton !== null,
              elapsedMs: elapsedMs(),
              stage: "content-extraction",
              tabUrl: startingUrl,
              thrownKind:
                error instanceof Error ? "error-object" : "non-error-value",
            });
            postError(
              "page-access",
              PAGE_ACCESS_MESSAGE,
              error instanceof Error ? error : undefined
            );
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
