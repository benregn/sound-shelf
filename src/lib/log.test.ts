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

  it("isolates failures from every sink method", () => {
    const failure = new Error("console failure");
    const throwingSink: Logger = {
      debug: () => {
        throw failure;
      },
      error: () => {
        throw failure;
      },
      info: () => {
        throw failure;
      },
      warn: () => {
        throw failure;
      },
    };
    const log = createLogger(throwingSink);

    expect(() => {
      log.debug("failure");
    }).not.toThrow();
    expect(() => {
      log.info("failure");
    }).not.toThrow();
    expect(() => {
      log.warn("failure");
    }).not.toThrow();
    expect(() => {
      log.error("failure");
    }).not.toThrow();
  });
});
