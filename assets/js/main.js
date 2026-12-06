/* DSH SuperAgent — site interactions (no dependencies) */
(function () {
  "use strict";
  window.__dsaReady = true;

  var $ = function (sel, ctx) { return (ctx || document).querySelector(sel); };
  var $$ = function (sel, ctx) { return Array.prototype.slice.call((ctx || document).querySelectorAll(sel)); };
  var reduceMotion = window.matchMedia && window.matchMedia("(prefers-reduced-motion: reduce)").matches;

  /* Year ------------------------------------------------------------------ */
  var year = $("#year");
  if (year) year.textContent = String(new Date().getFullYear());

  /* Sticky header --------------------------------------------------------- */
  var header = $(".site-header");
  var onScroll = function () {
    if (!header) return;
    header.classList.toggle("is-scrolled", window.scrollY > 8);
  };
  onScroll();
  window.addEventListener("scroll", onScroll, { passive: true });

  /* Mobile navigation ----------------------------------------------------- */
  var toggle = $(".menu-toggle");
  var nav = $("#site-nav");

  var setMenu = function (open) {
    if (!toggle || !nav) return;
    toggle.setAttribute("aria-expanded", open ? "true" : "false");
    toggle.setAttribute("aria-label", open ? "收起导航菜单" : "展开导航菜单");
    nav.classList.toggle("is-open", open);
  };

  if (toggle && nav) {
    toggle.addEventListener("click", function () {
      setMenu(toggle.getAttribute("aria-expanded") !== "true");
    });
    $$("a", nav).forEach(function (link) {
      link.addEventListener("click", function () { setMenu(false); });
    });
    document.addEventListener("keydown", function (event) {
      if (event.key === "Escape") setMenu(false);
    });
    document.addEventListener("click", function (event) {
      if (!nav.classList.contains("is-open")) return;
      if (nav.contains(event.target) || toggle.contains(event.target)) return;
      setMenu(false);
    });
    window.addEventListener("resize", function () {
      if (window.innerWidth > 920) setMenu(false);
    });
  }

  /* Scroll reveal --------------------------------------------------------- */
  var revealItems = $$(".reveal");
  if (!("IntersectionObserver" in window) || reduceMotion) {
    revealItems.forEach(function (el) { el.classList.add("is-in"); });
  } else {
    var io = new IntersectionObserver(function (entries) {
      entries.forEach(function (entry) {
        if (entry.isIntersecting) {
          entry.target.classList.add("is-in");
          io.unobserve(entry.target);
        }
      });
    }, { threshold: 0.12, rootMargin: "0px 0px -8% 0px" });
    revealItems.forEach(function (el) { io.observe(el); });
    /* Never leave content hidden if something goes wrong. */
    window.setTimeout(function () {
      revealItems.forEach(function (el) {
        var rect = el.getBoundingClientRect();
        if (rect.top < window.innerHeight) el.classList.add("is-in");
      });
    }, 1200);
  }

  /* Copy to clipboard ----------------------------------------------------- */
  var copyText = function (text) {
    if (navigator.clipboard && window.isSecureContext) {
      return navigator.clipboard.writeText(text);
    }
    return new Promise(function (resolve, reject) {
      var area = document.createElement("textarea");
      area.value = text;
      area.setAttribute("readonly", "");
      area.style.position = "fixed";
      area.style.top = "-1000px";
      area.style.opacity = "0";
      document.body.appendChild(area);
      area.select();
      var ok = false;
      try { ok = document.execCommand("copy"); } catch (err) { ok = false; }
      document.body.removeChild(area);
      if (ok) resolve(); else reject(new Error("copy failed"));
    });
  };

  var flashCopied = function (button) {
    var label = $(".copy-label", button);
    var original = label ? label.textContent : "";
    button.classList.add("is-copied");
    if (label) label.textContent = "已复制";
    window.setTimeout(function () {
      button.classList.remove("is-copied");
      if (label) label.textContent = original || "复制";
    }, 1800);
  };

  $$(".copy-btn").forEach(function (button) {
    button.addEventListener("click", function () {
      var text = button.getAttribute("data-copy");
      var targetSelector = button.getAttribute("data-copy-target");
      if (!text && targetSelector) {
        var target = $(targetSelector);
        text = target ? target.innerText : "";
      }
      if (!text) return;
      copyText(text).then(function () { flashCopied(button); }).catch(function () {
        button.blur();
        window.prompt("复制下面的内容：", text);
      });
    });
  });

  /* Deploy tabs ----------------------------------------------------------- */
  var tabs = $$("[role=tab]");
  var activateTab = function (tab, focus) {
    tabs.forEach(function (item) {
      var selected = item === tab;
      item.classList.toggle("is-active", selected);
      item.setAttribute("aria-selected", selected ? "true" : "false");
      item.setAttribute("tabindex", selected ? "0" : "-1");
      var pane = document.getElementById(item.getAttribute("aria-controls"));
      if (pane) {
        pane.classList.toggle("is-active", selected);
        if (selected) pane.removeAttribute("hidden");
        else pane.setAttribute("hidden", "");
      }
    });
    if (focus) tab.focus();
  };

  tabs.forEach(function (tab, index) {
    tab.addEventListener("click", function () { activateTab(tab, false); });
    tab.addEventListener("keydown", function (event) {
      var next = null;
      if (event.key === "ArrowRight") next = tabs[(index + 1) % tabs.length];
      if (event.key === "ArrowLeft") next = tabs[(index - 1 + tabs.length) % tabs.length];
      if (event.key === "Home") next = tabs[0];
      if (event.key === "End") next = tabs[tabs.length - 1];
      if (next) {
        event.preventDefault();
        activateTab(next, true);
      }
    });
  });

  /* Scrollspy ------------------------------------------------------------- */
  var navLinks = $$(".site-nav a[href^='#']");
  var sectionPairs = navLinks.map(function (link) {
    return { link: link, el: document.getElementById(link.getAttribute("href").slice(1)) };
  }).filter(function (pair) { return pair.el; });

  var updateSpy = function () {
    if (!sectionPairs.length) return;
    var probe = window.scrollY + Math.min(window.innerHeight * 0.35, 360);
    var current = null;
    sectionPairs.forEach(function (pair) {
      var top = pair.el.getBoundingClientRect().top + window.scrollY;
      if (top <= probe && top + pair.el.offsetHeight > probe) current = pair;
    });
    sectionPairs.forEach(function (pair) {
      var match = current === pair;
      pair.link.classList.toggle("is-current", match);
      if (match) pair.link.setAttribute("aria-current", "true");
      else pair.link.removeAttribute("aria-current");
    });
  };

  updateSpy();
  window.addEventListener("scroll", updateSpy, { passive: true });
  window.addEventListener("resize", updateSpy);
})();
