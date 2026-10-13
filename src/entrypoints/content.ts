import { ExtractionError, extractAudiobookUrl } from "../lib/audiobook";

interface PortRequest {
  readonly type?: unknown;
}

export default defineContentScript({
  allFrames: false,
  main() {
    browser.runtime.onConnect.addListener((port) => {
      if (port.name !== "audiobook-extractor") {
        return;
      }

      const controller = new AbortController();
      let handled = false;
      let disconnected = false;
      port.onDisconnect.addListener(() => {
        disconnected = true;
        controller.abort();
      });
      const sendExtractionResult = async () => {
        try {
          const url = await extractAudiobookUrl(document, controller.signal);
          if (!disconnected) {
            port.postMessage({ data: { url }, type: "result" });
          }
        } catch (error: unknown) {
          if (disconnected) {
            return;
          }
          if (error instanceof ExtractionError) {
            port.postMessage({
              code: error.code,
              message: error.message,
              type: "error",
            });
            return;
          }
          port.postMessage({
            code: "page-access",
            message: "The page could not be read.",
            type: "error",
          });
        }
      };
      port.onMessage.addListener((message: PortRequest) => {
        if (!("type" in message) || message.type !== "extract" || handled) {
          return;
        }
        handled = true;
        void sendExtractionResult();
      });
    });
  },
  matches: ["https://helsbib.dk/*", "https://www.helsbib.dk/*"],
  runAt: "document_idle",
});
