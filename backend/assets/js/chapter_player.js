// The chapter helper's player. The playback position lives in the browser,
// so the manual mark reaches the server as the current time of the one
// audio element: a click on the page's own "Mark start here" button is
// pushed as a mark event with the position in milliseconds. A click on a
// preview button seeks the player to just before the previewed position
// and plays it. The buttons are server-rendered and can be patched at any
// time, so the hook listens at its own element for clicks bubbling up
// instead of binding the buttons themselves. The audio element itself is
// never patched, so seeking and playback survive every list update.
export const ChapterPlayer = {
  mounted() {
    this.audio = this.el.querySelector("audio")
    this.onClick = (event) => this.clicked(event)
    this.el.addEventListener("click", this.onClick)
  },
  destroyed() {
    this.el.removeEventListener("click", this.onClick)
  },
  clicked(event) {
    if (!event.target || typeof event.target.closest !== "function") return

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
    if (this.audio && Number.isFinite(ms)) {
      this.audio.currentTime = Math.max(0, ms / 1000 - 2)
      const played = this.audio.play()
      if (played && typeof played.catch === "function") played.catch(() => {})
    }
  },
}
