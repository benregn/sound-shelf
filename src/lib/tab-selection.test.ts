import { describe, expect, it } from "vitest";

import { selectTargetTab } from "./tab-selection";

const tabs = [
  { id: 1, url: "https://helsbib.dk/material/one" },
  { id: 2, url: "https://helsbib.dk/material/two" },
];

describe("selectTargetTab", () => {
  it("selects the first URL matching a provided prefix", () => {
    expect(selectTargetTab(tabs, "https://helsbib.dk/material/two")).toBe(
      tabs[1]
    );
  });

  it("returns no tab when a provided prefix has no match", () => {
    expect(selectTargetTab(tabs, "https://example.com/")).toBeUndefined();
  });

  it("selects the first queried tab when no prefix is provided", () => {
    expect(selectTargetTab(tabs, null)).toBe(tabs[0]);
  });

  it("picks the first tab when multiple URLs match the prefix", () => {
    expect(selectTargetTab(tabs, "https://helsbib.dk/")).toBe(tabs[0]);
  });
});
