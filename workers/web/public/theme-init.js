(() => {
  const root = document.documentElement;
  root.dataset.enhanced = 'pending';
  let stored = null;
  try {
    const value = window.localStorage.getItem('made-theme');
    if (value === 'light' || value === 'dark') stored = value;
  } catch {
    stored = null;
  }
  const theme = stored ?? (window.matchMedia('(prefers-color-scheme: dark)').matches ? 'dark' : 'light');
  root.dataset.theme = theme;
  root.dataset.themeSource = stored ? 'user' : 'system';
  document.querySelector('meta[name="color-scheme"]').content = theme;
  const image = new Image();
  image.fetchPriority = 'high';
  image.src = document.currentScript.dataset.workspace + theme + '.webp';
  for (const meta of document.querySelectorAll('meta[data-theme-color]')) {
    meta.media = meta.dataset.themeColor === theme ? 'all' : 'not all';
  }
  // If the module failed, restore the static gallery in the selected theme.
  document.addEventListener('DOMContentLoaded', () => {
    if (root.dataset.enhanced !== 'pending') return;
    for (const source of document.querySelectorAll('source[data-appearance]')) {
      source.media = source.dataset.appearance === theme ? 'all' : 'not all';
    }
    delete root.dataset.enhanced;
  });
})();
