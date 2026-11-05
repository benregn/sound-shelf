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
  readonly coverUrl: string | null;
  readonly sourcePageUrl: string;
  readonly url: string;
}

const MODAL_SELECTOR = '[id^="modal-player-modal-"]';
export const normalizePlayerModalUrl = (href: string): string => {
  const url = new URL(href);
  url.searchParams.delete("modal");
  url.searchParams.sort();
  const search = url.searchParams.toString();
  return `${url.origin}${url.pathname}${search ? `?${search}` : ""}${url.hash}`;
};

const UUID_PATTERN =
  /^[\da-f]{8}-[\da-f]{4}-[\da-f]{4}-[\da-f]{4}-[\da-f]{12}$/iu;
const STREAM_URL_PATTERN =
  /^https:\/\/audio\.api\.streaming\.pubhub\.dk\/v1\/stream\/hls\/[\da-f]{8}-[\da-f]{4}-[\da-f]{4}-[\da-f]{4}-[\da-f]{12}\/playlist\.m3u8$/iu;
const HEADER_SELECTOR = '[data-cy="material-header-content"]';
const PLAYER_BUTTON_SELECTOR =
  '[data-cy="material-header-buttons-online-internal-player"]';
const SERIES_SELECTOR = '[data-cy^="material-description-series"]';
// The current material's cover, verified on an authorized representative page:
// one img.cover__img inside .material-header__cover, sibling to the
// material-header__content identity region. Other cover__img elements belong
// to editions and recommendations outside that container.
const COVER_SELECTOR = ".material-header__cover img.cover__img";
const FIRST_NUMBER_PATTERN = /\d+/u;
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
      stage: "metadata-extraction",
      thrownKind: error instanceof Error ? "error-object" : "non-error-value",
    });
    return { author: null, series: null, title: null };
  }
};

export const extractCoverUrl = (
  doc: Document,
  sourcePageUrl: string,
  log: Logger = defaultLogger
): string | null => {
  const reject = (reason: string): null => {
    log.debug("cover extraction found no unambiguous cover", {
      reason,
      stage: "cover-extraction",
    });
    return null;
  };
  try {
    const candidates = new Set<string>();
    for (const image of doc.querySelectorAll(COVER_SELECTOR)) {
      const value = image.getAttribute("src")?.trim() ?? "";
      if (value.length === 0) {
        return reject("empty-candidate");
      }
      let resolved: URL;
      try {
        resolved = new URL(value, sourcePageUrl);
      } catch {
        return reject("malformed-candidate");
      }
      const hasWebOrigin =
        (resolved.protocol === "https:" || resolved.protocol === "http:") &&
        resolved.hostname.length > 0;
      if (
        !hasWebOrigin ||
        resolved.username.length > 0 ||
        resolved.password.length > 0
      ) {
        return reject("malformed-candidate");
      }
      candidates.add(resolved.href);
    }
    if (candidates.size === 0) {
      return reject("no-candidates");
    }
    if (candidates.size > 1) {
      return reject("ambiguous-candidates");
    }
    return [...candidates][0] ?? null;
  } catch {
    return reject("query-failed");
  }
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
    !Object.hasOwn(payload, "series") ||
    !Object.hasOwn(payload, "url") ||
    !Object.hasOwn(payload, "sourcePageUrl") ||
    !Object.hasOwn(payload, "coverUrl")
  ) {
    return null;
  }
  const title = parseNullableString(payload.title);
  const author = parseNullableString(payload.author);
  const url = parseString(payload.url);
  const sourcePageUrl = parseString(payload.sourcePageUrl);
  const coverUrl = parseNullableString(payload.coverUrl);
  const inputSeries = payload.series;
  if (
    title === undefined ||
    author === undefined ||
    url === undefined ||
    sourcePageUrl === undefined ||
    coverUrl === undefined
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
  return { author, coverUrl, series, sourcePageUrl, title, url };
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
  return uuid.toLowerCase();
};

export const hasValidPlayerModalIdentifier = (modal: Element): boolean =>
  getValidPlayerModalIdentifier(modal) !== null;

interface PlayerModalCandidate {
  readonly id: string;
  readonly kind: "candidate" | "malformed";
  readonly modal: Element;
  readonly suffix: string | null;
  readonly uuid: string | null;
  readonly visible: boolean;
}

