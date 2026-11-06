// The detail page's cover image. A failed image request hides the broken
// image and reveals the hidden fallback, so no broken-image icon stays on
// the page. The failure is scoped to the current image element: a `load`
// event or a replacement element that completes successfully clears it
// and reveals the image, while an unrelated patch against the still
// broken element keeps the fallback. An image that already failed before
// the hook mounted, or whose element is patched later, is caught by the
// completeness check.
export const CoverImage = {
  mounted() {
    this.failed = false
    this.onError = () => this.fail()
    this.onLoad = () => this.succeed()
    this.bind()
  },
  updated() {
    this.bind()
  },
  destroyed() {
    this.unbind()
  },
  bind() {
    const img = this.el.querySelector("img")

    if (img !== this.img) {
      // A new image element is a fresh request: a previous failure does
      // not carry into it.
      this.unbind()
      this.img = img
      this.failed = false
      if (img) {
        img.addEventListener("error", this.onError)
        img.addEventListener("load", this.onLoad)
      }
    }

    this.fallback = this.el.querySelector("[data-cover-fallback]")

    if (img && img.complete) {
      // A completed request decides the element once: decoded shows the
      // image, undecoded shows the fallback. This keeps the fallback on
      // unrelated patches while the element is still broken and clears
      // it when a patched-in element already decoded.
      this.failed = img.naturalWidth === 0
    }

    if (this.failed) this.showFallback()
    else this.showImage()
  },
  unbind() {
    if (this.img) {
      this.img.removeEventListener("error", this.onError)
      this.img.removeEventListener("load", this.onLoad)
      this.img = null
    }
  },
  fail() {
    this.failed = true
    this.showFallback()
  },
  succeed() {
    this.failed = false
    this.showImage()
  },
  showImage() {
    if (this.img) this.img.hidden = false
    if (this.fallback) this.fallback.hidden = true
  },
  showFallback() {
    if (this.img) this.img.hidden = true
    if (this.fallback) this.fallback.hidden = false
  },
}
