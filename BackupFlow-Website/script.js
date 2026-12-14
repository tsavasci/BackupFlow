function throttle(func, limit) {
  let inThrottle = false;
  return function throttled(...args) {
    if (inThrottle) return;
    func.apply(this, args);
    inThrottle = true;
    setTimeout(() => {
      inThrottle = false;
    }, limit);
  };
}

function resolveI18nValue(dict, path) {
  return path
    .split(".")
    .reduce((acc, key) => (acc == null ? undefined : acc[key]), dict);
}

function initI18n() {
  const languages = window.BF_LANGUAGES || [];
  const translations = window.BF_TRANSLATIONS || {};
  if (!languages.length || !Object.keys(translations).length) return;

  const STORAGE_KEY = "bf_lang";
  const codes = languages.map((l) => l.code);

  const normalizeLanguage = (raw) => {
    if (!raw) return null;
    const cleaned = String(raw).trim().replace(/_/g, "-").toLowerCase();
    const exact = codes.find((c) => c.toLowerCase() === cleaned);
    if (exact) return exact;
    if (
      cleaned.startsWith("zh-hant") ||
      cleaned.startsWith("zh-tw") ||
      cleaned.startsWith("zh-hk") ||
      cleaned.startsWith("zh-mo")
    ) {
      if (codes.includes("zh-Hant")) return "zh-Hant";
    }
    const short = cleaned.slice(0, 2);
    return codes.includes(short) ? short : null;
  };

  const detectInitialLanguage = () => {
    try {
      const urlLang = normalizeLanguage(
        new URLSearchParams(window.location.search).get("lang"),
      );
      if (urlLang) return urlLang;
    } catch (e) {
      /* URLSearchParams unavailable */
    }

    try {
      const saved = normalizeLanguage(localStorage.getItem(STORAGE_KEY));
      if (saved) return saved;
    } catch (e) {
      /* localStorage unavailable */
    }

    const browserLangs = navigator.languages || [navigator.language || "en"];
    for (const bl of browserLangs) {
      const matched = normalizeLanguage(bl);
      if (matched) return matched;
    }
    return "en";
  };

  const applyTranslations = (code) => {
    const dict = translations[code] || translations.en;

    document.querySelectorAll("[data-i18n]").forEach((el) => {
      const value = resolveI18nValue(dict, el.getAttribute("data-i18n"));
      if (typeof value === "string") {
        el.textContent = value;
      }
    });

    document.querySelectorAll("[data-i18n-html]").forEach((el) => {
      const value = resolveI18nValue(dict, el.getAttribute("data-i18n-html"));
      if (typeof value === "string") {
        el.innerHTML = value.replace("{iOS}", '<bdi dir="ltr">iOS</bdi>');
      }
    });

    document.querySelectorAll("[data-lang-src]").forEach((el) => {
      const srcset = el.getAttribute("data-lang-srcset");
      if (srcset) {
        el.srcset = srcset.replaceAll("{lang}", code);
      }
      el.src = el.getAttribute("data-lang-src").replaceAll("{lang}", code);
    });

    document.querySelectorAll("[data-i18n-attr]").forEach((el) => {
      el.getAttribute("data-i18n-attr")
        .split(";")
        .forEach((pair) => {
          const [attr, key] = pair.split(":").map((part) => part.trim());
          if (!attr || !key) return;
          const value = resolveI18nValue(dict, key);
          if (typeof value === "string") {
            el.setAttribute(attr, value);
          }
        });
    });
  };

  const langToggle = document.getElementById("lang-toggle");
  const langMenu = document.getElementById("lang-menu");
  const langSwitcher = document.getElementById("lang-switcher");
  const currentCode = document.getElementById("lang-current-code");
  const currentFlag = document.getElementById("lang-current-flag");

  const closeLangMenu = () => {
    if (!langMenu || !langToggle) return;
    langMenu.classList.remove("open");
    langToggle.setAttribute("aria-expanded", "false");
  };

  const setLanguage = (code) => {
    const meta = languages.find((l) => l.code === code) || languages[0];
    document.documentElement.lang = meta.code;
    document.documentElement.dir = meta.dir || "ltr";
    applyTranslations(meta.code);

    if (currentCode)
      currentCode.textContent = meta.shortCode || meta.code.toUpperCase();
    if (currentFlag && meta.flag) currentFlag.textContent = meta.flag;

    langMenu?.querySelectorAll("[data-lang-code]").forEach((btn) => {
      const isActive = btn.getAttribute("data-lang-code") === meta.code;
      btn.setAttribute("aria-selected", String(isActive));
      btn.classList.toggle("active", isActive);
    });

    document.querySelectorAll("[data-docs-link]").forEach((link) => {
      link.setAttribute("href", `docs/${meta.code}/`);
    });

    try {
      localStorage.setItem(STORAGE_KEY, meta.code);
    } catch (e) {
      /* localStorage unavailable */
    }

    if (typeof window.onBfLanguageChange === "function") {
      window.onBfLanguageChange(meta.code, meta);
    }
  };

  if (langMenu) {
    languages.forEach((lang) => {
      const li = document.createElement("li");
      li.setAttribute("role", "presentation");

      const button = document.createElement("button");
      button.type = "button";
      button.setAttribute("role", "option");
      button.setAttribute("data-lang-code", lang.code);
      button.className = "lang-option";
      button.innerHTML = `<span class="lang-name">${lang.name}</span><span class="lang-option-code">${lang.shortCode || lang.code.toUpperCase()}</span>`;
      button.addEventListener("click", () => {
        setLanguage(lang.code);
        closeLangMenu();
        langToggle?.focus();
      });

      li.appendChild(button);
      langMenu.appendChild(li);
    });
  }

  if (langToggle && langMenu) {
    langToggle.addEventListener("click", (event) => {
      event.stopPropagation();
      const isOpen = langMenu.classList.toggle("open");
      langToggle.setAttribute("aria-expanded", String(isOpen));
    });

    document.addEventListener("click", (event) => {
      if (langSwitcher && !langSwitcher.contains(event.target)) {
        closeLangMenu();
      }
    });

    document.addEventListener("keydown", (event) => {
      if (event.key === "Escape") closeLangMenu();
    });
  }

  setLanguage(detectInitialLanguage());
}