const censusPlayerModals = (
  doc: Document,
  view: Window
): PlayerModalCandidate[] =>
  [...doc.querySelectorAll(MODAL_SELECTOR)].map((modal) => {
    const identifier = getPlayerModalIdentifier(modal);
    const uuid = getValidPlayerModalIdentifier(modal);
    const suffix = identifier?.slice(36) ?? "";
    return {
      id: modal.id,
      kind: uuid === null ? "malformed" : "candidate",
      modal,
      suffix: uuid === null || suffix.length === 0 ? null : suffix,
      uuid,
      visible: isVisiblePlayerModal(modal, view),
    };
  });

const groupVisibleCandidates = (
  census: PlayerModalCandidate[],
  excluded: ReadonlySet<Element> = new Set()
): Map<string, Element[]> => {
  const groups = new Map<string, Element[]>();
  for (const candidate of census) {
    if (
      candidate.kind !== "candidate" ||
      !candidate.visible ||
      excluded.has(candidate.modal) ||
      candidate.uuid === null
    ) {
      continue;
    }
    const group = groups.get(candidate.uuid) ?? [];
    group.push(candidate.modal);
    groups.set(candidate.uuid, group);
  }
  return groups;
};

const countPrefixMatches = (node: Node): number => {
  if (!(node instanceof Element)) {
    return 0;
  }
  return (
    (node.matches(MODAL_SELECTOR) ? 1 : 0) +
    node.querySelectorAll(MODAL_SELECTOR).length
  );
};

interface CandidateSelection {
  readonly ambiguous: boolean;
  readonly candidates: Element[];
  readonly census: PlayerModalCandidate[];
  readonly selected: Element | undefined;
}

const selectCurrentCandidate = (
  doc: Document,
  view: Window,
  identifier: string,
  excluded: ReadonlySet<Element>
): CandidateSelection => {
  const census = censusPlayerModals(doc, view);
  const groups = groupVisibleCandidates(census, excluded);
  if (groups.size > 1) {
    return {
      ambiguous: true,
      candidates: [...groups.values()].flat(),
      census,
      selected: undefined,
    };
  }
  const candidates = groups.get(identifier) ?? [];
  const [selected] = candidates;
  if (
    selected === undefined ||
    getValidPlayerModalIdentifier(selected) !== identifier
  ) {
    return { ambiguous: false, candidates, census, selected: undefined };
  }
  return { ambiguous: false, candidates, census, selected };
};

interface InitialCandidateDecision {
  readonly ambiguous: boolean;
  readonly candidates: Element[];
  readonly identifier: string | null;
}

const getInitialCandidateDecision = (
  census: PlayerModalCandidate[]
): InitialCandidateDecision => {
  const groups = groupVisibleCandidates(census);
  if (groups.size > 1) {
    return { ambiguous: true, candidates: [], identifier: null };
  }
  const firstGroup = groups.entries().next().value;
  return firstGroup === undefined
    ? { ambiguous: false, candidates: [], identifier: null }
    : {
        ambiguous: false,
        candidates: firstGroup[1],
        identifier: firstGroup[0],
      };
};

const collectVisibleCandidates = (
  census: PlayerModalCandidate[],
  excluded: ReadonlySet<Element>,
  invalidCandidateIds: Set<string>
): Map<string, Element[]> => {
  for (const candidate of census) {
    if (candidate.kind === "malformed" && candidate.visible) {
      invalidCandidateIds.add(candidate.id);
    }
  }
  return groupVisibleCandidates(census, excluded);
};

const dispatchClickSequence = (
  button: HTMLButtonElement,
  view: Window & typeof globalThis,
  signal: AbortSignal,
  anchorsUnchanged: () => boolean,
  onDispatch: () => void
): { accepted: boolean; type: string }[] => {
  const results: { accepted: boolean; type: string }[] = [];
  for (const type of ["mousedown", "mouseup", "click"] as const) {
    if (signal.aborted || !anchorsUnchanged()) {
      break;
    }
    if (results.length === 0) {
      onDispatch();
    }
    results.push({
      accepted: button.dispatchEvent(
        new view.MouseEvent(type, { bubbles: true, cancelable: true, view })
      ),
      type,
    });
  }
  return results;
};

let extractionSequence = 0;

