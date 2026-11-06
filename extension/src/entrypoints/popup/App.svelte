<script lang="ts">
  import { onMount, tick } from "svelte";

  import {
    isValidAudiobookUrl,
    parseExtractionMessage,
  } from "../../lib/audiobook";
  import type {
    AudiobookResult,
    SerializedValue,
  } from "../../lib/audiobook";
  import {
    backendLibraryUrl,
    configuredBackendOrigin,
  } from "../../lib/backend-origin";
  import type { BackendOriginParse } from "../../lib/backend-origin";
  import { logger } from "../../lib/log";
  import { submitImport } from "../../lib/submit-import";
  import type {
    ImportFieldKey,
    ImportRejectReason,
    ImportSubmission,
    ImportUncertainReason,
    SubmitImportOutcome,
  } from "../../lib/submit-import";
  import {
    parseTabIdParam,
    selectTargetTab,
  } from "../../lib/tab-selection";

  type CopyStatus = "idle" | "copied" | "failed";
  type State =
    | { status: "loading" }
    | { status: "result"; data: AudiobookResult }
    | { status: "error"; message: string };
  interface MetadataDraft {
    author: string;
    coverUrl: string;
    series: string;
    sourcePageUrl: string;
    title: string;
  }
  type SubmissionRejectReason = ImportRejectReason | "unconfigured";
  type Submission =
    | { status: "idle" }
    | { status: "pending" }
    | { status: "accepted"; id: string; itemUrl: string }
    | {
        status: "rejected";
        reason: SubmissionRejectReason;
        fields: readonly ImportFieldKey[];
      }
    | { status: "uncertain"; reason: ImportUncertainReason };
  type EditableField = Exclude<ImportFieldKey, "playlist">;

  const UNSUPPORTED_TAB_MESSAGE =
    "Open a helsbib.dk material page to extract its stream URL.";
  const PAGE_ACCESS_MESSAGE =
    "The page could not be read. Reload the page and try again.";
  const IDENTIFIER_MESSAGE = "The stream identifier could not be extracted.";

  const FIELD_IDS: Readonly<Record<EditableField, string>> = {
    author: "author-field",
    coverUrl: "cover-url-field",
    series: "series-field",
    sourcePageUrl: "source-page-url-field",
    title: "title-field",
  };
  const FIELD_FOCUS_ORDER: readonly EditableField[] = [
    "title",
    "author",
    "series",
    "sourcePageUrl",
    "coverUrl",
  ];
  // Fixed wording only: server titles/details are never echoed back, so a
  // signed URL or private path cannot leak into the UI.
  const FIELD_FEEDBACK: Readonly<Record<ImportFieldKey, string>> = {
    author: "Check the author; Sound Shelf rejected this value.",
    coverUrl: "Check the cover URL; Sound Shelf rejected this value.",
    playlist:
      "The extracted stream was rejected. Reload the page to re-extract it.",
    series: "Check the series; Sound Shelf rejected this value.",
    sourcePageUrl:
      "Check the source-page URL; Sound Shelf rejected this value.",
    title: "Check the title; Sound Shelf rejected this value.",
  };
  const REJECTION_SUMMARY: Readonly<
    Record<SubmissionRejectReason, string>
  > = {
    forbidden:
      "Sound Shelf refused this import request. Check that the backend permits this extension.",
    refused:
      "The backend refused the request. Check the configured backend origin.",
    unconfigured:
      "Import is unavailable until the extension is rebuilt with a configured backend origin.",
    validation:
      "Sound Shelf rejected this import. Review the highlighted fields and try again.",
  };
  // A 400/422 document can name no known field (document-level or
  // unrecognized pointers); the summary must not claim highlights then.
  const GENERIC_VALIDATION_SUMMARY =
    "Sound Shelf rejected this import. Review the fields and try again.";
  const UNCERTAIN_DETAIL: Readonly<
    Record<ImportUncertainReason, string>
  > = {
    "server-error": "The backend reported a server error.",
    timeout: "The request timed out.",
    unreachable: "The backend could not be reached.",
    unrecognized: "The backend's response could not be verified.",
  };

  const backendConfig: BackendOriginParse = configuredBackendOrigin();
  const libraryLink =
    backendConfig.kind === "origin"
      ? backendLibraryUrl(backendConfig.origin)
      : null;
  let state: State = { status: "loading" };
  let draft: MetadataDraft = {
    author: "",
    coverUrl: "",
    series: "",
    sourcePageUrl: "",
    title: "",
  };
  let submission: Submission = { status: "idle" };
  let copyStatus: CopyStatus = "idle";
  let copyPending = false;
  let port: ReturnType<typeof browser.tabs.connect> | undefined;
  let mounted = true;

  const seriesDraftText = (series: AudiobookResult["series"]): string => {
    if (!series) {
      return "";
    }
    return [series.name, series.number]
      .filter((part): part is string => part !== null && part !== "")
      .join(" ");
  };

  const initializeDraft = (data: AudiobookResult): MetadataDraft => ({
    author: data.author ?? "",
    coverUrl: data.coverUrl ?? "",
    series: seriesDraftText(data.series),
    sourcePageUrl: data.sourcePageUrl,
    title: data.title ?? "",
  });

  const copyFeedback = (status: CopyStatus): string => {
    if (status === "copied") {
      return "URL copied";
    }
    return status === "failed" ? "Copy failed. Try Copy URL again." : "";
  };

  const showError = (message: string) => {
    state = { message, status: "error" };
  };

  const handleMessage = (payload: SerializedValue) => {
    // One extraction per popup opening: a late or duplicate message must not
    // replace the review draft, a pending request, or the accepted lockout.
    if (!mounted || state.status !== "loading") {
      return;
    }
    const message = parseExtractionMessage(payload);
    if (!message) {
      logger.warn("rejected malformed extraction message");
      showError(PAGE_ACCESS_MESSAGE);
      return;
    }
    if (message.type === "result") {
      if (!isValidAudiobookUrl(message.data.url)) {
        logger.warn("rejected invalid stream URL");
        showError(IDENTIFIER_MESSAGE);
        return;
      }
      copyStatus = "idle";
      draft = initializeDraft(message.data);
      submission = { status: "idle" };
      state = { data: message.data, status: "result" };
      logger.info("extraction result received", {
        hasAuthor: message.data.author !== null,
        hasCover: message.data.coverUrl !== null,
        hasSeries: message.data.series !== null,
        hasTitle: message.data.title !== null,
      });
    } else {
      logger.warn("content script reported extraction failure", {
        code: message.code,
      });
      showError(message.message || PAGE_ACCESS_MESSAGE);
    }
  };

  const copyUrl = async () => {
    if (state.status !== "result" || copyPending) {
      return;
    }
    const { data } = state;
    copyPending = true;
    copyStatus = "idle";
    try {
      await navigator.clipboard.writeText(data.url);
      if (mounted && state.status === "result" && state.data === data) {
        copyStatus = "copied";
      }
    } catch {
      logger.warn("clipboard write failed", { stage: "clipboard-write" });
      if (mounted) {
        copyStatus = "failed";
      }
    } finally {
      copyPending = false;
    }
  };

  const canImport = () =>
    state.status === "result" &&
    backendConfig.kind === "origin" &&
    draft.title.trim() !== "" &&
    draft.author.trim() !== "" &&
    submission.status !== "pending" &&
    submission.status !== "accepted";

  const fieldError = (key: ImportFieldKey): boolean =>
    submission.status === "rejected" && submission.fields.includes(key);

  const rejectionSummary = (
    reason: SubmissionRejectReason,
    fields: readonly ImportFieldKey[]
  ): string =>
    reason === "validation" && fields.length === 0
      ? GENERIC_VALIDATION_SUMMARY
      : REJECTION_SUMMARY[reason];

  const importNote = (): string => {
    if (backendConfig.kind === "invalid") {
      return "Import is unavailable: the configured backend origin is invalid. Rebuild the extension with a valid origin.";
    }
    if (backendConfig.kind !== "origin") {
      return "Import needs a configured backend. Rebuild the extension with WXT_SOUND_SHELF_BACKEND_ORIGIN set.";
    }
    if (submission.status === "accepted") {
      return "Import accepted. Sound Shelf continues processing on its own.";
    }
    return "Clicking Import sends this audiobook to Sound Shelf. If you close while it is submitting, check Sound Shelf before importing again.";
  };

  const uncertainSummary = (reason: ImportUncertainReason): string =>
    `${UNCERTAIN_DETAIL[reason]} We couldn't confirm whether Sound Shelf accepted this import. Check the library before importing again.`;

  const toSubmissionState = (outcome: SubmitImportOutcome): Submission => {
    if (outcome.kind === "accepted") {
      return {
        id: outcome.id,
        itemUrl: outcome.itemUrl,
        status: "accepted",
      };
    }
    if (outcome.kind === "rejected") {
      return {
        fields: outcome.fields,
        reason: outcome.reason,
        status: "rejected",
      };
    }
    if (outcome.kind === "uncertain") {
      return { reason: outcome.reason, status: "uncertain" };
    }
    if (outcome.kind === "invalid-input") {
      return {
        fields: ["author", "title"],
        reason: "validation",
        status: "rejected",
      };
    }
    return { fields: [], reason: "unconfigured", status: "rejected" };
  };

  const importAudiobook = async () => {
    if (
      !canImport() ||
      state.status !== "result" ||
      backendConfig.kind !== "origin"
    ) {
      return;
    }
    const input: ImportSubmission = {
      author: draft.author,
      coverUrl: draft.coverUrl,
      playlistUrl: state.data.url,
      series: draft.series,
      sourcePageUrl: draft.sourcePageUrl,
      title: draft.title,
    };
    submission = { status: "pending" };
    const outcome = await submitImport(backendConfig, input);
    if (!mounted) {
      return;
    }
    submission = toSubmissionState(outcome);
    if (
      submission.status === "rejected" &&
      submission.reason === "validation"
    ) {
      const { fields } = submission;
      await tick();
      const first = FIELD_FOCUS_ORDER.find((key) => fields.includes(key));
      if (first !== undefined) {
        document
          .querySelector<HTMLElement>(`#${FIELD_IDS[first]}`)
          ?.focus();
      }
    }
  };

  const queryTargetTab = async (
    tabIdParam: string | null,
    tabUrlParam: string | null
  ) => {
    const hasSelector =
      parseTabIdParam(tabIdParam) !== null || tabUrlParam !== null;
    const tabs = await browser.tabs.query(
      hasSelector ? {} : { active: true, currentWindow: true }
    );
    return selectTargetTab(tabs, tabIdParam, tabUrlParam);
  };

  const startExtraction = async () => {
    let failureStage = "active-tab-query";
    try {
      const searchParams = new URLSearchParams(window.location.search);
      const tabIdParam = searchParams.get("tabId");
      const tabUrlParam = searchParams.get("tabUrl");
      let selectionPath = "active-current-window";
      if (parseTabIdParam(tabIdParam) !== null) {
        selectionPath = "tab-id";
      } else if (tabUrlParam !== null) {
        selectionPath = "url-prefix";
      }
      failureStage = "tab-query";
      const tab = await queryTargetTab(tabIdParam, tabUrlParam);
      logger.debug("target tab selected", {
        matchedTabId: tab?.id,
        selectionPath,
      });
      if (!mounted) {
        return;
      }
      if (tab?.id === undefined) {
        logger.warn("active tab validation failed", {
          reason: "missing-tab-id",
          tabId: tab?.id,
        });
        showError(UNSUPPORTED_TAB_MESSAGE);
        return;
      }

      if (selectionPath === "tab-id") {
        logger.info("tab URL validation skipped via test hook", {
          tabId: tab.id,
        });
      } else {
        if (!tab.url) {
          logger.warn("active tab validation failed", {
            reason: "missing-tab-url",
            tabId: tab.id,
          });
          showError(UNSUPPORTED_TAB_MESSAGE);
          return;
        }

        failureStage = "tab-url-validation";
        let pageUrl: URL;
        try {
          pageUrl = new URL(tab.url);
        } catch {
          logger.warn("active tab validation failed", {
            reason: "invalid-url",
            stage: "tab-url-parse",
            tabId: tab.id,
          });
          showError(UNSUPPORTED_TAB_MESSAGE);
          return;
        }
        if (
          pageUrl.protocol !== "https:" ||
          !["helsbib.dk", "www.helsbib.dk"].includes(pageUrl.hostname)
        ) {
          logger.warn("active tab validation failed", {
            reason: "unsupported-origin",
            secure: pageUrl.protocol === "https:",
            tabId: tab.id,
          });
          showError(UNSUPPORTED_TAB_MESSAGE);
          return;
        }
      }

      failureStage = "content-script-connection";
      logger.debug("connecting to content script", {
        tabId: tab.id,
      });
      port = browser.tabs.connect(tab.id, {
        frameId: 0,
        name: "audiobook-extractor",
      });
      port.onMessage.addListener(handleMessage);
      port.onDisconnect.addListener(() => {
        if (!mounted) {
          return;
        }
        const whileLoading = state.status === "loading";
        logger.warn("content script port disconnected", {
          whileLoading,
        });
        if (whileLoading) {
          showError(PAGE_ACCESS_MESSAGE);
        }
      });
      failureStage = "request-send";
      port.postMessage({ type: "extract" });
    } catch {
      logger.error("popup extraction setup failed", {
        stage: failureStage,
      });
      if (mounted) {
        showError(PAGE_ACCESS_MESSAGE);
      }
    }
  };

  onMount(() => {
    mounted = true;
    void startExtraction();
    return () => {
      mounted = false;
      try {
        port?.disconnect();
      } catch {
        logger.warn("content script port disconnect failed", {
          stage: "port-disconnect",
        });
      }
    };
  });
