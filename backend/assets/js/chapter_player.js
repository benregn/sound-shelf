// The chapter helper's player and browser-local scan cache. The hook owns
// delegated preview clicks, local playback feedback, scan elapsed time and
// the localStorage handoff. Server-rendered rows can be patched at any time,
// so controls are never bound directly and the one audio element itself is
// never reset. Browser storage is only a cache: malformed, unavailable or
// stale data is ignored without touching playback or marking.

const STORAGE_PREFIX = "sound-shelf:chapter-scan:v1:"
const SCAN_CACHE_VERSION = 1
const MAX_SCAN_STORAGE_BYTES = 16 * 1024
const PREVIEW_LEAD_MS = 2000

export const ChapterPlayer = {
  mounted() {
    this.audio = null
    this.previewSequence = 0
    this.previewSettled = true
    this.scanStartedAt = null
    this.scanTimer = null
    this.requestedScanTokens = new Set()
    this.focusCapture = null

    this.onClick = (event) => this.clicked(event)
    this.onMediaError = () => this.mediaError()
    this.el.addEventListener("click", this.onClick)
    this.bindAudio()

    if (typeof this.handleEvent === "function") {
      this.storeScanEvent = this.handleEvent("store_chapter_scan", (payload) => {
        this.storeChapterScan(payload)
      })
    }

    this.maybeLoadChapterScan()
    this.updateScanTimer()
  },

  reconnected() {
    this.requestedScanTokens = new Set()
    this.maybeLoadChapterScan()
    this.updateScanTimer()
  },

  beforeUpdate() {
    this.captureFocusFallback()
  },

  updated() {
    this.bindAudio()
    this.maybeLoadChapterScan()
    this.updateScanTimer()
    this.restoreFocusFallback()
  },

  destroyed() {
    this.el.removeEventListener("click", this.onClick)
    if (this.audio && typeof this.audio.removeEventListener === "function") {
      this.audio.removeEventListener("error", this.onMediaError)
    }
    if (this.storeScanEvent && typeof this.removeHandleEvent === "function") {
      this.removeHandleEvent(this.storeScanEvent)
    }
    this.clearScanTimer()
  },

  bindAudio() {
    const audio = this.el.querySelector("audio")
    if (audio === this.audio) return
    if (this.audio) this.audio.removeEventListener("error", this.onMediaError)
    this.audio = audio
    this.previewSequence += 1
    this.previewSettled = true
    if (this.audio) this.audio.addEventListener("error", this.onMediaError)
  },

  clicked(event) {
    if (!event.target || typeof event.target.closest !== "function") return

    const scan = event.target.closest("[data-scan-button]")
    if (scan && this.el.contains(scan)) {
      this.scanStartedAt = this.now()
    }

    const mark = event.target.closest("[data-mark-start]")
    if (mark && this.el.contains(mark)) {
      this.markHere()
      return
    }

    const preview = event.target.closest("[data-preview-ms]")
    if (preview && this.el.contains(preview)) {
      this.preview(preview)
    }
  },

  markHere() {
    const seconds = this.audio && this.audio.currentTime
    if (Number.isFinite(seconds)) {
      this.pushEvent("mark_start", {position_ms: Math.floor(seconds * 1000)})
    }
  },

  preview(button) {
    const ms = Number(button.getAttribute("data-preview-ms"))
    if (!this.audio || !Number.isFinite(ms)) return

    this.previewSequence += 1
    const sequence = this.previewSequence
    this.previewSettled = false
    const boundary = formatBoundary(ms)

    this.setPlayerStatus(`Previewing the boundary at ${boundary}…`)
    this.audio.currentTime = Math.max(0, ms / 1000 - PREVIEW_LEAD_MS / 1000)

    let played
    try {
      played = this.audio.play()
    } catch (_error) {
      this.finishPreview(sequence, false, boundary)
      return
    }

    if (played && typeof played.then === "function") {
      played.then(
        () => this.finishPreview(sequence, true, boundary),
        () => this.finishPreview(sequence, false, boundary),
      )
    } else if (played && typeof played.catch === "function") {
      played.catch(() => this.finishPreview(sequence, false, boundary))
      this.finishPreview(sequence, true, boundary)
    } else {
      this.finishPreview(sequence, true, boundary)
    }
  },

  finishPreview(sequence, started, boundary) {
    if (sequence !== this.previewSequence) return

    this.previewSettled = true
    if (started) {
      this.setPlayerStatus(`Playback started for the boundary at ${boundary}.`)
    } else {
      this.setPlayerStatus(`The preview at ${boundary} did not start. Use the player controls or try Preview again.`)
    }
  },

  mediaError() {
    if (!this.previewSettled) {
      this.previewSettled = true
      this.setPlayerStatus("The preview did not start. Use the player controls or try Preview again.")
    }
  },

  setPlayerStatus(message) {
    const status = this.find("[data-player-status]")
    if (status) status.textContent = message
  },

  captureFocusFallback() {
    if (typeof document === "undefined") {
      this.focusCapture = null
      return
    }

    const active = document.activeElement
    if (!active || !this.el.contains(active)) {
      this.focusCapture = null
      return
    }

    const unmark = typeof active.closest === "function" && active.closest("[data-unmark]")
    if (unmark) {
      const rows = this.all("#chapter-marks li")
      const row = unmark.closest("li")
      this.focusCapture = {
        kind: "unmark",
        element: unmark,
        index: Math.max(0, rows.indexOf(row)),
      }
      return
    }

    if (typeof active.matches === "function" && active.matches("[data-focus-on-remove]")) {
      this.focusCapture = {kind: "operation", element: active}
    } else {
      this.focusCapture = null
    }
  },

  restoreFocusFallback() {
    const capture = this.focusCapture
    this.focusCapture = null
    if (!capture || typeof document === "undefined") return
    if (document.contains(capture.element)) return

    const active = document.activeElement
    if (active && active !== document.body && active !== capture.element) return

    const target = capture.kind === "unmark" ? this.unmarkFallback(capture.index) : this.find("#chapter-operation-status")
    if (target && typeof target.focus === "function") target.focus()
  },

  unmarkFallback(index) {
    const buttons = this.all("#chapter-marks [data-unmark]")
    if (buttons.length > 0) return buttons[Math.min(index, buttons.length - 1)]
    return this.find("[data-mark-start]") || this.find("#chapter-operation-status")
  },

  maybeLoadChapterScan() {
    if (this.el.getAttribute("data-scan-cache-eligible") !== "true") {
      this.requestedScanTokens.clear()
      return
    }

    const bookId = this.el.getAttribute("data-book-id")
    const token = this.el.getAttribute("data-scan-token")
    if (!bookId || !token) return

    const requestKey = `${bookId}:${token}`
    if (this.requestedScanTokens.has(requestKey)) return
    this.requestedScanTokens.add(requestKey)

    const scan = this.readChapterScan(storageKey(bookId), token)
    if (scan) this.pushEvent("load_chapter_scan", scan)
  },

  readChapterScan(key, token) {
    const storage = localStorageIfAvailable()
    if (!storage) return null

    let raw
    try {
      raw = storage.getItem(key)
    } catch (_error) {
      return null
    }

    if (!raw || utf8Length(raw) > MAX_SCAN_STORAGE_BYTES) return null

    let parsed
    try {
      parsed = JSON.parse(raw)
    } catch (_error) {
      return null
    }

    if (!validScanPayload(parsed) || parsed.master_token !== token) return null
    return parsed
  },

  storeChapterScan(payload) {
    if (!validScanPayload(payload)) return
    if (payload.book_id !== this.el.getAttribute("data-book-id")) return
    if (payload.master_token !== this.el.getAttribute("data-scan-token")) return

    const storage = localStorageIfAvailable()
    if (!storage) return

    let serialized
    try {
      serialized = JSON.stringify(scanStorageValue(payload))
    } catch (_error) {
      return
    }

    if (utf8Length(serialized) > MAX_SCAN_STORAGE_BYTES) return

    try {
      storage.setItem(storageKey(payload.book_id), serialized)
    } catch (_error) {
      // Storage can be disabled or full. The scan itself is already usable.
    }
  },

  updateScanTimer() {
    if (this.el.getAttribute("data-scan-running") === "true") {
      if (!this.scanStartedAt) this.scanStartedAt = this.now()
      if (!this.scanTimer && typeof setInterval === "function") {
        this.scanTimer = setInterval(() => this.renderScanElapsed(), 1000)
      }
      this.renderScanElapsed()
    } else {
      this.clearScanTimer()
    }
  },

  renderScanElapsed() {
    const elapsed = this.find("[data-scan-elapsed]")
    if (!elapsed || !this.scanStartedAt) return

    const seconds = Math.max(0, Math.floor((this.now() - this.scanStartedAt) / 1000))
    elapsed.textContent = `${seconds} s elapsed`
  },

  clearScanTimer() {
    if (this.scanTimer && typeof clearInterval === "function") clearInterval(this.scanTimer)
    this.scanTimer = null
    this.scanStartedAt = null
  },

  now() {
    if (typeof performance !== "undefined" && performance && typeof performance.now === "function") {
      return performance.now()
    }
    return Date.now()
  },

  find(selector) {
    if (typeof this.el.querySelector !== "function") return null
    return this.el.querySelector(selector)
  },

  all(selector) {
    if (typeof this.el.querySelectorAll !== "function") return []
    return Array.from(this.el.querySelectorAll(selector))
  },
}

