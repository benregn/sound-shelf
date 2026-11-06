import type { SerializedValue } from "./audiobook";
import { backendApiEndpoint } from "./backend-origin";
import type { BackendOriginParse } from "./backend-origin";
import { logger as defaultLogger } from "./log";
import type { Logger } from "./log";

export const SUBMIT_IMPORT_TIMEOUT_MS = 15_000;

export interface ImportSubmission {
  readonly author: string;
  readonly coverUrl: string;
  readonly playlistUrl: string;
  readonly sourcePageUrl: string;
  readonly series: string;
  readonly title: string;
}

export type ImportFieldKey =
  | "author"
  | "coverUrl"
  | "playlist"
  | "sourcePageUrl"
  | "series"
  | "title";

export type ImportRejectReason = "forbidden" | "refused" | "validation";

export type ImportUncertainReason =
  | "server-error"
  | "timeout"
  | "unreachable"
  | "unrecognized";

export type SubmitImportOutcome =
  | { readonly id: string; readonly itemUrl: string; readonly kind: "accepted" }
  | { readonly kind: "invalid-input" }
  | {
      readonly fields: readonly ImportFieldKey[];
      readonly kind: "rejected";
      readonly reason: ImportRejectReason;
    }
  | { readonly kind: "unconfigured" }
  | { readonly kind: "uncertain"; readonly reason: ImportUncertainReason };

const JSON_API_MEDIA_TYPE = "application/vnd.api+json";

