import { describe, expect, it } from "vitest";

describe("dom test harness", () => {
  it("creates an element and observes a mouse-event sequence", () => {
    const button = document.createElement("button");
    document.body.append(button);

    const view = button.ownerDocument.defaultView;
    if (!view) {
      throw new Error("document has no window");
    }

    const seen: string[] = [];
    for (const type of ["mousedown", "mouseup", "click"]) {
      button.addEventListener(type, (event) => {
        seen.push(event.type);
      });
    }

    for (const type of ["mousedown", "mouseup", "click"]) {
      button.dispatchEvent(
        new MouseEvent(type, {
          bubbles: true,
          cancelable: true,
          view,
        })
      );
    }

    expect(seen).toEqual(["mousedown", "mouseup", "click"]);
    button.remove();
  });
});