function storageKey(bookId) {
  return `${STORAGE_PREFIX}${bookId}`
}

function localStorageIfAvailable() {
  try {
    if (typeof window === "undefined" || !window.localStorage) return null
    return window.localStorage
  } catch (_error) {
    return null
  }
}

function validScanPayload(payload) {
  if (!payload || typeof payload !== "object") return false
  if (payload.version !== SCAN_CACHE_VERSION) return false
  if (typeof payload.book_id !== "string" || payload.book_id.length === 0) return false
  if (typeof payload.master_token !== "string" || payload.master_token.length === 0) return false
  if (!Array.isArray(payload.positions_ms) || payload.positions_ms.length > 150) return false
  if (!payload.positions_ms.every((position) => Number.isInteger(position) && position > 0)) return false
  if (!Number.isInteger(payload.total) || payload.total < payload.positions_ms.length) return false
  if (typeof payload.truncated !== "boolean") return false
  if (payload.truncated && payload.total <= payload.positions_ms.length) return false
  return true
}

function utf8Length(value) {
  if (typeof TextEncoder !== "undefined") return new TextEncoder().encode(value).length
  return value.length
}

function scanStorageValue(payload) {
  return {
    version: SCAN_CACHE_VERSION,
    book_id: payload.book_id,
    master_token: payload.master_token,
    positions_ms: payload.positions_ms,
    total: payload.total,
    truncated: payload.truncated,
  }
}

function formatBoundary(ms) {
  const seconds = Math.floor(ms / 1000)
  const milliseconds = ms % 1000
  const hours = Math.floor(seconds / 3600)
  const minutes = Math.floor(seconds / 60) % 60
  const rest = seconds % 60
  const base = hours > 0 ? `${hours}:${pad2(minutes)}:${pad2(rest)}` : `${minutes}:${pad2(rest)}`
  return milliseconds === 0 ? base : `${base}.${String(milliseconds).padStart(3, "0")}`
}

function pad2(number) {
  return String(number).padStart(2, "0")
}