// The backend creates UUIDv7 identities; only the canonical lowercase form
// with RFC variant bits is accepted.
const UUIDV7_PATTERN =
  /^[0-9a-f]{8}-[0-9a-f]{4}-7[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/u;

const FIELD_POINTERS = new Map<string, ImportFieldKey>([
  ["/data/attributes/author", "author"],
  ["/data/attributes/cover_image_url", "coverUrl"],
  ["/data/attributes/playlist_url", "playlist"],
  ["/data/attributes/series", "series"],
  ["/data/attributes/source_url", "sourcePageUrl"],
  ["/data/attributes/title", "title"],
]);

interface JsonObject {
  readonly [key: string]: SerializedValue;
}

// Tag checks are used because the fetch implementation may parse the body
// in another realm, where `instanceof Object` would fail.
const objectTag = (value: SerializedValue): string =>
  Object.prototype.toString.call(value);

const isRecord = (value: SerializedValue): value is JsonObject =>
  objectTag(value) === "[object Object]";

const isSerializedString = (input: SerializedValue): input is string =>
  objectTag(input) === "[object String]";

const isPlainJsonObject = (value: unknown): value is JsonObject =>
  Object.prototype.toString.call(value) === "[object Object]";

const JSON_PRIMITIVE_TAGS: ReadonlySet<string> = new Set([
  "[object Boolean]",
  "[object Number]",
  "[object String]",
]);

// response.json() can only produce JSON values; this boundary guard keeps
// the serialized union honest even if a proxy returns an exotic body.
const isJsonValue = (value: unknown): value is SerializedValue => {
  if (
    value === null ||
    JSON_PRIMITIVE_TAGS.has(Object.prototype.toString.call(value))
  ) {
    return true;
  }
  if (Array.isArray(value)) {
    return value.every(isJsonValue);
  }
  return isPlainJsonObject(value) && Object.values(value).every(isJsonValue);
};

const hasJsonApiMediaType = (response: Response): boolean => {
  const contentType = response.headers.get("content-type");
  return (
    contentType !== null &&
    contentType.split(";")[0]?.trim().toLowerCase() === JSON_API_MEDIA_TYPE
  );
};

const readJson = async (
  response: Response
): Promise<SerializedValue | undefined> => {
  try {
    const body: unknown = await response.json();
    return isJsonValue(body) ? body : undefined;
  } catch {
    return undefined;
  }
};

const optionalAttribute = (value: string): string | null => {
  const trimmed = value.trim();
  return trimmed === "" ? null : trimmed;
};

// Anything unexpected about a 201 is uncertain acceptance, never success and
// never a definite rejection: the import may already have committed.
const parseAcceptance = async (
  response: Response,
  origin: string
): Promise<SubmitImportOutcome> => {
  const uncertain: SubmitImportOutcome = {
    kind: "uncertain",
    reason: "unrecognized",
  };
  if (!hasJsonApiMediaType(response)) {
    return uncertain;
  }
  const body = await readJson(response);
  if (!isRecord(body) || Object.hasOwn(body, "errors")) {
    return uncertain;
  }
  const { data } = body;
  if (!isRecord(data) || data.type !== "audiobooks") {
    return uncertain;
  }
  const { id } = data;
  if (!isSerializedString(id) || !UUIDV7_PATTERN.test(id)) {
    return uncertain;
  }
  const { attributes } = data;
  if (!isRecord(attributes) || attributes.state !== "processing") {
    return uncertain;
  }
  const { web_path: webPath } = attributes;
  if (!isSerializedString(webPath) || webPath !== `/audiobooks/${id}`) {
    return uncertain;
  }
  const itemUrl = new URL(webPath, origin);
  if (itemUrl.origin !== new URL(origin).origin) {
    return uncertain;
  }
  return { id, itemUrl: itemUrl.href, kind: "accepted" };
};

// Only native JSON:API error documents yield field feedback; another body on
// a 400/422 is a definite but unclassified refusal.
const parseFieldRejection = async (
  response: Response
): Promise<SubmitImportOutcome> => {
  const refused: SubmitImportOutcome = {
    fields: [],
    kind: "rejected",
    reason: "refused",
  };
  if (!hasJsonApiMediaType(response)) {
    return refused;
  }
  const body = await readJson(response);
  if (!isRecord(body) || !Array.isArray(body.errors)) {
    return refused;
  }
  const fields = new Set<ImportFieldKey>();
  for (const entry of body.errors) {
    if (!isRecord(entry) || !isRecord(entry.source)) {
      continue;
    }
    const { pointer } = entry.source;
    if (isSerializedString(pointer)) {
      const key = FIELD_POINTERS.get(pointer);
      if (key !== undefined) {
        fields.add(key);
      }
    }
  }
  return {
    fields: [...fields].toSorted(),
    kind: "rejected",
    reason: "validation",
  };
};

const logOutcome = (outcome: SubmitImportOutcome, log: Logger): void => {
  if (outcome.kind === "accepted") {
    log.info("import submission accepted");
    return;
  }
  log.warn("import submission outcome", {
    kind: outcome.kind,
    reason: "reason" in outcome ? outcome.reason : outcome.kind,
  });
};

/**
 * Sends one approved import to the configured backend. This is the only
 * extension-owned backend request: it is issued solely from an explicit
 * approval, carries no credentials, and is never retried automatically. A
 * transport failure, timeout, or unverifiable response does not prove that
 * no import was created, so those outcomes are reported as uncertain.
 */
export const submitImport = async (
  config: BackendOriginParse,
  input: ImportSubmission,
  log: Logger = defaultLogger
): Promise<SubmitImportOutcome> => {
  if (config.kind !== "origin") {
    return { kind: "unconfigured" };
  }
  if (input.title.trim() === "" || input.author.trim() === "") {
    return { kind: "invalid-input" };
  }

  const controller = new AbortController();
  const timer = setTimeout(() => {
    controller.abort();
  }, SUBMIT_IMPORT_TIMEOUT_MS);
  try {
    const response = await fetch(backendApiEndpoint(config.origin), {
      body: JSON.stringify({
        data: {
          attributes: {
            author: input.author.trim(),
            cover_image_url: optionalAttribute(input.coverUrl),
            playlist_url: input.playlistUrl,
            series: optionalAttribute(input.series),
            source_url: optionalAttribute(input.sourcePageUrl),
            title: input.title.trim(),
          },
          type: "audiobooks",
        },
      }),
      credentials: "omit",
      headers: {
        Accept: JSON_API_MEDIA_TYPE,
        "Content-Type": JSON_API_MEDIA_TYPE,
        "X-Sound-Shelf-Client": "extension",
      },
      method: "POST",
      redirect: "error",
      referrerPolicy: "no-referrer",
      signal: controller.signal,
    });
    // The timeout intentionally still runs while the body is read and
    // validated; an abort mid-read means acceptance could not be confirmed.
    let outcome: SubmitImportOutcome;
    if (response.status === 201) {
      outcome = await parseAcceptance(response, config.origin);
    } else if (response.status === 400 || response.status === 422) {
      outcome = await parseFieldRejection(response);
    } else if (response.status === 403) {
      outcome = { fields: [], kind: "rejected", reason: "forbidden" };
    } else if (response.status >= 400 && response.status < 500) {
      outcome = { fields: [], kind: "rejected", reason: "refused" };
    } else if (response.status >= 500) {
      outcome = { kind: "uncertain", reason: "server-error" };
    } else {
      outcome = { kind: "uncertain", reason: "unrecognized" };
    }
    const finalOutcome: SubmitImportOutcome =
      controller.signal.aborted && outcome.kind !== "accepted"
        ? { kind: "uncertain", reason: "timeout" }
        : outcome;
    logOutcome(finalOutcome, log);
    return finalOutcome;
  } catch {
    const outcome: SubmitImportOutcome = {
      kind: "uncertain",
      reason: controller.signal.aborted ? "timeout" : "unreachable",
    };
    logOutcome(outcome, log);
    return outcome;
  } finally {
    clearTimeout(timer);
  }
};
