import { getGlassEngine, prepareGlassEngine } from '../vendor/liquid-glass/engine';
import { createGlassCanvas, prepareBackdrop } from '../vendor/liquid-glass/dom-snapshot';
import { attachLayer, followGlass, type GlassLayerProps, type GlassOptics } from '../vendor/liquid-glass/layer';
import { attachLens } from '../vendor/liquid-glass/lens';

// Crystal-clear Apple Liquid Glass bezel optics (bilalgursen/liquid-glass):
// physical rounded bezel refraction, spectral edge dispersion, iOS 26 directional
// upper-left / lower-right rim shine, and neutral tint without heavy diffusion.
const cardOptics: GlassOptics = {
  bendMode: 'bezel',
  bendDepth: 0.22,
  refraction: 1.8,
  dispersion: 0.55,
  rimShine: 0.42,
  frostMix: 1,
  frostEdge: 1,
  saturation: 1.5,
  light: 0,
  cursorLight: false,
  shadow: 0,
  borderColor: '#000000',
  borderWidth: 0.5,
  borderAlpha: 0.06,
  outlineColor: '#000000',
  outlineWidth: 0.1,
  outlineAlpha: 0,
  dark: {
    tintColor: '#22242a',
    tint: 0.54,
    borderColor: '#ffffff',
    borderAlpha: 0.1,
    outlineColor: '#000000',
    outlineAlpha: 0.17,
  },
};

// Upstream GlassDialog PANE optics for modal panes and mobile navigation menus.
const paneOptics: GlassOptics = {
  bendMode: 'radial',
  bendDepth: 0.7,
  bendCurve: 12,
  frostMix: 0.89,
  frostEdge: 1.15,
  saturation: 1.5,
  dispersion: 0,
  light: 0,
  cursorLight: false,
  shadow: 0,
  borderColor: '#000000',
  borderWidth: 0.3,
  borderAlpha: 0.08,
  dark: {
    tintColor: '#000000',
    tint: 0.6,
    borderColor: '#ffffff',
    borderAlpha: 0.45,
  },
};

function options(host: HTMLElement): GlassLayerProps {
  // Sample the section behind each surface so scrolling cards never mirror the fixed header.
  const section = '.hero, #capabilities, .companions, .security, .site-footer__flight, .qr-dialog, .preview';
  switch (host.dataset.glass) {
    case 'button':
      if (host.matches('[data-variant="primary"], .site-header__download')) {
        return {
          material: 'tinted',
          optics: { shadow: host.matches('.site-header__download') ? 0.55 : 0.9 },
        };
      }
      if (host.matches('.expand-icon')) {
        return {
          backdrop: '.product-shot',
          trigger: '[data-expand]',
          blur: 0,
          tint: 0.25,
          pull: false,
          optics: {
            saturation: 1.4,
            shadow: 0.6,
            dark: { tintColor: '#12141a', tint: 0.35 },
          },
        };
      }
      return {
        backdrop: section,
        blur: 0,
        tint: 0.22,
        optics: {
          saturation: 1.4,
          dispersion: 0.14,
          shadow: host.closest('dialog') ? 0 : 0.85,
          dark: { tintColor: '#14161c', tint: 0.28 },
        },
      };
    case 'key':
      return {
        backdrop: '.security',
        swell: false,
        blur: 0,
        tint: 0.24,
        optics: {
          saturation: 1.5,
          dispersion: 0.14,
          light: 0.9,
          rim: 1.35,
          cursorLight: true,
          mirror: 1,
          shadow: 0.35,
          dark: { tintColor: '#222736', tint: 0.4 },
        },
      };
    case 'bar': {
      const header = host.matches('.site-header__inner');
      return {
        swell: false,
        tint: header ? 0.44 : 0.36,
        blur: header ? 2.8 : 2.5,
        backdrop: host.closest('.hero') ? '.hero' : host.closest('.preview') ? '.preview' : undefined,
        optics: {
          frostMix: 1,
          saturation: 1.5,
          dispersion: 0.14,
          shadow: 0.65,
          shadowSoftness: 0.75,
          shadowOffset: 0.7,
          dark: { tintColor: '#12141a', tint: header ? 0.48 : 0.44 },
        },
      };
    }
    case 'frame':
      return {
        backdrop: '.hero',
        swell: false,
        blur: 1.5,
        tint: 0.22,
        optics: {
          ...cardOptics,
          refraction: 2,
          dispersion: 0.6,
          rimShine: 0.55,
          borderAlpha: 0.08,
          dark: { ...cardOptics.dark, tintColor: '#16181e', tint: 0.3, borderAlpha: 0.12 },
        },
      };
    case 'sky':
      return {
        backdrop: '.site-footer__flight',
        swell: false,
        blur: 2,
        tint: 0.34,
        optics: {
          ...cardOptics,
          refraction: 2,
          dispersion: 0.65,
          rimShine: 0.55,
          borderAlpha: 0.08,
          dark: { ...cardOptics.dark, tintColor: '#14171f', tint: 0.42, borderAlpha: 0.14 },
        },
      };
    default:
      if (host.matches('dialog, [data-mobile-glass]')) {
        return { swell: false, tint: 0.6, blur: 10.25, optics: paneOptics };
      }
      if (host.matches('.security__panel')) {
        return {
          backdrop: '.security',
          swell: false,
          blur: 2.5,
          tint: 0.42,
          optics: {
            ...cardOptics,
            rimShine: 0.48,
            dark: { ...cardOptics.dark, tintColor: '#1b1f29', tint: 0.44 },
          },
        };
      }
      return {
        backdrop: section,
        swell: false,
        blur: 3,
        tint: 0.58,
        optics: cardOptics,
      };
  }
}

