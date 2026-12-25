(() => {
  const systemTheme = () => matchMedia("(prefers-color-scheme: dark)").matches ? "dark" : "light";

  const readTheme = () => {
    try {
      return localStorage.getItem("phx:theme");
    } catch {
      return null;
    }
  };

  const writeTheme = (theme) => {
    try {
      if (theme === "system") {
        localStorage.removeItem("phx:theme");
      } else {
        localStorage.setItem("phx:theme", theme);
      }
    } catch {
      // Theme changes still apply when browser storage is unavailable.
    }
  };

  const setTheme = (theme) => {
    writeTheme(theme);
    if (theme === "system") {
      document.documentElement.setAttribute("data-theme", systemTheme());
      document.documentElement.setAttribute("data-theme-source", "system");
    } else {
      document.documentElement.setAttribute("data-theme", theme);
      document.documentElement.setAttribute("data-theme-source", "user");
    }
  };
  if (!document.documentElement.hasAttribute("data-theme")) {
    setTheme(readTheme() || "system");
  }
  window.addEventListener("storage", (e) => e.key === "phx:theme" && setTheme(e.newValue || "system"));
  window.addEventListener("phx:set-theme", (e) => setTheme(e.target.dataset.phxTheme));

  matchMedia("(prefers-color-scheme: dark)").addEventListener("change", (e) => {
    if (document.documentElement.getAttribute("data-theme-source") === "system") {
      document.documentElement.setAttribute("data-theme", systemTheme());
    }
  });
})();
