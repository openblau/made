import { afterLoadAndIdle } from './cockpit-loader.js';
import { initQrDownload } from './qr-download.js';
import { initTheme } from './theme.js';

export function initSite() {
  initTheme();
  initQrDownload();
  const status = document.querySelector('[data-copy-status]');
  for (const button of document.querySelectorAll('[data-copy-command]')) {
    const code = button.closest('.brew-install__block').querySelector('code');
    let reset;
    button.hidden = false;
    button.addEventListener('click', async () => {
      clearTimeout(reset);
      try {
        await navigator.clipboard.writeText(code.textContent);
        button.dataset.copied = '';
        status.textContent = `Copied ${code.textContent}`;
      } catch {
        const selection = window.getSelection();
        selection.selectAllChildren(code);
        delete button.dataset.copied;
        status.textContent = 'Command selected. Use your device’s Copy action.';
      }
      reset = setTimeout(() => { delete button.dataset.copied; }, 2000);
    });
  }
  afterLoadAndIdle(window)
    .then(() => import('./interactions.js'))
    .then(({ initInteractions }) => initInteractions())
    .catch((error) => console.warn('Optional page interactions unavailable', error));
}
