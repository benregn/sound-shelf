// Executable coverage for the ChapterPlayer LiveView hook: manual marks use
// the one audio element, previews are local and stale-safe, scan cache reads
// are bounded and isolated, and focus recovery never follows a stale row.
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
    this.kind = "div"
    this.textContent = ""
    for (const child of children) child.parent = this
  }

  get id() {
    return this.attributes.id || ""
  }

  querySelector(selector) {
    return this.querySelectorAll(selector)[0] ?? null
  }

  querySelectorAll(selector) {
    if (selector === "#chapter-marks li") return this.descendants().filter((element) => element.kind === "li" && element.insideId("chapter-marks"))
    if (selector === "#chapter-marks [data-unmark]") return this.descendants().filter((element) => "data-unmark" in element.attributes && element.insideId("chapter-marks"))
    return this.descendants().filter((element) => element.matches(selector))
  }

  descendants() {
    return this.children.flatMap((child) => [child, ...child.descendants()])
  }

  insideId(id) {
    let current = this.parent
    while (current) {
      if (current.id === id) return true
      current = current.parent
    }
    return false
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
    if (selector === "li") return this.kind === "li"
    if (selector === "audio") return this.kind === "audio"
    if (selector.startsWith("#")) return this.id === selector.slice(1)
    if (selector === "[data-mark-start]") return "data-mark-start" in this.attributes
    if (selector === "[data-preview-ms]") return "data-preview-ms" in this.attributes
    if (selector === "[data-scan-button]") return "data-scan-button" in this.attributes
    if (selector === "[data-player-status]") return "data-player-status" in this.attributes
    if (selector === "[data-scan-elapsed]") return "data-scan-elapsed" in this.attributes
    if (selector === "[data-unmark]") return "data-unmark" in this.attributes
    if (selector === "[data-focus-on-remove]") return "data-focus-on-remove" in this.attributes
    return false
  }

  getAttribute(name) {
    return this.attributes[name] ?? null
  }

  setAttribute(name, value) {
    this.attributes[name] = String(value)
  }

  focus() {
    if (globalThis.document) globalThis.document.activeElement = this
    this.focused = true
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
    return Promise.resolve()
  }

  const status = new FakeElement()
  status.attributes["data-player-status"] = ""

  const el = new FakeElement([audio, status])
  return {el, audio, status}
}

function mount(el) {
  const pushed = []
  const handlers = {}
  const removedHandlers = []
  const hook = Object.assign(Object.create(ChapterPlayer), {
    el,
    pushEvent: (event, params) => pushed.push([event, params]),
    handleEvent: (event, callback) => {
      handlers[event] = callback
      return {event, callback}
    },
    removeHandleEvent: (ref) => removedHandlers.push(ref),
  })
  hook.mounted()
  return {hook, pushed, handlers, removedHandlers}
}

function clickChild(el, attributes) {
  const button = new FakeElement()
  Object.assign(button.attributes, attributes)
  el.children.push(button)
  button.parent = el
  el.fire("click", {target: button})
  return button
}

async function settlePromises() {
  await new Promise((resolve) => setImmediate(resolve))
}

function memoryStorage(initial = {}) {
  const values = new Map(Object.entries(initial))
  return {
    values,
    getItem(key) {
      return values.has(key) ? values.get(key) : null
    },
    setItem(key, value) {
      values.set(key, String(value))
    },
    removeItem(key) {
      values.delete(key)
    },
  }
}

function withStorage(storage, fun) {
  const previous = globalThis.window
  globalThis.window = {localStorage: storage}
  try {
    return fun()
  } finally {
    if (previous === undefined) {
      delete globalThis.window
    } else {
      globalThis.window = previous
    }
  }
}

function scanPayload(overrides = {}) {
  return {
    version: 1,
    book_id: "book-a",
    master_token: "token-a",
    positions_ms: [1_000, 6_000],
    total: 2,
    truncated: false,
    ...overrides,
  }
}