export const extractAudiobook = async (
  doc: Document,
  signal: AbortSignal,
  timeoutMs = EXTRACTION_TIMEOUT_MS,
  _permanentlyStaleModals: ReadonlySet<Element> = new Set(),
  log: Logger = defaultLogger,
  onActivationDispatched?: () => void
): Promise<AudiobookResult> => {
  const { promise, reject, resolve } = Promise.withResolvers<AudiobookResult>();
  extractionSequence += 1;
  const correlationId = extractionSequence;
  const startedAt = Date.now();
  let deadlineTimer: number | undefined;
  let observer: MutationObserver | undefined;
  let settled = false;
  let dispatchBegan = false;
  let stage = "preflight";
  const invalidCandidateIds = new Set<string>();
  const mutationSummary = { insertions: 0, removals: 0 };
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
    log.debug("player activation cleanup complete", {
      correlationId,
      elapsedMs: Date.now() - startedAt,
    });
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
    log.warn("extraction aborted", { correlationId, reason: "signal-aborted" });
    fail(new ExtractionError("page-access", "Page access was cancelled."));
  };

  if (signal.aborted) {
    log.warn("extraction aborted", {
      correlationId,
      reason: "already-aborted",
    });
    fail(new ExtractionError("page-access", "Page access was cancelled."));
    return await promise;
  }
  if (view === null || view.MutationObserver === undefined) {
    fail(new ExtractionError("page-access", "The page could not be read."));
    return await promise;
  }

  let selectedButton: HTMLButtonElement | null = null;
  let initialUrl = "";
  let initialHeader: Element | null = null;
  let initialHeaderText: string | null = null;
  let baselineCandidates = new Set<Element>();

  const getCensus = () => censusPlayerModals(doc, view);
  const logCensus = (
    phase: string,
    census: PlayerModalCandidate[],
    excludedCandidates: ReadonlySet<Element> = new Set()
  ) => {
    const eligibleCandidates = census.filter(
      ({ kind, modal, visible }) =>
        kind === "candidate" && visible && !excludedCandidates.has(modal)
    );
    log.debug("player modal census", {
      candidateCount: census.filter(({ kind }) => kind === "candidate").length,
      candidates: census.map(({ id, kind, suffix, uuid, visible }) => ({
        id,
        kind,
        suffix,
        uuid,
        visible,
      })),
      correlationId,
      eligibleCandidateCount: eligibleCandidates.length,
      eligibleUuids: [...new Set(eligibleCandidates.map(({ uuid }) => uuid))],
      excludedBaselineCandidateCount: census.filter(
        ({ kind, modal }) =>
          kind === "candidate" && excludedCandidates.has(modal)
      ).length,
      malformedCount: census.filter(({ kind }) => kind === "malformed").length,
      phase,
      rawMatches: census.length,
    });
  };
  const anchorsUnchanged = () => {
    const currentUrl = doc.location.href;
    const currentNormalizedUrl = normalizePlayerModalUrl(currentUrl);
    const initialNormalizedUrl = normalizePlayerModalUrl(initialUrl);
    const currentButton = doc.querySelector<HTMLButtonElement>(
      PLAYER_BUTTON_SELECTOR
    );
    const currentHeader = doc.querySelector(HEADER_SELECTOR);
    const currentHeaderText =
      currentHeader?.textContent?.replaceAll(/\s+/gu, " ").trim() ?? null;
    const checks = [
      {
        check: "url-changed",
        passed: currentNormalizedUrl === initialNormalizedUrl,
      },
      {
        check: "button-missing",
        passed: currentButton !== null && currentButton.isConnected,
      },
      {
        check: "header-missing",
        passed: currentHeader !== null,
      },
      {
        check: "header-text-changed",
        passed: currentHeaderText === initialHeaderText,
      },
    ];
    for (const { check, passed } of checks) {
      if (!passed) {
        log.warn("player activation anchor check failed", {
          check,
          correlationId,
        });
      }
    }
    return checks.every(({ passed }) => passed);
  };

  const logRevalidationFailure = (
    winningUuid: string,
    reason: string,
    census: PlayerModalCandidate[]
  ) => {
    log.warn("player modal revalidation failed", {
      candidateCount: census.filter(({ kind }) => kind === "candidate").length,
      candidates: census.map(({ id, kind, suffix, uuid, visible }) => ({
        id,
        kind,
        suffix,
        uuid,
        visible,
      })),
      correlationId,
      malformedCount: census.filter(({ kind }) => kind === "malformed").length,
      rawMatches: census.length,
      reason,
      winningUuid,
    });
  };

  const resolveModal = (
    selectedUuid: string,
    source: "activated" | "already-open",
    previousCandidateCount: number
  ) => {
    stage = "revalidate";
    const excludedCandidates =
      source === "activated" ? baselineCandidates : new Set<Element>();
    const current = selectCurrentCandidate(
      doc,
      view,
      selectedUuid,
      excludedCandidates
    );
    if (signal.aborted) {
      logRevalidationFailure(selectedUuid, "aborted", current.census);
      fail(createPageAccessError());
      return;
    }
    if (!anchorsUnchanged()) {
      logRevalidationFailure(selectedUuid, "anchor-mismatch", current.census);
      fail(createPageAccessError());
      return;
    }
    if (current.selected === undefined) {
      logRevalidationFailure(
        selectedUuid,
        current.ambiguous ? "ambiguous-at-revalidation" : "census-mismatch",
        current.census
      );
      fail(
        current.ambiguous
          ? createAmbiguousIdentifierError()
          : createPageAccessError()
      );
      return;
    }
    stage = "metadata-extraction";
    const metadata = extractAudiobookMetadata(doc, log);
    const sourcePageUrl = normalizePlayerModalUrl(initialUrl);
    const coverUrl = extractCoverUrl(doc, sourcePageUrl, log);
    const result: AudiobookResult = {
      ...metadata,
      coverUrl,
      sourcePageUrl,
      url: `https://audio.api.streaming.pubhub.dk/v1/stream/hls/${selectedUuid}/playlist.m3u8`,
    };
    // Re-census immediately before delivery; never publish a snapshot UUID.
    stage = "revalidate";
    const final = selectCurrentCandidate(
      doc,
      view,
      selectedUuid,
      excludedCandidates
    );
    if (signal.aborted) {
      logRevalidationFailure(selectedUuid, "aborted", final.census);
      fail(createPageAccessError());
      return;
    }
    if (!anchorsUnchanged()) {
      logRevalidationFailure(selectedUuid, "anchor-mismatch", final.census);
      fail(createPageAccessError());
      return;
    }
    if (final.selected === undefined) {
      logRevalidationFailure(
        selectedUuid,
        final.ambiguous ? "ambiguous-at-revalidation" : "census-mismatch",
        final.census
      );
      fail(
        final.ambiguous
          ? createAmbiguousIdentifierError()
          : createPageAccessError()
      );
      return;
    }
    const currentModal = final.selected;
    log.debug("player modal candidate accepted", {
      candidateCount: Math.max(previousCandidateCount, final.candidates.length),
      id: currentModal.id,
      identifier: selectedUuid,
      uuid: selectedUuid,
      visible: true,
    });
    log.info("player stream extracted", {
      correlationId,
      identifier: selectedUuid,
      modalId: currentModal.id,
      source,
      uuid: selectedUuid,
    });
    stage = "resolution-census";
    log.debug("player modal resolution census", {
      candidateIds: final.candidates.map((candidate) => candidate.id),
      correlationId,
      winningUuid: selectedUuid,
    });
    succeed(result);
  };

  try {
    stage = "initial-page-snapshot";
    initialUrl = doc.location.href;
    const buttons = [
      ...doc.querySelectorAll<HTMLButtonElement>(PLAYER_BUTTON_SELECTOR),
    ];
    selectedButton = buttons[0] ?? null;
    if (selectedButton === null) {
      log.warn("player button not found", {
        buttonFound: false,
        correlationId,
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
    initialHeader = doc.querySelector(HEADER_SELECTOR);
    initialHeaderText =
      initialHeader?.textContent?.replaceAll(/\s+/gu, " ").trim() ?? null;
    log.debug("player button found", { buttonFound: true });

    stage = "initial-census";
    const initialCensus = getCensus();
    logCensus("initial", initialCensus);
    const initialDecision = getInitialCandidateDecision(initialCensus);
    if (initialDecision.ambiguous) {
      log.warn("player modal candidates rejected", {
        correlationId,
        identifiers: [...groupVisibleCandidates(initialCensus).keys()],
        reason: "ambiguous",
      });
      fail(createAmbiguousIdentifierError());
      return await promise;
    }
    if (initialDecision.identifier !== null) {
      log.debug("player activation click sequence dispatched", {
        eventCount: 0,
        source: "already-open",
      });
      resolveModal(
        initialDecision.identifier,
        "already-open",
        initialDecision.candidates.length
      );
      return await promise;
    }

    baselineCandidates = new Set(
      initialCensus
        .filter(({ kind }) => kind === "candidate")
        .map(({ modal }) => modal)
    );
    collectVisibleCandidates(
      initialCensus,
      baselineCandidates,
      invalidCandidateIds
    );
    const allButtons = buttons.map((button) => ({
      ariaDisabled: button.getAttribute("aria-disabled"),
      connected: button.isConnected,
      disabled: button.disabled,
      id: button.id,
      visible: isVisiblePlayerModal(button, view),
    }));
    log.info("player activation dispatching", {
      allButtons,
      correlationId,
      documentHasFocus: doc.hasFocus(),
      documentReadyState: doc.readyState,
      eligibleCandidateCount: 0,
      matchingButtonCount: buttons.length,
      rawPrefixMatchCount: initialCensus.length,
      selectedButton: {
        ariaDisabled: selectedButton.getAttribute("aria-disabled"),
        connected: selectedButton.isConnected,
        disabled: selectedButton.disabled,
        id: selectedButton.id,
        visible: isVisiblePlayerModal(selectedButton, view),
      },
    });

    const recordMutations = (records: MutationRecord[]) => {
      for (const record of records) {
        if (record.type === "childList") {
          for (const node of record.addedNodes) {
            mutationSummary.insertions += countPrefixMatches(node);
          }
          for (const node of record.removedNodes) {
            mutationSummary.removals += countPrefixMatches(node);
          }
        } else if (
          record.type === "attributes" &&
          record.attributeName === "id" &&
          record.target instanceof Element
        ) {
          const hadPrefix =
            record.oldValue?.startsWith("modal-player-modal-") ?? false;
          const hasPrefix = record.target.matches(MODAL_SELECTOR);
          if (hasPrefix && !hadPrefix) {
            mutationSummary.insertions += 1;
          } else if (hadPrefix && !hasPrefix) {
            mutationSummary.removals += 1;
          }
        }
      }
    };
    const inspect = (
      records: MutationRecord[] = [],
      inspectionStage = "post-dispatch-census"
    ) => {
      stage = inspectionStage;
      try {
        recordMutations(records);
        const census = getCensus();
        logCensus("wait", census, baselineCandidates);
        const groups = collectVisibleCandidates(
          census,
          baselineCandidates,
          invalidCandidateIds
        );
        if (groups.size > 1) {
          log.warn("player modal candidates rejected", {
            correlationId,
            identifiers: [...groups.keys()],
            reason: "ambiguous",
          });
          fail(createAmbiguousIdentifierError());
          return;
        }
        if (groups.size === 1) {
          const [identifier, candidates] = groups.entries().next().value ?? [];
          if (identifier !== undefined && candidates !== undefined) {
            resolveModal(identifier, "activated", candidates.length);
          }
        }
      } catch (error: unknown) {
        log.error("player modal inspection failed", {
          correlationId,
          reason: "page-access",
          stage,
          thrownKind:
            error instanceof Error ? "error-object" : "non-error-value",
        });
        fail(createPageAccessError());
      }
    };

    stage = "observer-setup";
    observer = new view.MutationObserver((records) => {
      inspect(records, "observer-census");
    });
    observer.observe(doc.documentElement, {
      attributeFilter: ["aria-hidden", "class", "hidden", "id", "style"],
      attributeOldValue: true,
      attributes: true,
      childList: true,
      subtree: true,
    });
    signal.addEventListener("abort", onAbort, { once: true });
    stage = "deadline-setup";
    deadlineTimer = view.setTimeout(() => {
      stage = "deadline-census";
      try {
        recordMutations(observer?.takeRecords() ?? []);
        const finalCensus = getCensus();
        logCensus("deadline", finalCensus, baselineCandidates);
        collectVisibleCandidates(
          finalCensus,
          baselineCandidates,
          invalidCandidateIds
        );
        const code =
          invalidCandidateIds.size > 0 ? "invalid-identifier" : "timeout";
        log.warn("player activation timed out", {
          correlationId,
          dispatchBegan,
          elapsedMs: Date.now() - startedAt,
          invalidCandidateIds: [...invalidCandidateIds],
          mutationSummary,
          rawPrefixMatchCount: finalCensus.length,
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
      } catch (error: unknown) {
        log.error("player activation deadline inspection failed", {
          correlationId,
          stage,
          thrownKind:
            error instanceof Error ? "error-object" : "non-error-value",
        });
        fail(createPageAccessError());
      }
    }, timeoutMs);

    stage = "dispatch";
    const dispatchResults = dispatchClickSequence(
      selectedButton,
      view,
      signal,
      anchorsUnchanged,
      () => {
        dispatchBegan = true;
        onActivationDispatched?.();
      }
    );
    if (dispatchResults.length === 0) {
      if (signal.aborted) {
        onAbort();
      } else {
        fail(createPageAccessError());
      }
    }
    log.debug("player activation click sequence dispatched", {
      eventCount: dispatchResults.length,
    });
    log.info("player activation dispatch outcomes", {
      correlationId,
      dispatchResults,
      selectedButtonConnectedAfterDispatch: selectedButton.isConnected,
    });
    inspect([], "post-dispatch-census");
  } catch (error: unknown) {
    if (settled) {
      return await promise;
    }
    log.error("player activation setup failed", {
      correlationId,
      reason: "page-access",
      stage,
      thrownKind: error instanceof Error ? "error-object" : "non-error-value",
    });
    fail(createPageAccessError());
  }
  return await promise;
};
