import { describe, expect, it } from "vitest";

import { selectTargetTab } from "./tab-selection";

const tabs = [
  { id: 1, url: "https://helsbib.dk/material/one" },
  { id: 2, url: "https://helsbib.dk/material/two" },
];

describe("selectTargetTab", () => {
  it("selects a tab by exact id", () => {
    expect(selectTargetTab(tabs, "2", null)).toBe(tabs[1]);
  });

  it("does not fall through when a provided id has no match", () => {
    expect(
      selectTargetTab(tabs, "99", "https://helsbib.dk/material/one")
    ).toBeUndefined();
    expect(selectTargetTab(tabs, "99", null)).toBeUndefined();
  });

  it("gives an id match precedence over a URL prefix", () => {
    expect(selectTargetTab(tabs, "2", "https://helsbib.dk/material/one")).toBe(
      tabs[1]
    );
  });

  it("ignores a non-numeric id and selects by URL prefix", () => {
    expect(
      selectTargetTab(tabs, "invalid", "https://helsbib.dk/material/two")
    ).toBe(tabs[1]);
  });

  it("selects the first URL matching a provided prefix", () => {
    expect(selectTargetTab(tabs, null, "https://helsbib.dk/material/two")).toBe(
      tabs[1]
    );
  });

  it("returns no tab when a provided prefix has no match", () => {
    expect(selectTargetTab(tabs, null, "https://example.com/")).toBeUndefined();
  });

  it("selects the first queried tab when no selector is provided", () => {
    expect(selectTargetTab(tabs, null, null)).toBe(tabs[0]);
  });

  it("picks the first tab when multiple URLs match the prefix", () => {
    expect(selectTargetTab(tabs, null, "https://helsbib.dk/")).toBe(tabs[0]);
  });
});
