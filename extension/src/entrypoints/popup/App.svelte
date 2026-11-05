<script lang="ts">
  import { onMount } from "svelte";

  import {
    isValidAudiobookUrl,
    parseExtractionMessage,
  } from "../../lib/audiobook";
  import type {
    AudiobookResult,
    SerializedValue,
  } from "../../lib/audiobook";
  import { logger } from "../../lib/log";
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

  const UNSUPPORTED_TAB_MESSAGE =
    "Open a helsbib.dk material page to extract its stream URL.";
  const PAGE_ACCESS_MESSAGE =
    "The page could not be read. Reload the page and try again.";
  const IDENTIFIER_MESSAGE = "The stream identifier could not be extracted.";
  let state: State = { status: "loading" };
  let draft: MetadataDraft = {
    author: "",
    coverUrl: "",
    series: "",
    sourcePageUrl: "",
    title: "",
  };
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
    if (!mounted) {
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
        />
      </div>
      <div class="field">
        <label for="author-field">Author (required)</label>
        <input
          id="author-field"
          type="text"
          required
          bind:value={draft.author}
        />
      </div>
      <div class="field">
        <label for="series-field">Series (optional)</label>
        <input id="series-field" type="text" bind:value={draft.series} />
      </div>
      <div class="field">
        <label for="source-page-url-field">Source-page URL</label>
        <input
          id="source-page-url-field"
          type="text"
          inputmode="url"
          bind:value={draft.sourcePageUrl}
        />
      </div>
      <div class="field">
        <label for="cover-url-field">Cover URL (optional)</label>
        <input
          id="cover-url-field"
          type="text"
          inputmode="url"
          bind:value={draft.coverUrl}
        />
      </div>
    </div>
    <button
      type="button"
      class="primary"
      disabled
      aria-describedby="import-note"
    >
      Import
    </button>
    <p class="note" id="import-note">Import is not available yet.</p>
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
