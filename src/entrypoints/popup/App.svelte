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

  type CopyStatus = "idle" | "copied" | "failed";
  type State =
    | { status: "loading" }
    | { status: "result"; data: AudiobookResult }
    | { status: "error"; message: string };

  const UNSUPPORTED_TAB_MESSAGE =
    "Open a helsbib.dk material page to extract its stream URL.";
  const PAGE_ACCESS_MESSAGE =
    "The page could not be read. Reload the page and try again.";
  const IDENTIFIER_MESSAGE = "The stream identifier could not be extracted.";
  let state: State = { status: "loading" };
  let copyStatus: CopyStatus = "idle";
  let port: ReturnType<typeof browser.tabs.connect> | undefined;
  let mounted = true;

  const seriesLabel = (series: AudiobookResult["series"]): string | null => {
    if (!series) {
      return null;
    }
    const label = [series.name, series.number]
      .filter((part): part is string => part !== null)
      .join(" ");
    return label || null;
  };

  const copyFeedback = (): string => {
    if (copyStatus === "copied") {
      return "URL copied";
    }
    return copyStatus === "failed"
      ? "Copy failed. Select and copy the URL manually."
      : "";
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
      showError(PAGE_ACCESS_MESSAGE);
      return;
    }
    if (message.type === "result") {
      if (!isValidAudiobookUrl(message.data.url)) {
        showError(IDENTIFIER_MESSAGE);
        return;
      }
      copyStatus = "idle";
      state = { data: message.data, status: "result" };
    } else {
      showError(message.message || PAGE_ACCESS_MESSAGE);
    }
  };

  const copyUrl = async () => {
    if (state.status !== "result") {
      return;
    }
    const { data } = state;
    const { url } = data;
    copyStatus = "idle";
    try {
      const { clipboard } = navigator;
      await clipboard.writeText(url);
      if (mounted) {
        copyStatus = "copied";
      }
    } catch {
      if (mounted) {
        copyStatus = "failed";
      }
    }
  };

  const startExtraction = async () => {
    try {
      const [tab] = await browser.tabs.query({
        active: true,
        currentWindow: true,
      });
      if (!mounted) {
        return;
      }
      if (!tab?.id || !tab.url) {
        showError(UNSUPPORTED_TAB_MESSAGE);
        return;
      }

      const pageUrl = new URL(tab.url);
      if (
        pageUrl.protocol !== "https:" ||
        !["helsbib.dk", "www.helsbib.dk"].includes(pageUrl.hostname)
      ) {
        showError(UNSUPPORTED_TAB_MESSAGE);
        return;
      }

      port = browser.tabs.connect(tab.id, {
        frameId: 0,
        name: "audiobook-extractor",
      });
      port.onMessage.addListener(handleMessage);
      port.onDisconnect.addListener(() => {
        if (mounted && state.status === "loading") {
          showError(PAGE_ACCESS_MESSAGE);
        }
      });
      port.postMessage({ type: "extract" });
    } catch {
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
      port?.disconnect();
    };
  });
</script>

<main>
  <h1>Bib Grabber</h1>
  {#if state.status === "loading"}
    <p role="status">Opening the audiobook player…</p>
  {:else if state.status === "result"}
    <dl>
      <dt>Title</dt>
      <dd>{state.data.title ?? "Not available"}</dd>
      <dt>Author</dt>
      <dd>{state.data.author ?? "Not available"}</dd>
      {#if seriesLabel(state.data.series)}
        <dt>Series</dt>
        <dd>{seriesLabel(state.data.series)}</dd>
      {/if}
      <dt>Filename</dt>
      <dd>{state.data.filename}</dd>
      <dt>URL</dt>
      <dd class="url">{state.data.url}</dd>
    </dl>
  {:else if state.status === "error"}
    <p role="alert">{state.message}</p>
  {/if}
  <button type="button" disabled={state.status !== "result"} onclick={copyUrl}>
    Copy URL
  </button>
  <p class="copy-status" role="status">{copyFeedback()}</p>
</main>

<style>
  main {
    box-sizing: border-box;
    width: 22rem;
    padding: 0.75rem 1rem 1rem;
  }

  h1 {
    margin: 0 0 0.5rem;
    font-size: 1rem;
  }

  dl {
    margin: 0 0 0.75rem;
  }

  dt {
    margin-top: 0.6rem;
    font-size: 0.7rem;
    font-weight: 600;
    letter-spacing: 0.05em;
    text-transform: uppercase;
    opacity: 0.65;
  }

  dd {
    margin: 0.1rem 0 0;
    overflow-wrap: anywhere;
  }

  .url {
    font-family: ui-monospace, SFMono-Regular, Menlo, monospace;
    font-size: 0.78rem;
    user-select: text;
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

  .copy-status {
    min-height: 1.1rem;
    margin: 0.4rem 0 0;
    font-size: 0.8rem;
  }
</style>