</script>

<main>
  <h1>Bib Grabber</h1>
  {#if state.status === "loading"}
    <p role="status">Opening the audiobook player…</p>
  {:else if state.status === "result"}
    <div class="fields">
      <div class="field">
        <label for="title-field">Title (required)</label>
        <input
          id="title-field"
          type="text"
          required
          bind:value={draft.title}
          disabled={submission.status === "pending"}
          readonly={submission.status === "accepted"}
          aria-invalid={fieldError("title") ? "true" : undefined}
          aria-describedby={fieldError("title")
            ? "title-field-error"
            : undefined}
        />
        {#if fieldError("title")}
          <p class="field-error" id="title-field-error">
            {FIELD_FEEDBACK.title}
          </p>
        {/if}
      </div>
      <div class="field">
        <label for="author-field">Author (required)</label>
        <input
          id="author-field"
          type="text"
          required
          bind:value={draft.author}
          disabled={submission.status === "pending"}
          readonly={submission.status === "accepted"}
          aria-invalid={fieldError("author") ? "true" : undefined}
          aria-describedby={fieldError("author")
            ? "author-field-error"
            : undefined}
        />
        {#if fieldError("author")}
          <p class="field-error" id="author-field-error">
            {FIELD_FEEDBACK.author}
          </p>
        {/if}
      </div>
      <div class="field">
        <label for="series-field">Series (optional)</label>
        <input
          id="series-field"
          type="text"
          bind:value={draft.series}
          disabled={submission.status === "pending"}
          readonly={submission.status === "accepted"}
          aria-invalid={fieldError("series") ? "true" : undefined}
          aria-describedby={fieldError("series")
            ? "series-field-error"
            : undefined}
        />
        {#if fieldError("series")}
          <p class="field-error" id="series-field-error">
            {FIELD_FEEDBACK.series}
          </p>
        {/if}
      </div>
      <div class="field">
        <label for="source-page-url-field">Source-page URL</label>
        <input
          id="source-page-url-field"
          type="text"
          inputmode="url"
          bind:value={draft.sourcePageUrl}
          disabled={submission.status === "pending"}
          readonly={submission.status === "accepted"}
          aria-invalid={fieldError("sourcePageUrl") ? "true" : undefined}
          aria-describedby={fieldError("sourcePageUrl")
            ? "source-page-url-field-error"
            : undefined}
        />
        {#if fieldError("sourcePageUrl")}
          <p class="field-error" id="source-page-url-field-error">
            {FIELD_FEEDBACK.sourcePageUrl}
          </p>
        {/if}
      </div>
      <div class="field">
        <label for="cover-url-field">Cover URL (optional)</label>
        <input
          id="cover-url-field"
          type="text"
          inputmode="url"
          bind:value={draft.coverUrl}
          disabled={submission.status === "pending"}
          readonly={submission.status === "accepted"}
          aria-invalid={fieldError("coverUrl") ? "true" : undefined}
          aria-describedby={fieldError("coverUrl")
            ? "cover-url-field-error"
            : undefined}
        />
        {#if fieldError("coverUrl")}
          <p class="field-error" id="cover-url-field-error">
            {FIELD_FEEDBACK.coverUrl}
          </p>
        {/if}
      </div>
    </div>
    {#if submission.status === "pending"}
      <p class="submit-status" role="status">
        Submitting the import to Sound Shelf…
      </p>
    {:else if submission.status === "accepted"}
      <p class="submit-status" role="status">
        Import accepted. Sound Shelf continues processing it; the audio is not
        ready yet.
      </p>
      <p class="submit-link">
        <a
          href={submission.itemUrl}
          target="_blank"
          rel="noopener noreferrer"
        >
          Open in Sound Shelf
        </a>
      </p>
    {:else if submission.status === "rejected"}
      <div class="submit-error" role="alert">
        <p>{rejectionSummary(submission.reason, submission.fields)}</p>
        {#if submission.fields.includes("playlist")}
          <p>{FIELD_FEEDBACK.playlist}</p>
        {/if}
      </div>
    {:else if submission.status === "uncertain"}
      <div class="submit-error" role="alert">
        <p>{uncertainSummary(submission.reason)}</p>
        {#if libraryLink !== null}
          <p>
            <a href={libraryLink} target="_blank" rel="noopener noreferrer">
              Open Sound Shelf library
            </a>
          </p>
        {/if}
      </div>
    {/if}
    <button
      type="button"
      class="primary"
      disabled={!canImport()}
      aria-describedby="import-note"
      onclick={importAudiobook}
    >
      Import
    </button>
    <p class="note" id="import-note">{importNote()}</p>
    <button
      type="button"
      class="secondary"
      disabled={copyPending}
      onclick={copyUrl}
    >
      Copy URL
    </button>
    <p class="copy-status" role="status">{copyFeedback(copyStatus)}</p>
  {:else if state.status === "error"}
    <p role="alert">{state.message}</p>
  {/if}
</main>

<style>
  main {
    box-sizing: border-box;
    width: 22rem;
    max-width: 100%;
    padding: 0.75rem 1rem 1rem;
  }

  h1 {
    margin: 0 0 0.5rem;
    font-size: 1rem;
  }

  .fields {
    display: flex;
    flex-direction: column;
    gap: 0.6rem;
    margin-bottom: 0.9rem;
  }

  .field {
    display: flex;
    flex-direction: column;
    gap: 0.15rem;
  }

  .field label {
    font-size: 0.7rem;
    font-weight: 600;
    letter-spacing: 0.05em;
    text-transform: uppercase;
    opacity: 0.65;
  }

  .field input {
    box-sizing: border-box;
    width: 100%;
    min-width: 0;
    padding: 0.3rem 0.45rem;
    font: inherit;
    color: inherit;
    background: transparent;
    border: 1px solid color-mix(in srgb, currentColor 30%, transparent);
    border-radius: 6px;
  }

  .field input:focus-visible {
    outline: 2px solid;
    outline-offset: 1px;
  }

  .field-error {
    margin: 0;
    font-size: 0.75rem;
  }

  .submit-status,
  .submit-error,
  .submit-link {
    margin: -0.3rem 0 0.75rem;
    font-size: 0.85rem;
  }

  .submit-error p {
    margin: 0;
  }

  .submit-error p + p {
    margin-top: 0.3rem;
  }

  a {
    overflow-wrap: anywhere;
  }

  button {
    font: inherit;
    padding: 0.35rem 0.9rem;
    color: inherit;
    background: transparent;
    border: 1px solid color-mix(in srgb, currentColor 40%, transparent);
    border-radius: 6px;
    cursor: pointer;
  }

  button:hover:not(:disabled) {
    background: color-mix(in srgb, currentColor 10%, transparent);
  }

  button:disabled {
    cursor: default;
    opacity: 0.5;
  }

  button:focus-visible {
    outline: 2px solid;
    outline-offset: 2px;
  }

  button.primary {
    display: block;
    width: 100%;
    padding: 0.5rem 0.9rem;
    font-weight: 600;
    color: Canvas;
    background: color-mix(in srgb, CanvasText 88%, transparent);
    border: none;
  }

  button.primary:hover:not(:disabled) {
    background: color-mix(in srgb, CanvasText 88%, transparent);
  }

  button.primary:disabled {
    opacity: 0.6;
  }

  button.secondary {
    padding: 0.3rem 0.75rem;
    font-size: 0.85rem;
  }

  .note {
    margin: 0.4rem 0 0.75rem;
    font-size: 0.8rem;
    opacity: 0.75;
  }

  .copy-status {
    min-height: 1.1rem;
    margin: 0.4rem 0 0;
    font-size: 0.8rem;
  }
</style>