test("a click on the mark button pushes the current playback time in milliseconds", () => {
  const {el, audio} = frame()
  const {pushed} = mount(el)
  audio.currentTime = 61.8325

  clickChild(el, {"data-mark-start": ""})

  assert.deepEqual(pushed, [["mark_start", {position_ms: 61832}]])
})

test("rebinds the player when it appears or is replaced", () => {
  const {el, audio} = frame()
  el.children = []
  const {hook, pushed} = mount(el)
  el.children = [audio]
  audio.parent = el
  audio.currentTime = 3
  hook.updated()
  clickChild(el, {"data-mark-start": ""})
  assert.deepEqual(pushed, [["mark_start", {position_ms: 3000}]])
  const replacement = frame().audio
  replacement.currentTime = 5
  el.children = [replacement]
  replacement.parent = el
  hook.updated()
  clickChild(el, {"data-mark-start": ""})
  assert.deepEqual(pushed.at(-1), ["mark_start", {position_ms: 5000}])
  assert.equal(audio.listeners.error.length, 0)
  assert.equal(replacement.listeners.error.length, 1)
})

test("a click unrelated to the player controls pushes nothing", () => {
  const {el} = frame()
  const {pushed} = mount(el)

  clickChild(el, {})

  assert.deepEqual(pushed, [])
})

test("a mark click before the playback position is known pushes nothing", () => {
  const {el, audio} = frame()
  const {pushed} = mount(el)
  audio.currentTime = NaN

  clickChild(el, {"data-mark-start": ""})

  assert.deepEqual(pushed, [])
})

test("a preview click seeks to just before the position and plays", async () => {
  const {el, audio, status} = frame()
  mount(el)

  clickChild(el, {"data-preview-ms": "61000"})
  await settlePromises()

  assert.equal(audio.currentTime, 59)
  assert.equal(audio.plays, 1)
  assert.match(status.textContent, /Playback started for the boundary at 1:01/)
})

test("a preview near the beginning never seeks before zero", async () => {
  const {el, audio} = frame()
  mount(el)

  clickChild(el, {"data-preview-ms": "1000"})
  await settlePromises()

  assert.equal(audio.currentTime, 0)
  assert.equal(audio.plays, 1)
})

test("a rejected preview explains that playback did not start", async () => {
  const {el, audio, status} = frame()
  mount(el)
  audio.play = () => Promise.reject(new Error("not allowed"))

  clickChild(el, {"data-preview-ms": "61000"})
  await settlePromises()

  assert.match(status.textContent, /did not start/)
  assert.match(status.textContent, /try Preview again/)
})

test("a stale preview completion cannot overwrite a later preview", async () => {
  const {el, audio, status} = frame()
  mount(el)

  const plays = []
  audio.play = () => new Promise((resolve) => plays.push(resolve))

  clickChild(el, {"data-preview-ms": "61000"})
  clickChild(el, {"data-preview-ms": "62000"})
  plays[0]()
  await settlePromises()
  assert.doesNotMatch(status.textContent, /1:01/)

  plays[1]()
  await settlePromises()
  assert.match(status.textContent, /Playback started for the boundary at 1:02/)
})

test("a media error before playback starts explains the failed preview", () => {
  const {el, audio, status} = frame()
  mount(el)
  audio.play = () => new Promise(() => {})

  clickChild(el, {"data-preview-ms": "61000"})
  audio.fire("error")

  assert.match(status.textContent, /preview did not start/i)
})

test("a scan button click records elapsed time outside the status region", () => {
  const {el} = frame()
  const elapsed = new FakeElement()
  elapsed.attributes["data-scan-elapsed"] = ""
  el.children.push(elapsed)
  elapsed.parent = el
  el.setAttribute("data-scan-running", "true")

  const {hook} = mount(el)
  hook.scanStartedAt = hook.now() - 3000
  hook.renderScanElapsed()
  hook.destroyed()

  assert.equal(elapsed.textContent, "3 s elapsed")
})

