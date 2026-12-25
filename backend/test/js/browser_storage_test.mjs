// Browser storage can be disabled wholesale. LiveView still receives a
// working page-local object then, while nothing is written to browser storage.
//
// Run with: node --test test/js/*_test.mjs
import test from "node:test"
import assert from "node:assert/strict"

import {browserStorage} from "../../assets/js/browser_storage.js"

test("working browser storage is used and the probe is removed", () => {
  const values = new Map()
  const storage = {
    setItem(key, value) { values.set(key, String(value)) },
    removeItem(key) { values.delete(key) },
    getItem(key) { return values.get(key) ?? null },
  }

  withWindow({localStorage: storage}, () => {
    assert.equal(browserStorage("localStorage"), storage)
    assert.equal(values.has("sound-shelf-storage-probe"), false)
  })
})

test("disabled browser storage falls back to page-local memory", () => {
  const disabled = {
    setItem() { throw new Error("disabled") },
    removeItem() { throw new Error("disabled") },
    getItem() { throw new Error("disabled") },
  }

  withWindow({sessionStorage: disabled}, () => {
    const storage = browserStorage("sessionStorage")
    assert.notEqual(storage, disabled)
    storage.setItem("key", "value")
    assert.equal(storage.getItem("key"), "value")
    storage.removeItem("key")
    assert.equal(storage.getItem("key"), null)
  })
})

test("a storage reader that throws also falls back", () => {
  const brokenReads = {
    setItem() {},
    removeItem() {},
    getItem() { throw new Error("denied") },
  }

  withWindow({localStorage: brokenReads}, () => {
    const storage = browserStorage("localStorage")
    assert.notEqual(storage, brokenReads)
    storage.setItem("key", "value")
    assert.equal(storage.getItem("key"), "value")
  })
})

test("a storage accessor that throws also falls back", () => {
  withWindow({}, () => {
    Object.defineProperty(globalThis.window, "localStorage", {
      configurable: true,
      get() { throw new Error("denied") },
    })

    const storage = browserStorage("localStorage")
    storage.setItem("key", "value")
    assert.equal(storage.getItem("key"), "value")
  })
})

function withWindow(value, fun) {
  const previous = globalThis.window
  globalThis.window = value
  try {
    return fun()
  } finally {
    if (previous === undefined) delete globalThis.window
    else globalThis.window = previous
  }
}