function mount(host: HTMLElement, lens = false) {
  const canvas = createGlassCanvas();
  canvas.setAttribute('aria-hidden', 'true');
  canvas.className = lens ? 'glass-canvas glass-lens' : 'glass-canvas';
  host.prepend(canvas);
  return canvas;
}

function tabs(group: HTMLElement) {
  const canvas = mount(group, true);
  const lens = attachLens(canvas);
  const select = () => {
    lens?.sync(true);
    if (group.hasAttribute('data-glass')) {
      requestAnimationFrame(() => group.dispatchEvent(new Event('glass-measure')));
    }
  };
  if (lens) {
    group.dataset.lens = '';
    group.addEventListener('glass-select', select);
  }
  return () => {
    group.removeEventListener('glass-select', select);
    delete group.dataset.lens;
    lens?.dispose();
    canvas.remove();
  };
}

function layers() {
  // Keep CSS glass visible and stage one surface per frame. A row of
  // cards or keys can otherwise trigger every GPU upload in one frame.
  const active = new Map<HTMLElement, () => void>();
  const pending: HTMLElement[] = [];
  let drainRaf = 0;
  function attach(host: HTMLElement) {
    if (active.has(host)) return;
    const canvas = mount(host);
    const dispose = attachLayer(canvas, options(host));
    active.set(host, () => {
      dispose?.();
      canvas.remove();
    });
  }
  function drain() {
    drainRaf = 0;
    const host = pending.shift();
    if (host?.isConnected) attach(host);
    if (pending.length) drainRaf = requestAnimationFrame(drain);
  }
  function detach(host: HTMLElement) {
    const idx = pending.indexOf(host);
    if (idx >= 0) pending.splice(idx, 1);
    active.get(host)?.();
    active.delete(host);
  }
  const observer = new IntersectionObserver(entries => {
    const visible: HTMLElement[] = [];
    for (const entry of entries) {
      if (!entry.isIntersecting) continue;
      const host = entry.target as HTMLElement;
      observer.unobserve(host);
      const r = entry.boundingClientRect;
      if (active.has(host) || pending.includes(host)) continue;
      if (r.top < innerHeight && r.bottom > 0) visible.push(host);
      else pending.push(host);
    }
    pending.unshift(...visible);
    if (pending.length && !drainRaf) drainRaf = requestAnimationFrame(drain);
  }, { rootMargin: '320px 0px' });

  for (const host of document.querySelectorAll<HTMLElement>('[data-glass]')) observer.observe(host);

  // Opening a modal dialog mounts and re-measures its glass panes immediately.
  const dialogObserver = new MutationObserver(mutations => {
    for (const { target } of mutations) {
      if (!(target instanceof HTMLDialogElement) || !target.open) continue;
      const hosts = target.matches('[data-glass]')
        ? [target, ...target.querySelectorAll<HTMLElement>('[data-glass]')]
        : [...target.querySelectorAll<HTMLElement>('[data-glass]')];
      for (const host of hosts) {
        attach(host);
        host.dispatchEvent(new Event('glass-measure'));
      }
    }
  });
  for (const dialog of document.querySelectorAll('dialog')) {
    dialogObserver.observe(dialog, { attributes: true, attributeFilter: ['open'] });
  }

  // Smoothly follow the Downloads dock glass while Homebrew disclosure morphs.
  const brew = document.querySelector<HTMLDetailsElement>('.brew-install');
  const downloadsPanel = brew?.closest<HTMLElement>('.downloads__panel');
  const onBrewToggle = () => {
    if (downloadsPanel) followGlass(downloadsPanel);
  };
  brew?.addEventListener('toggle', onBrewToggle);

  const mobile = matchMedia('(max-width: 52rem)');
  const menu = document.querySelector<HTMLElement>('[data-mobile-glass]');
  function syncMenu() {
    if (!menu) return;
    if (mobile.matches) {
      menu.dataset.glass = 'panel';
      menu.dataset.glassHost = '';
      observer.observe(menu);
    } else {
      observer.unobserve(menu);
      detach(menu);
      delete menu.dataset.glass;
      delete menu.dataset.glassHost;
    }
  }
  mobile.addEventListener('change', syncMenu);
  syncMenu();
  return () => {
    cancelAnimationFrame(drainRaf);
    pending.length = 0;
    mobile.removeEventListener('change', syncMenu);
    brew?.removeEventListener('toggle', onBrewToggle);
    dialogObserver.disconnect();
    if (menu) {
      delete menu.dataset.glass;
      delete menu.dataset.glassHost;
    }
    observer.disconnect();
    active.forEach(dispose => dispose());
  };
}

export async function initGlassControls(simple: MediaQueryList) {
  const sky = document.querySelector<HTMLImageElement>('.hero__clouds img');
  await Promise.all([prepareGlassEngine(), sky && prepareBackdrop(sky)]);
  const cleanup: (() => void)[] = [];
  function sync() {
    for (const dispose of cleanup.splice(0)) dispose();
    if (simple.matches || !getGlassEngine()) return;
    for (const group of document.querySelectorAll<HTMLElement>('[data-showcase] [role="tablist"]')) {
      cleanup.push(tabs(group));
    }
    cleanup.push(layers());
  }
  simple.addEventListener('change', sync);
  sync();
}
