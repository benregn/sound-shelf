import { logger as defaultLogger } from "./log";
import type { Logger } from "./log";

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

export interface AudiobookSeries {
  readonly name: string | null;
  readonly number: string | null;
}

export interface AudiobookMetadata {
  readonly title: string | null;
  readonly author: string | null;
  readonly series: AudiobookSeries | null;
}

export interface AudiobookResult extends AudiobookMetadata {
  readonly filename: string;
  readonly url: string;
}

const MODAL_SELECTOR = '[id^="modal-player-modal-"]';
const UUID_PATTERN =
  /^[\da-f]{8}-[\da-f]{4}-[\da-f]{4}-[\da-f]{4}-[\da-f]{12}$/iu;
const STREAM_URL_PATTERN =
  /^https:\/\/audio\.api\.streaming\.pubhub\.dk\/v1\/stream\/hls\/[\da-f]{8}-[\da-f]{4}-[\da-f]{4}-[\da-f]{4}-[\da-f]{12}\/playlist\.m3u8$/iu;
const HEADER_SELECTOR = '[data-cy="material-header-content"]';
const SERIES_SELECTOR = '[data-cy^="material-description-series"]';
const FIRST_NUMBER_PATTERN = /\d+/u;
const INVALID_FILENAME_CHARACTERS = /[<>:"/\\|?*\p{Cc}]+/gu;
export const EXTRACTION_TIMEOUT_MS = 10_000;

const createPageAccessError = () =>
  new ExtractionError("page-access", "The page could not be read.");
const createAmbiguousIdentifierError = () =>
  new ExtractionError(
    "ambiguous-identifier",
    "The current player could not be identified unambiguously."
  );

export const isValidAudiobookUrl = (url: string): boolean =>
  STREAM_URL_PATTERN.test(url);

const normalizeText = (value: string | null | undefined): string | null => {
  const text = value?.replaceAll(/\s+/gu, " ").trim();
  return text === undefined || text.length === 0 ? null : text;
};

const getVisibleText = (element: Element): string => {
  const { defaultView: view } = element.ownerDocument;
  if (!view) {
    return element.textContent ?? "";
  }

  const walker = element.ownerDocument.createTreeWalker(
    element,
    view.NodeFilter.SHOW_TEXT
  );
  const parts: string[] = [];
  let node = walker.nextNode();
  while (node !== null) {
    let parent = node.parentElement;
    let visible = true;
    while (parent !== null) {
      const style = view.getComputedStyle(parent);
      if (
        parent.hasAttribute("hidden") ||
        parent.getAttribute("aria-hidden") === "true" ||
        style.display === "none" ||
        style.visibility === "hidden" ||
        style.visibility === "collapse"
      ) {
        visible = false;
        break;
      }
      parent = parent.parentElement;
    }
    if (visible) {
      parts.push(node.textContent ?? "");
    }
    node = walker.nextNode();
  }
  return parts.join("");
};

export const extractAudiobookMetadata = (
  doc: Document,
  log: Logger = defaultLogger
): AudiobookMetadata => {
  try {
    const header = doc.querySelector(HEADER_SELECTOR);
    const seriesContainer = doc.querySelector(SERIES_SELECTOR);
    const series: AudiobookSeries | null = seriesContainer
      ? {
          name: normalizeText(seriesContainer.querySelector("a")?.textContent),
          number:
            FIRST_NUMBER_PATTERN.exec(getVisibleText(seriesContainer))?.[0] ??
            null,
        }
      : null;
    return {
      author: normalizeText(header?.querySelector("a")?.textContent),
      series,
      title: normalizeText(header?.querySelector("h1")?.textContent),
    };
  } catch (error: unknown) {
    log.error("metadata extraction failed", {
      error: error instanceof Error ? error : String(error),
      message: error instanceof Error ? error.message : undefined,
    });
    return { author: null, series: null, title: null };
  }
};

const sanitizeFilenamePart = (value: string | null): string | null => {
  if (value === null || value.length === 0) {
    return null;
  }
  const cleaned = value
    .replace(INVALID_FILENAME_CHARACTERS, " ")
    .replaceAll(/\s+/gu, " ")
    .trim()
    .replace(/[ .]+$/u, "");
  return cleaned.length === 0 ? null : cleaned;
};

export const buildFilename = (metadata: AudiobookMetadata): string => {
  const series = metadata.series
    ? [metadata.series.name, metadata.series.number]
        .map(sanitizeFilenamePart)
        .filter((part): part is string => part !== null)
        .join(" ") || null
    : null;
  const base = [
    sanitizeFilenamePart(metadata.author),
    series,
    sanitizeFilenamePart(metadata.title),
  ]
    .filter((part): part is string => part !== null)
    .join(" - ")
    .replace(/[ .]+$/u, "");
  return `${base.length === 0 ? "Audiobook" : base}.ts`;
};

export type SerializedValue =
  | undefined
  | string
  | number
  | boolean
  | null
  | SerializedValue[]
  | { readonly [key: string]: SerializedValue };

export type ExtractionMessage =
  | { readonly type: "result"; readonly data: AudiobookResult }
  | {
      readonly type: "error";
      readonly code: ExtractionErrorCode;
      readonly message: string;
    };

const EXTRACTION_ERROR_CODES: readonly ExtractionErrorCode[] = [
  "missing-button",
  "timeout",
  "invalid-identifier",
  "ambiguous-identifier",
  "page-access",
];

interface SerializedObject {
  readonly [key: string]: SerializedValue;
}

const isRecord = (input: SerializedValue): input is SerializedObject =>
  input instanceof Object &&
  !Array.isArray(input) &&
  Object.getPrototypeOf(input) === Object.prototype;

const isSerializedString = (input: SerializedValue): input is string =>
  Object.prototype.toString.call(input) === "[object String]";

const parseString = (input: SerializedValue): string | undefined =>
  isSerializedString(input) ? input : undefined;

const parseNullableString = (
  input: SerializedValue
): string | null | undefined => (input === null ? null : parseString(input));

export const parseAudiobookResult = (
  payload: SerializedValue
): AudiobookResult | null => {
  if (!isRecord(payload)) {
    return null;
  }
  if (
    !Object.hasOwn(payload, "title") ||
    !Object.hasOwn(payload, "author") ||
    !Object.hasOwn(payload, "filename") ||
    !Object.hasOwn(payload, "series") ||
    !Object.hasOwn(payload, "url")
  ) {
    return null;
  }
  const title = parseNullableString(payload.title);
  const author = parseNullableString(payload.author);
  const filename = parseString(payload.filename);
  const url = parseString(payload.url);
  const inputSeries = payload.series;
  if (
    title === undefined ||
    author === undefined ||
    filename === undefined ||
    url === undefined
  ) {
    return null;
  }

  let series: AudiobookSeries | null = null;
  if (inputSeries !== null) {
    if (!isRecord(inputSeries)) {
      return null;
    }
    const name = parseNullableString(inputSeries.name);
    const number = parseNullableString(inputSeries.number);
    if (name === undefined || number === undefined) {
      return null;
    }
    series = { name, number };
  }
  return { author, filename, series, title, url };
};

export const isExtractRequest = (payload: SerializedValue): boolean =>
  isRecord(payload) &&
  Object.hasOwn(payload, "type") &&
  parseString(payload.type) === "extract";

export const parseExtractionMessage = (
  payload: SerializedValue
): ExtractionMessage | null => {
  if (!isRecord(payload)) {
    return null;
  }
  const type = parseString(payload.type);
  if (type === "result") {
    const data = Object.hasOwn(payload, "data")
      ? parseAudiobookResult(payload.data)
      : null;
    return data ? { data, type } : null;
  }
  if (type === "error") {
    const inputCode = parseString(payload.code);
    const code = EXTRACTION_ERROR_CODES.find(
      (candidate) => candidate === inputCode
    );
    const message = parseString(payload.message);
    if (code === undefined || message === undefined || message.length === 0) {
      return null;
    }
    return { code, message, type };
  }
  return null;
};

export const isVisiblePlayerModal = (modal: Element, view: Window): boolean => {
  if (!modal.isConnected) {
    return false;
  }
  let current: Element | null = modal;
  while (current !== null) {
    const style = view.getComputedStyle(current);
    if (
      current.hasAttribute("hidden") ||
      current.getAttribute("aria-hidden") === "true" ||
      style.display === "none" ||
      style.visibility === "hidden" ||
      style.visibility === "collapse" ||
      style.opacity === "0"
    ) {
      return false;
    }
    current = current.parentElement;
  }
  return true;
};

const getPlayerModalIdentifier = (modal: Element): string | null =>
  /^modal-player-modal-(?<identifier>.+)$/iu.exec(modal.id)?.groups
    ?.identifier ?? null;

export const getValidPlayerModalIdentifier = (
  modal: Element
): string | null => {
  const identifier = getPlayerModalIdentifier(modal);
  if (identifier === null) {
    return null;
  }
  const uuid = identifier.slice(0, 36);
  const suffix = identifier.slice(36);
  if (
    !UUID_PATTERN.test(uuid) ||
    (suffix !== "" && (!suffix.startsWith("-") || suffix.length === 1))
  ) {
    return null;
  }
  return uuid;
};

export const hasValidPlayerModalIdentifier = (modal: Element): boolean =>
  getValidPlayerModalIdentifier(modal) !== null;

const logRejectedModalCandidate = (
  log: Logger,
  modal: Element,
  reason: "ambiguous" | "hidden" | "invalid-uuid" | "stale",
  visible: boolean
) => {
  const identifier = getPlayerModalIdentifier(modal);
  const uuid = getValidPlayerModalIdentifier(modal);
  const context = {
    id: modal.id,
    identifier,
    reason,
    uuid,
    visible,
  };
  if (reason === "ambiguous" || reason === "invalid-uuid") {
    log.warn("player modal candidate rejected", context);
  } else {
    log.debug("player modal candidate rejected", context);
  }
};

export const extractAudiobook = async (
  doc: Document,
  signal: AbortSignal,
  timeoutMs = EXTRACTION_TIMEOUT_MS,
  permanentlyStaleModals: ReadonlySet<Element> = new Set(),
  log: Logger = defaultLogger
): Promise<AudiobookResult> => {
  const { promise, reject, resolve } = Promise.withResolvers<AudiobookResult>();
  let deadlineTimer: number | undefined;
  let observer: MutationObserver | undefined;
  let settled = false;
  const invalidCandidateIds = new Set<string>();
  let onAbort: () => void = () => {
    signal.throwIfAborted();
  };
  const view = doc.defaultView;

  const cleanup = () => {
    if (view !== null && deadlineTimer !== undefined) {
      view.clearTimeout(deadlineTimer);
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
  const succeed = (result: AudiobookResult) => {
    if (settled) {
      return;
    }
    settled = true;
    cleanup();
    resolve(result);
  };
  onAbort = () => {
    log.warn("extraction aborted", { reason: "signal-aborted" });
    fail(new ExtractionError("page-access", "Page access was cancelled."));
  };

  if (signal.aborted) {
    log.warn("extraction aborted", { reason: "already-aborted" });
    fail(new ExtractionError("page-access", "Page access was cancelled."));
    return await promise;
  }
  if (view === null || view.MutationObserver === undefined) {
    fail(new ExtractionError("page-access", "The page could not be read."));
    return await promise;
  }

  const resolveModal = (
    modal: Element,
    identifier: string,
    candidateCount: number
  ) => {
    const modalId = modal.id;
    log.debug("player modal candidate accepted", {
      candidateCount,
      id: modalId,
      identifier,
      uuid: identifier,
      visible: true,
    });
    const metadata = extractAudiobookMetadata(doc, log);
    const result: AudiobookResult = {
      ...metadata,
      filename: buildFilename(metadata),
      url: `https://audio.api.streaming.pubhub.dk/v1/stream/hls/${identifier}/playlist.m3u8`,
    };
    log.info("player stream extracted", {
      filename: result.filename,
      identifier,
      metadata,
      modalId,
      url: result.url,
      uuid: identifier,
    });
    succeed(result);
  };

  try {
    const button = doc.querySelector<HTMLButtonElement>(
      '[data-cy="material-header-buttons-online-internal-player"]'
    );
    if (button === null) {
      log.warn("player button not found", {
        buttonFound: false,
        reason: "missing-button",
      });
      fail(
        new ExtractionError(
          "missing-button",
          "No audiobook player button found on this page."
        )
      );
      return await promise;
    }

    const existingModals = [...doc.querySelectorAll(MODAL_SELECTOR)];
    const existingModalSet = new Set([
      ...existingModals,
      ...permanentlyStaleModals,
    ]);
    for (const modal of existingModalSet) {
      logRejectedModalCandidate(
        log,
        modal,
        "stale",
        isVisiblePlayerModal(modal, view)
      );
    }
    log.debug("player button found", { buttonFound: true });
    const inspectNewModals = () => {
      try {
        const candidates = [...doc.querySelectorAll(MODAL_SELECTOR)];
        const staleModals = candidates.filter((modal) =>
          existingModalSet.has(modal)
        );
        for (const modal of staleModals) {
          logRejectedModalCandidate(
            log,
            modal,
            "stale",
            isVisiblePlayerModal(modal, view)
          );
        }
        const newModals = candidates.filter(
          (modal) => !existingModalSet.has(modal)
        );
        const visibleNewModals: Element[] = [];
        for (const modal of newModals) {
          const visible = isVisiblePlayerModal(modal, view);
          if (visible) {
            visibleNewModals.push(modal);
          } else {
            logRejectedModalCandidate(log, modal, "hidden", visible);
          }
        }
        const candidatesByIdentifier = new Map<string, Element[]>();
        for (const modal of visibleNewModals) {
          const identifier = getValidPlayerModalIdentifier(modal);
          if (identifier === null) {
            invalidCandidateIds.add(modal.id);
            logRejectedModalCandidate(log, modal, "invalid-uuid", true);
            continue;
          }
          const matchingModals = candidatesByIdentifier.get(identifier) ?? [];
          matchingModals.push(modal);
          candidatesByIdentifier.set(identifier, matchingModals);
        }
        if (candidatesByIdentifier.size > 1) {
          for (const modals of candidatesByIdentifier.values()) {
            for (const modal of modals) {
              logRejectedModalCandidate(log, modal, "ambiguous", true);
            }
          }
          log.warn("player modal candidates rejected", {
            candidateCount: visibleNewModals.length,
            identifiers: [...candidatesByIdentifier.keys()],
            ids: visibleNewModals.map((modal) => modal.id),
            reason: "ambiguous",
          });
          fail(createAmbiguousIdentifierError());
          return;
        }
        const [identifier, matchingCandidates] =
          candidatesByIdentifier.entries().next().value ?? [];
        if (identifier !== undefined && matchingCandidates !== undefined) {
          // Live helsbib.dk inserts duplicate modal elements with the same id
          // (see docs/verification.md); choose the first in document order.
          const [matchingCandidate] = matchingCandidates;
          if (matchingCandidate) {
            resolveModal(
              matchingCandidate,
              identifier,
              matchingCandidates.length
            );
          }
        }
      } catch (error: unknown) {
        log.error("player modal inspection failed", {
          error: error instanceof Error ? error : String(error),
          message: error instanceof Error ? error.message : undefined,
          reason: "page-access",
          tabUrl: doc.location.href,
        });
        fail(createPageAccessError());
      }
    };

    observer = new view.MutationObserver(inspectNewModals);
    observer.observe(doc.documentElement, {
      attributeFilter: ["aria-hidden", "class", "hidden", "id", "style"],
      attributes: true,
      childList: true,
      subtree: true,
    });
    signal.addEventListener("abort", onAbort, { once: true });
    deadlineTimer = view.setTimeout(() => {
      const invalidIds = [...invalidCandidateIds];
      const code = invalidIds.length > 0 ? "invalid-identifier" : "timeout";
      log.warn("player activation timed out", {
        invalidCandidateIds: invalidIds,
        reason: code,
        timeoutMs,
      });
      fail(
        new ExtractionError(
          code,
          code === "invalid-identifier"
            ? "The stream identifier could not be extracted."
            : "The player did not open within 10 seconds. Check whether it opened and whether sign-in is required."
        )
      );
    }, timeoutMs);

    let dispatchedEventCount = 0;
    for (const type of ["mousedown", "mouseup", "click"] as const) {
      if (signal.aborted) {
        onAbort();
        break;
      }
      button.dispatchEvent(
        new view.MouseEvent(type, { bubbles: true, cancelable: true, view })
      );
      dispatchedEventCount += 1;
    }
    if (dispatchedEventCount > 0) {
      log.debug("player activation click sequence dispatched", {
        eventCount: dispatchedEventCount,
      });
    }
    inspectNewModals();
  } catch (error: unknown) {
    log.error("player activation setup failed", {
      error: error instanceof Error ? error : String(error),
      message: error instanceof Error ? error.message : undefined,
      reason: "page-access",
      tabUrl: doc.location.href,
    });
    fail(createPageAccessError());
  }
  return await promise;
};
