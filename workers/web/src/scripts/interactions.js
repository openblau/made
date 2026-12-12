import { staticReason } from './cockpit-loader.js';

export function clampIndex(value, length) {
  return Math.max(0, Math.min(Math.max(length - 1, 0), value));
}

function initHeader() {
  const header = document.querySelector('[data-site-header]');
  if (!header) return;
  let queued = false;
  let scrolled;
  const update = () => {
    const next = window.scrollY > 24;
    if (next !== scrolled) {
      scrolled = next;
      header.dataset.scrolled = String(next);
    }
    queued = false;
  };
  window.addEventListener('scroll', () => {
    if (queued) return;
    queued = true;
    requestAnimationFrame(update);
  }, { passive: true });
  update();
}

function initSky() {
  const sky = document.querySelector('.hero__sky');
  if (!sky || typeof IntersectionObserver !== 'function') return;
  const observer = new IntersectionObserver(([entry]) => {
    sky.toggleAttribute('data-paused', !entry.isIntersecting);
  });
  observer.observe(sky);
}

function initGlass() {
  if (staticReason(window) || !window.IntersectionObserver || !window.ResizeObserver) return;
  const simple = matchMedia('(prefers-reduced-motion: reduce), (prefers-contrast: more), (prefers-reduced-transparency: reduce), (forced-colors: active)');
  function load() {
    if (simple.matches) return;
    simple.removeEventListener('change', load);
    import('./glass-controls.ts').then(({ initGlassControls }) => initGlassControls(simple))
      .catch((error) => console.warn('Using CSS glass', error));
  }
  simple.addEventListener('change', load);
  load();
}

function revealOnce(elements, options) {
  if (typeof IntersectionObserver !== 'function') {
    for (const element of elements) element.dataset.revealed = 'true';
    return;
  }
  const observer = new IntersectionObserver((entries) => {
    for (const entry of entries) {
      if (!entry.isIntersecting) continue;
      const target = entry.target;
      target.dataset.revealed = 'true';
      if (target.hasAttribute('data-reveal')) {
        target.addEventListener('animationend', () => {
          if (target.dataset.revealed === 'true') target.dataset.revealed = 'done';
        }, { once: true });
      }
      observer.unobserve(target);
    }
  }, options);
  for (const element of elements) observer.observe(element);
}

function selectionGlass(root) {
  const controls = root.querySelector('[role="tablist"]');
  const glass = document.createElement('span');
  glass.dataset.glassHighlight = '';
  glass.className = 'selection-glass';
  glass.setAttribute('aria-hidden', 'true');
  const reduced = matchMedia('(prefers-reduced-motion: reduce)');
  const easing = getComputedStyle(root).getPropertyValue('--ease-in-out').trim();
  let motion;
  reduced.addEventListener('change', () => motion?.cancel());

  return (button, animate) => {
    if (glass.parentElement === button) return;
    // Start from the visible glass, including a move interrupted mid-flight.
    const from = animate && !reduced.matches && glass.isConnected && glass.getBoundingClientRect();
    motion?.cancel();
    button.append(glass);
    // Nesting in the destination keeps the resting size and position exact
    // when the sidebar wraps or the workflow labels change width.
    if (controls.hasAttribute('data-lens')) {
      controls.dispatchEvent(new Event('glass-select'));
      return;
    }
    if (!from || !glass.animate) return;
    const to = glass.getBoundingClientRect();
    if (!to.width || !to.height) return;
    const dx = from.left - to.left + (from.width - to.width) / 2;
    const dy = from.top - to.top + (from.height - to.height) / 2;
    const stretchX = Math.min(0.12, Math.abs(dx) / to.width * 0.08);
    const stretchY = Math.min(0.18, Math.abs(dy) / to.height * 0.1);
    motion = glass.animate([
      { transform: `translate(${dx}px, ${dy}px) scale(${from.width / to.width}, ${from.height / to.height})` },
      { transform: `translate(${dx / 2}px, ${dy / 2}px) scale(${1 + stretchX}, ${1 + stretchY})` },
      { transform: 'translate(0, 0) scale(1, 1)' },
    ], { duration: 280, easing });
  };
}

