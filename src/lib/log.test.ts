import { describe, expect, it, vi } from "vitest";

import { createLogger } from "./log";
import type { Logger } from "./log";

describe("createLogger", () => {
  it("prefixes every level and forwards safe context unchanged", () => {
    const calls = {
      debug: vi.fn<Logger["debug"]>(),
      error: vi.fn<Logger["error"]>(),
      info: vi.fn<Logger["info"]>(),
      warn: vi.fn<Logger["warn"]>(),
    };
    const log = createLogger(calls);
    const context = { code: "timeout", elapsedMs: 1000 };

    log.debug("debug event");
    log.info("info event", context);
    log.warn("warn event");
    log.error("error event", context);

    expect(calls.debug).toHaveBeenCalledWith("[bib-grabber] debug event");
    expect(calls.info).toHaveBeenCalledWith(
      "[bib-grabber] info event",
      context
    );
    expect(calls.warn).toHaveBeenCalledWith("[bib-grabber] warn event");
    expect(calls.error).toHaveBeenCalledWith(
      "[bib-grabber] error event",
      context
    );
  });

  it("does not swallow sink failures", () => {
    const failure = new Error("console failure");
    const sink: Logger = {
      debug: () => {},
      error: () => {
        throw failure;
      },
      info: () => {},
      warn: () => {},
    };
    const log = createLogger(sink);

    expect(() => {
      log.error("failure");
    }).toThrow(failure);
  });
});
