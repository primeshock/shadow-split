/** Tailwind v3, build-time only (see ../CLAUDE.md "Frontend build" section).
 * Scans the real source files under src/ for class usage (src/index.html,
 * src/js/panel.js, and whatever new page/component files Phase B adds).
 * `prefix: 'tw-'` keeps every generated utility namespaced so it can never
 * collide with the ~690 lines of hand-written panel CSS (src/styles/panel.css)
 * (e.g. the existing `.grid` layout class).
 * `preflight: false` because panel.css already resets box-sizing etc.; we
 * don't want two resets fighting.
 * Colors are mapped onto the panel's existing CSS variables (set in
 * src/styles/panel.css's `:root{...}`) so `tw-bg-card`, `tw-text-mut`,
 * `tw-border-line`, etc. stay in sync with the live theme/palette switcher
 * instead of hardcoding colors Tailwind would otherwise own.
 */
module.exports = {
  content: ['./src/**/*.{html,js}'],
  prefix: 'tw-',
  corePlugins: {
    preflight: false,
  },
  theme: {
    extend: {
      colors: {
        bg: 'var(--bg)',
        bg2: 'var(--bg2)',
        card: 'var(--card)',
        card2: 'var(--card2)',
        line: 'var(--line)',
        tx: 'var(--tx)',
        mut: 'var(--mut)',
        acc: 'var(--acc)',
        acc2: 'var(--acc2)',
        ok: 'var(--ok)',
        warn: 'var(--warn)',
        bad: 'var(--bad)',
      },
      borderRadius: {
        panel: 'var(--r)',
      },
      boxShadow: {
        panel: 'var(--shadow)',
        ring: 'var(--ring)',
      },
    },
  },
  plugins: [],
};