document.addEventListener("DOMContentLoaded", () => {
  initI18n();

  const navbar = document.querySelector(".navbar");
  const navToggle = document.querySelector(".nav-toggle");
  const navMenu = document.querySelector(".nav-menu");

  const setNavbarState = () => {
    if (!navbar) return;
    navbar.classList.toggle("scrolled", window.scrollY > 24);
  };

  setNavbarState();
  window.addEventListener("scroll", throttle(setNavbarState, 50), {
    passive: true,
  });

  const closeMobileMenu = () => {
    if (!navMenu || !navToggle) return;
    navMenu.classList.remove("active");
    navToggle.setAttribute("aria-expanded", "false");
  };

  if (navToggle && navMenu) {
    navToggle.addEventListener("click", () => {
      const isOpen = navMenu.classList.toggle("active");
      navToggle.setAttribute("aria-expanded", String(isOpen));
    });
  }

  document.querySelectorAll('a[href^="#"]').forEach((link) => {
    const href = link.getAttribute("href");
    if (!href || href.length <= 1) return;
    const target = document.querySelector(href);
    if (!target) return;

    link.addEventListener("click", (event) => {
      event.preventDefault();
      target.scrollIntoView({ behavior: "smooth", block: "start" });
      closeMobileMenu();
    });
  });

  document.addEventListener("keydown", (event) => {
    if (event.key === "Escape") closeMobileMenu();
  });

  const prefersReducedMotion = window.matchMedia(
    "(prefers-reduced-motion: reduce)",
  ).matches;

  const revealTargets = document.querySelectorAll(
    ".card, .screenshot-card, .use-case-card, .pricing-card, .download-panel",
  );

  if (
    !prefersReducedMotion &&
    "IntersectionObserver" in window &&
    revealTargets.length > 0
  ) {
    const observer = new IntersectionObserver(
      (entries) => {
        entries.forEach((entry) => {
          if (!entry.isIntersecting) return;
          entry.target.classList.add("is-visible");
          observer.unobserve(entry.target);
        });
      },
      { threshold: 0.08, rootMargin: "0px 0px -24px 0px" },
    );

    revealTargets.forEach((el) => {
      el.classList.add("reveal");
      observer.observe(el);
    });
  }

  // Video showcase controls
  const video = document.getElementById("preview-video");
  const playBtn = document.getElementById("video-toggle-play");
  const soundBtn = document.getElementById("video-toggle-sound");

  if (video && playBtn && soundBtn) {
    const iconPause = playBtn.querySelector(".icon-pause");
    const iconPlay = playBtn.querySelector(".icon-play");
    const iconMuted = soundBtn.querySelector(".icon-muted");
    const iconUnmuted = soundBtn.querySelector(".icon-unmuted");

    playBtn.addEventListener("click", () => {
      if (video.paused) {
        video.play();
        if (iconPlay) iconPlay.style.display = "none";
        if (iconPause) iconPause.style.display = "block";
      } else {
        video.pause();
        if (iconPlay) iconPlay.style.display = "block";
        if (iconPause) iconPause.style.display = "none";
      }
    });

    soundBtn.addEventListener("click", () => {
      video.muted = !video.muted;
      if (video.muted) {
        if (iconMuted) iconMuted.style.display = "block";
        if (iconUnmuted) iconUnmuted.style.display = "none";
      } else {
        if (iconMuted) iconMuted.style.display = "none";
        if (iconUnmuted) iconUnmuted.style.display = "block";
      }
    });
  }
});
