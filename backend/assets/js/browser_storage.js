// LiveView expects working local/session storage objects. When the browser
// disables storage, use page-local memory instead of letting the whole socket
// fail; nothing is persisted and application cache code still treats browser
// storage as unavailable.

export const browserStorage = (name) => {
  try {
    const storage = window[name]
    const probe = "sound-shelf-storage-probe"
    storage.setItem(probe, "1")
    storage.getItem(probe)
    storage.removeItem(probe)
    return storage
  } catch {
    return memoryStorage()
  }
}

const memoryStorage = () => {
  const values = new Map()
  return {
    getItem: (key) => values.has(String(key)) ? values.get(String(key)) : null,
    setItem: (key, value) => { values.set(String(key), String(value)) },
    removeItem: (key) => { values.delete(String(key)) },
  }
}