test("a fresh scan result is written to versioned storage for the same book and token", () => {
  const {el} = frame()
  el.setAttribute("data-book-id", "book-a")
  el.setAttribute("data-scan-token", "token-a")
  const storage = memoryStorage()

  withStorage(storage, () => {
    const {handlers} = mount(el)
    handlers.store_chapter_scan(scanPayload())

    const raw = storage.getItem("sound-shelf:chapter-scan:v1:book-a")
    assert.ok(raw)
    assert.deepEqual(JSON.parse(raw), scanPayload())
  })
})

test("a stored scan is loaded once for an eligible draft token", () => {
  const {el} = frame()
  el.setAttribute("data-book-id", "book-a")
  el.setAttribute("data-scan-token", "token-a")
  el.setAttribute("data-scan-cache-eligible", "true")
  const stored = scanPayload()
  const storage = memoryStorage({"sound-shelf:chapter-scan:v1:book-a": JSON.stringify(stored)})

  withStorage(storage, () => {
    const {pushed, hook} = mount(el)
    hook.maybeLoadChapterScan()

    assert.deepEqual(pushed, [["load_chapter_scan", stored]])
  })
})

test("a scan can reopen after draft eligibility returns", () => {
  const {el} = frame()
  el.setAttribute("data-book-id", "book-a")
  el.setAttribute("data-scan-token", "token-a")
  el.setAttribute("data-scan-cache-eligible", "true")
  const stored = scanPayload()
  const storage = memoryStorage()
  withStorage(storage, () => {
    const {pushed, hook} = mount(el)
    storage.setItem("sound-shelf:chapter-scan:v1:book-a", JSON.stringify(stored))
    el.setAttribute("data-scan-cache-eligible", "false")
    hook.updated()
    el.setAttribute("data-scan-cache-eligible", "true")
    hook.updated()
    hook.updated()
    assert.deepEqual(pushed, [["load_chapter_scan", stored]])
  })
})

test("a reconnect offers the stored scan to the new connection once", () => {
  const {el} = frame()
  el.setAttribute("data-book-id", "book-a")
  el.setAttribute("data-scan-token", "token-a")
  el.setAttribute("data-scan-cache-eligible", "true")
  const stored = scanPayload()
  const storage = memoryStorage({"sound-shelf:chapter-scan:v1:book-a": JSON.stringify(stored)})

  withStorage(storage, () => {
    const {pushed, hook} = mount(el)
    hook.reconnected()

    assert.deepEqual(pushed, [
      ["load_chapter_scan", stored],
      ["load_chapter_scan", stored],
    ])
  })
})

test("storage is isolated by book", () => {
  const {el} = frame()
  el.setAttribute("data-book-id", "book-a")
  el.setAttribute("data-scan-token", "token-a")
  el.setAttribute("data-scan-cache-eligible", "true")
  const storage = memoryStorage({"sound-shelf:chapter-scan:v1:book-b": JSON.stringify(scanPayload({book_id: "book-b"}))})

  withStorage(storage, () => {
    const {pushed} = mount(el)
    assert.deepEqual(pushed, [])
  })
})

test("malformed, stale and oversize storage values are cache misses", () => {
  const cases = [
    "not json",
    JSON.stringify(scanPayload({version: 2})),
    JSON.stringify(scanPayload({master_token: "older-token"})),
    `${JSON.stringify(scanPayload())}${" ".repeat(17 * 1024)}`,
  ]

  for (const raw of cases) {
    const {el} = frame()
    el.setAttribute("data-book-id", "book-a")
    el.setAttribute("data-scan-token", "token-a")
    el.setAttribute("data-scan-cache-eligible", "true")
    const storage = memoryStorage({"sound-shelf:chapter-scan:v1:book-a": raw})

    withStorage(storage, () => {
      const {pushed} = mount(el)
      assert.deepEqual(pushed, [])
    })
  }
})

