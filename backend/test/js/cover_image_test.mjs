// Executable coverage for the CoverImage LiveView hook's failure
// lifecycle. The hook runs against a minimal DOM stand-in: the elements
// it looks up, the listeners it registers, the `hidden` property it
// toggles, and the request state (`complete`/`naturalWidth`) that
// LiveView patches never control.
//
// Run with: node --test test/js/*_test.mjs
// (`mix ci` runs the same command after the ExUnit suite.)
import test from "node:test"
import assert from "node:assert/strict"

import {CoverImage} from "../../assets/js/cover_image.js"

class FakeElement {
  constructor() {
    this.nodes = {}
    this.listeners = {}
    this.hidden = false
    this.complete = false
    this.naturalWidth = 0
  }

  querySelector(selector) {
    return this.nodes[selector] ?? null
  }

  addEventListener(type, listener) {
    ;(this.listeners[type] ??= []).push(listener)
  }

  removeEventListener(type, listener) {
    this.listeners[type] = (this.listeners[type] ?? []).filter((l) => l !== listener)
  }

  fire(type) {
    for (const listener of this.listeners[type] ?? []) listener()
  }
}

function frame(img) {
  const el = new FakeElement()
  const fallback = new FakeElement()
  fallback.hidden = true
  el.nodes["img"] = img
  el.nodes["[data-cover-fallback]"] = fallback
  return {el, fallback}
}

// A hook instance bound to the frame the way LiveView binds it: `this`
// holds `el` and the state the lifecycle callbacks set.
function mount(el) {
  const hook = Object.assign(Object.create(CoverImage), {el})
  hook.mounted()
  return hook
}

test("a failed image hides the image and reveals the fallback", () => {
  const img = new FakeElement()
  const {el, fallback} = frame(img)
  mount(el)

  img.fire("error")

  assert.equal(img.hidden, true)
  assert.equal(fallback.hidden, false)
})

test("an image already failed before mount shows the fallback", () => {
  const img = new FakeElement()
  img.complete = true
  img.naturalWidth = 0
  const {el, fallback} = frame(img)
  mount(el)

  assert.equal(img.hidden, true)
  assert.equal(fallback.hidden, false)
})

test("an unrelated patch preserves the fallback while the image is still broken", () => {
  const img = new FakeElement()
  const {el, fallback} = frame(img)
  const hook = mount(el)

  img.fire("error")
  hook.updated()
  hook.updated()

  assert.equal(img.hidden, true)
  assert.equal(fallback.hidden, false)
})

test("a load after a failure clears the fallback and reveals the image", () => {
  const img = new FakeElement()
  const {el, fallback} = frame(img)
  mount(el)

  img.fire("error")
  img.complete = true
  img.naturalWidth = 8
  img.fire("load")

  assert.equal(img.hidden, false)
  assert.equal(fallback.hidden, true)
})

test("a replacement element does not inherit a previous failure", () => {
  const broken = new FakeElement()
  const {el, fallback} = frame(broken)
  const hook = mount(el)

  broken.fire("error")

  const decoded = new FakeElement()
  decoded.complete = true
  decoded.naturalWidth = 8
  el.nodes["img"] = decoded
  hook.updated()

  assert.equal(broken.hidden, true)
  assert.equal(decoded.hidden, false)
  assert.equal(fallback.hidden, true)
  assert.equal(hook.failed, false)
})

test("a broken replacement element shows the fallback again", () => {
  const decoded = new FakeElement()
  decoded.complete = true
  decoded.naturalWidth = 8
  const {el, fallback} = frame(decoded)
  const hook = mount(el)

  assert.equal(decoded.hidden, false)
  assert.equal(fallback.hidden, true)

  const broken = new FakeElement()
  broken.complete = true
  broken.naturalWidth = 0
  el.nodes["img"] = broken
  hook.updated()

  assert.equal(broken.hidden, true)
  assert.equal(fallback.hidden, false)
})

test("destroyed unbinds the listeners from the current image", () => {
  const img = new FakeElement()
  const {el} = frame(img)
  const hook = mount(el)

  hook.destroyed()

  assert.deepEqual(img.listeners["error"] ?? [], [])
  assert.deepEqual(img.listeners["load"] ?? [], [])
})
