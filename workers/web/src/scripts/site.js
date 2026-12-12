import { afterLoadAndIdle } from './cockpit-loader.js';
import { initQrDownload } from './qr-download.js';
import { initTheme } from './theme.js';

function initMenu() {
  const header = document.querySelector('[data-site-header]');
  const menu = header?.querySelector('[data-menu-toggle]');
  if (!menu) return;
  menu.hidden = false;
  const close = () => menu.setAttribute('aria-expanded', 'false');
  menu.addEventListener('click', () => {
    menu.setAttribute('aria-expanded', String(menu.getAttribute('aria-expanded') !== 'true'));
  });
  document.addEventListener('click', (event) => {
    if (!header.contains(event.target) || event.target.closest('a')) close();
  });
  document.addEventListener('keydown', (event) => {
    if (event.key !== 'Escape' || menu.getAttribute('aria-expanded') !== 'true') return;
    close();
    menu.focus();
  });
  header.addEventListener('focusout', (event) => {
    if (!header.contains(event.relatedTarget)) close();
  });
}

export function initSite() {
  initMenu();
  initTheme();
  initQrDownload();
  afterLoadAndIdle(window)
    .then(() => import('./interactions.js'))
    .then(({ initInteractions }) => initInteractions())
    .catch((error) => {
      delete document.documentElement.dataset.enhanced;
      console.warn('Optional page interactions unavailable', error);
    });
}