function initShowcase(root) {
  const buttons = [...root.querySelectorAll('button[aria-controls]')];
  const slides = buttons.map((button) => document.getElementById(button.getAttribute('aria-controls')));
  const moveGlass = selectionGlass(root);
  const select = (index, animate = false) => {
    slides.forEach((slide, i) => { slide.hidden = i !== index; });
    buttons.forEach((button, i) => {
      button.setAttribute('aria-selected', String(i === index));
      button.tabIndex = i === index ? 0 : -1;
    });
    moveGlass(buttons[index], animate);
  };

  for (const [index, button] of buttons.entries()) {
    button.id = slides[index].id + '-tab';
    slides[index].setAttribute('role', 'tabpanel');
    slides[index].setAttribute('aria-labelledby', button.id);
    button.addEventListener('click', (event) => select(index, event.detail > 0));
    button.addEventListener('keydown', (event) => {
      const destinations = {
        ArrowLeft: index - 1,
        ArrowRight: index + 1,
        ArrowUp: index - 1,
        ArrowDown: index + 1,
        Home: 0,
        End: buttons.length - 1,
      };
      if (!Object.hasOwn(destinations, event.key)) return;
      event.preventDefault();
      const next = clampIndex(destinations[event.key], buttons.length);
      select(next);
      buttons[next].focus();
    });
  }
  // Keep direct links to individual workflows and sidebar tools working.
  const fromHash = () => {
    const index = slides.findIndex((slide) => '#' + slide.id === location.hash);
    if (index < 0) return;
    select(index);
    root.closest('section').scrollIntoView({ behavior: 'instant' });
  };
  select(buttons.findIndex((button) => button.getAttribute('aria-selected') === 'true'));
  fromHash();
  window.addEventListener('hashchange', fromHash);
}

function initPreview() {
  const dialog = document.querySelector('[data-preview]');
  if (!dialog?.showModal) return;
  const viewport = dialog.querySelector('.preview__image');
  const zoom = dialog.querySelector('[data-zoom]');
  for (const button of document.querySelectorAll('[data-expand]')) {
    const source = button.closest('.product-shot').querySelector('img');
    button.hidden = false;
    button.addEventListener('click', () => {
      const image = new Image();
      image.src = source.currentSrc || source.src;
      image.alt = source.alt;
      viewport.replaceChildren(image);
      zoom.setAttribute('aria-pressed', 'false');
      dialog.showModal();
    });
  }
  zoom.addEventListener('click', () => {
    zoom.setAttribute('aria-pressed', String(zoom.getAttribute('aria-pressed') !== 'true'));
  });
  dialog.querySelector('[data-close]').addEventListener('click', () => dialog.close());
  dialog.addEventListener('click', (event) => {
    if (event.target === dialog) dialog.close();
  });
}

function initCopyCommands() {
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
}

export function initInteractions() {
  const reducedMotion = window.matchMedia('(prefers-reduced-motion: reduce)').matches;
  document.documentElement.dataset.enhanced = 'true';
  document.documentElement.dataset.motion = reducedMotion ? 'reduced' : 'ready';
  initHeader();
  initSky();
  if (!reducedMotion) {
    revealOnce(document.querySelectorAll('[data-reveal]'), { threshold: 0.12, rootMargin: '0px 0px -7% 0px' });
  }
  for (const root of document.querySelectorAll('[data-showcase]')) initShowcase(root);
  initPreview();
  // Avoid fetching all the full-resolution workspace images on first paint.
  revealOnce(document.querySelectorAll('[data-capture]'), { rootMargin: '240px 0px' });
  initCopyCommands();
  // Links and tabs work immediately, including without WebGL.
  initGlass();
}
