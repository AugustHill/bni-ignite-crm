// Light / Dark for the whole site. Follows the device until someone picks
// with the button, then remembers the pick on that device.
(function () {
  const KEY = 'theme';
  const root = document.documentElement;
  const media = window.matchMedia('(prefers-color-scheme: dark)');
  const saved = () => { try { return localStorage.getItem(KEY); } catch (e) { return null; } };
  let button = null;

  function apply(theme) {
    root.dataset.theme = theme;
    if (button) button.textContent = theme === 'dark' ? '\u2600 Light mode' : '\u263D Dark mode';
  }

  apply(saved() || (media.matches ? 'dark' : 'light'));
  media.addEventListener('change', () => { if (!saved()) apply(media.matches ? 'dark' : 'light'); });

  document.addEventListener('DOMContentLoaded', () => {
    button = document.createElement('button');
    button.type = 'button';
    button.className = 'theme-toggle';
    button.addEventListener('click', () => {
      const next = root.dataset.theme === 'dark' ? 'light' : 'dark';
      try { localStorage.setItem(KEY, next); } catch (e) { /* private window: just this page */ }
      apply(next);
    });
    document.body.appendChild(button);
    apply(root.dataset.theme);
  });
})();
