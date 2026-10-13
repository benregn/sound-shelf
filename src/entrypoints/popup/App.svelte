<script lang="ts">
  import { onMount } from "svelte";

  interface PortResponse {
    readonly data?: unknown;
    readonly message?: unknown;
    readonly type?: unknown;
  }
  type State =
    | { status: "loading" }
    | { status: "result"; url: string }
    | { status: "error"; message: string };

  let state: State = $state({ status: "loading" });
  let port: ReturnType<typeof browser.tabs.connect> | undefined;
  let mounted = true;

  const startExtraction = async () => {
    try {
      const [tab] = await browser.tabs.query({ active: true, currentWindow: true });
      if (!mounted) {
        return;
      }
      if (!tab?.id || !tab.url) {
        state = { message: "Open a helsbib.dk material page to extract its stream URL.", status: "error" };
        return;
      }

      const pageUrl = new URL(tab.url);
      if (
        pageUrl.protocol !== "https:" ||
        !["helsbib.dk", "www.helsbib.dk"].includes(pageUrl.hostname)
      ) {
        state = { message: "Open a helsbib.dk material page to extract its stream URL.", status: "error" };
        return;
      }

      port = browser.tabs.connect(tab.id, { frameId: 0, name: "audiobook-extractor" });
      port.onMessage.addListener((message: PortResponse) => {
        if (!mounted || !("type" in message)) {
          return;
        }
        if (message.type === "result" && "data" in message && message.data instanceof Object && "url" in message.data) {
          try {
            const extractedUrl = new URL(String(message.data.url));
            if (
              extractedUrl.origin !== "https://audio.api.streaming.pubhub.dk" ||
              !/^\/v1\/stream\/hls\/[\da-f]{8}-[\da-f]{4}-[\da-f]{4}-[\da-f]{4}-[\da-f]{12}\/playlist\.m3u8$/iu.test(extractedUrl.pathname)
            ) {
              state = { message: "The stream identifier could not be extracted.", status: "error" };
              return;
            }
            state = { status: "result", url: extractedUrl.href };
          } catch {
            state = { message: "The stream identifier could not be extracted.", status: "error" };
          }
        } else if (message.type === "error" && "message" in message) {
          state = { message: String(message.message), status: "error" };
        }
      });
      port.onDisconnect.addListener(() => {
        if (mounted && state.status === "loading") {
          state = { message: "The page could not be read. Reload the page and try again.", status: "error" };
        }
      });
      port.postMessage({ type: "extract" });
    } catch {
      if (mounted) {
        state = { message: "The page could not be read. Reload the page and try again.", status: "error" };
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
  {#if state.status === "loading"}
    <p role="status">Opening the audiobook player…</p>
  {:else if state.status === "result"}
    <h1>Stream URL</h1>
    <p class="url">{state.url}</p>
  {:else}
    <p role="alert">{state.message}</p>
  {/if}
</main>

<style>
  main {
    min-width: 20rem;
    max-width: 26rem;
    padding: 1rem;
    font: 14px/1.5 system-ui, sans-serif;
  }

  h1 {
    margin: 0 0 0.5rem;
    font-size: 1rem;
  }

  .url {
    overflow-wrap: anywhere;
    user-select: text;
  }
</style>
