// Executable coverage for the ChapterPlayer LiveView hook: the manual mark
// is pushed with the current playback time in milliseconds, and a preview
// click seeks the player to just before the previewed position and plays
// it. The hook runs against a minimal DOM stand-in: the elements it looks
// up, the listeners it registers, and the clicks bubbling up from buttons
// the server can re-render at any time.
//
// Run with: node --test test/js/*_test.mjs
// (`mix ci` runs the same command after the ExUnit suite.)
import test from "node:test"
import assert from "node:assert/strict"

import {ChapterPlayer} from "../../assets/js/chapter_player.js"

class FakeElement {
  constructor(children = []) {
    this.children = children
    this.listeners = {}
    this.attributes = {}
    for (const child of children) child.parent = this
  }

  querySelector(selector) {
    if (selector === "audio") return this.children.find((c) => c.kind === "audio") ?? null
    return null
  }

  addEventListener(type, listener) {
    ;(this.listeners[type] ??= []).push(listener)
  }

  removeEventListener(type, listener) {
    this.listeners[type] = (this.listeners[type] ?? []).filter((l) => l !== listener)
  }

  contains(element) {
    let current = element
    while (current) {
      if (current === this) return true
      current = current.parent
    }
    return false
  }

  closest(selector) {
    if (this.matches(selector)) return this
    return this.parent ? this.parent.closest(selector) : null
  }

  matches(selector) {
    if (selector === "[data-mark-start]") return "data-mark-start" in this.attributes
    if (selector === "[data-preview-ms]") return "data-preview-ms" in this.attributes
    return false
  }

  getAttribute(name) {
    return this.attributes[name] ?? null
  }

  fire(type, event = {}) {
    for (const listener of this.listeners[type] ?? []) listener(event)
  }
}

function frame() {
  const audio = new FakeElement()
  audio.kind = "audio"
  audio.currentTime = 0
  audio.plays = 0
  audio.play = () => {
    audio.plays += 1
    return {catch: () => {}}
  }

  const el = new FakeElement([audio])
  return {el, audio}
}

function mount(el) {
  const pushed = []
  const hook = Object.assign(Object.create(ChapterPlayer), {
    el,
    pushEvent: (event, params) => pushed.push([event, params]),
  })
  hook.mounted()
  return {hook, pushed}
}

test("a click on the mark button pushes the current playback time in milliseconds", () => {
  const {el, audio} = frame()
  const {pushed} = mount(el)
  audio.currentTime = 61.8325

  const button = new FakeElement()
  button.attributes["data-mark-start"] = ""
  el.children.push(button)
  button.parent = el

  el.fire("click", {target: button})

  assert.deepEqual(pushed, [["mark_start", {position_ms: 61832}]])
})

test("a click unrelated to the player controls pushes nothing", () => {
  const {el} = frame()
  const {pushed} = mount(el)

  const other = new FakeElement()
  el.children.push(other)
  other.parent = el

  el.fire("click", {target: other})

  assert.deepEqual(pushed, [])
})

test("a mark click before the playback position is known pushes nothing", () => {
  const {el, audio} = frame()
  const {pushed} = mount(el)
  audio.currentTime = NaN

  const button = new FakeElement()
  button.attributes["data-mark-start"] = ""
  el.children.push(button)
  button.parent = el

  el.fire("click", {target: button})

  assert.deepEqual(pushed, [])
})

test("a preview click seeks to just before the position and plays", () => {
  const {el, audio} = frame()
  mount(el)

  const button = new FakeElement()
  button.attributes["data-preview-ms"] = "61000"
  el.children.push(button)
  button.parent = el

  el.fire("click", {target: button})

  assert.equal(audio.currentTime, 59)
  assert.equal(audio.plays, 1)
})

test("a preview near the beginning never seeks before zero", () => {
  const {el, audio} = frame()
  mount(el)

  const button = new FakeElement()
  button.attributes["data-preview-ms"] = "1000"
  el.children.push(button)
  button.parent = el

  el.fire("click", {target: button})

  assert.equal(audio.currentTime, 0)
  assert.equal(audio.plays, 1)
})

test("destroyed removes the click listener", () => {
  const {el} = frame()
  const {hook} = mount(el)

  hook.destroyed()

  assert.deepEqual(el.listeners["click"], [])
})