test("unavailable storage never blocks the player or marking", () => {
  const {el, audio} = frame()
  el.setAttribute("data-book-id", "book-a")
  el.setAttribute("data-scan-token", "token-a")
  el.setAttribute("data-scan-cache-eligible", "true")
  const storage = {
    getItem() { throw new Error("disabled") },
    setItem() { throw new Error("disabled") },
  }

  withStorage(storage, () => {
    const {pushed, handlers} = mount(el)
    assert.deepEqual(pushed, [])
    assert.doesNotThrow(() => handlers.store_chapter_scan(scanPayload()))

    audio.currentTime = 2
    clickChild(el, {"data-mark-start": ""})
    assert.deepEqual(pushed, [["mark_start", {position_ms: 2000}]])
  })
})

test("a successful unmark focuses the next row's unmark button", () => {
  const {el} = frame()
  const marks = new FakeElement()
  marks.attributes.id = "chapter-marks"
  const firstRow = new FakeElement()
  firstRow.kind = "li"
  const secondRow = new FakeElement()
  secondRow.kind = "li"
  const first = new FakeElement()
  first.attributes["data-unmark"] = ""
  const second = new FakeElement()
  second.attributes["data-unmark"] = ""
  firstRow.children = [first]
  first.parent = firstRow
  secondRow.children = [second]
  second.parent = secondRow
  marks.children = [firstRow, secondRow]
  firstRow.parent = marks
  secondRow.parent = marks
  el.children.push(marks)
  marks.parent = el

  const previousDocument = globalThis.document
  globalThis.document = {
    activeElement: first,
    body: new FakeElement(),
    contains: (element) => Boolean(element),
  }
  first.focus()
  const {hook} = mount(el)

  hook.beforeUpdate()
  first.parent = null
  globalThis.document.contains = (element) => element !== first
  globalThis.document.activeElement = globalThis.document.body
  hook.updated()

  assert.equal(globalThis.document.activeElement, second)
  if (previousDocument === undefined) delete globalThis.document
  else globalThis.document = previousDocument
})

test("a removed draft moves unmark focus to the operation status", () => {
  const {el} = frame()
  const marks = new FakeElement()
  marks.attributes.id = "chapter-marks"
  const row = new FakeElement()
  row.kind = "li"
  const unmark = new FakeElement()
  unmark.attributes["data-unmark"] = ""
  const status = new FakeElement()
  status.attributes.id = "chapter-operation-status"
  row.children = [unmark]
  unmark.parent = row
  marks.children = [row]
  row.parent = marks
  el.children.push(marks, status)
  marks.parent = el
  status.parent = el
  const previousDocument = globalThis.document
  globalThis.document = {activeElement: unmark, body: new FakeElement(), contains: () => false}
  const {hook} = mount(el)
  hook.beforeUpdate()
  el.children = [status]
  globalThis.document.activeElement = globalThis.document.body
  hook.updated()
  assert.equal(globalThis.document.activeElement, status)
  if (previousDocument === undefined) delete globalThis.document
  else globalThis.document = previousDocument
})

test("a removed save or restore control moves focus to the stable operation status", () => {
  const {el} = frame()
  const operationStatus = new FakeElement()
  operationStatus.attributes.id = "chapter-operation-status"
  const save = new FakeElement()
  save.attributes["data-focus-on-remove"] = ""
  el.children.push(operationStatus, save)
  operationStatus.parent = el
  save.parent = el

  const previousDocument = globalThis.document
  globalThis.document = {
    activeElement: save,
    body: new FakeElement(),
    contains: (element) => Boolean(element),
  }
  const {hook} = mount(el)

  hook.beforeUpdate()
  save.parent = null
  globalThis.document.contains = (element) => element !== save
  globalThis.document.activeElement = globalThis.document.body
  hook.updated()

  assert.equal(globalThis.document.activeElement, operationStatus)
  if (previousDocument === undefined) delete globalThis.document
  else globalThis.document = previousDocument
})

test("destroyed removes the click listener and server event listener", () => {
  const {el} = frame()
  const {hook, removedHandlers} = mount(el)

  hook.destroyed()

  assert.deepEqual(el.listeners["click"], [])
  assert.equal(removedHandlers.length, 1)
})
