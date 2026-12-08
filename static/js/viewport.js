// Keep the page above the on-screen keyboard. On iOS, the keyboard covers the bottom of the
// layout viewport instead of shrinking it, and the browser scrolls the whole page to show
// the focused box. So the page's height follows the visual viewport (see --viewport-height
// in base.css), and the box that has focus scrolls into view in its own scroller.
export function initViewport() {
  const viewport = window.visualViewport;
  if (!viewport) return;
  const root = document.documentElement;
  const fit = () => {
    root.style.setProperty("--viewport-height", viewport.height + "px");
    // The browser scrolls the page up to show the focused box. In the layout where the log
    // scrolls, the page itself doesn't scroll. A theme can make the window scroll instead.
    const pageScrolls = root.scrollHeight > root.clientHeight + 1;
    if (!pageScrolls && (window.scrollY || viewport.offsetTop)) window.scrollTo(0, 0);
  };
  viewport.addEventListener("resize", fit);
  viewport.addEventListener("scroll", fit);
  // The keyboard takes a moment to open, and the focused box has to scroll after that
  document.addEventListener("focusin", (e) => {
    if (!e.target.matches("input, textarea")) return;
    setTimeout(() => e.target.scrollIntoView({block: "nearest"}), 300);
  });
  fit();
}
