import { getGlassEngine } from '../vendor/liquid-glass/engine';
import { attachLayer, type GlassLayerProps } from '../vendor/liquid-glass/layer';
import { attachLens } from '../vendor/liquid-glass/lens';

// GlassCard's radial profile. Use the landing page's cool tint so it picks
// up the sky and the different companion colors in both appearances.
const card: GlassLayerProps = {
  swell: false,
  blur: 3,
  tint: 0.62,
  optics: {
    bendMode: 'radial', bendDepth: 0.7, bendCurve: 12,
    frostMix: 1, frostEdge: 1, saturation: 1.5, dispersion: 0,
    light: 0, cursorLight: false, shadow: 0,
    borderColor: '#fff', borderWidth: 0.95, borderAlpha: 0.75, outlineWidth: 0.1,
    dark: { tintColor: '#142037', tint: 0.62, borderAlpha: 0.45, outlineAlpha: 0.17 },
  },
};

function options(host: HTMLElement): GlassLayerProps {
  // Sample only the section underneath the surface. In particular, a
  // scrolling card should never include a reflection of the fixed header.
  const section = '.hero, #capabilities, .companions, .security, .site-footer__flight, .qr-dialog, .preview';
  switch (host.dataset.glass) {
    case 'button':
      if (host.matches('[data-variant="primary"], .site-header__download')) return { material: 'tinted' };
      if (host.matches('.expand-icon')) {
        return { backdrop: '.product-shot', trigger: '[data-expand]', tint: 0.8, blur: 4, pull: false };
      }
      return { backdrop: section, tint: 0.36, optics: { dark: { tintColor: '#223f66' }, shadow: host.closest('dialog') ? 0 : 1 } };
    case 'quiet':
      // A highlight appears inside its row. Keep it separate from adjacent
      // buttons so they don't join an invisible highlight when it fades.
      return {
        backdrop: '.site-header__inner, .preview__controls, .downloads__panel',
        swell: false, tint: 0.3,
        optics: { shadow: 0, dark: { tintColor: '#40567a' } },
      };
    case 'key':
      return { backdrop: '.security', swell: false, tint: 0.45, optics: { shadow: 0.25 } };
    case 'bar':
      return {
        swell: false, tint: 0.62, blur: 10, backdrop: host.closest('.hero') ? '.hero' : undefined,
        except: '[data-cockpit-scene]', optics: { saturation: 1.5, shadow: 0.55, dark: { tintColor: '#0b1931' } },
      };
    case 'frame':
      return { ...card, backdrop: '.hero', tint: 0.28, optics: { ...card.optics, dark: { tint: 0.35 } } };
    default:
      // Menus and dialogs can sit directly over other labels.
      if (host.matches('dialog, [data-mobile-glass]')) {
        return {
          ...card, tint: 0.76, blur: 14,
          optics: { ...card.optics, dark: { ...card.optics?.dark, tint: 0.74 } },
        };
      }
      return { ...card, backdrop: section };
  }
}

function mount(host: HTMLElement, lens = false) {
  const canvas = document.createElement('canvas');
  canvas.setAttribute('aria-hidden', 'true');
  canvas.className = lens ? 'glass-canvas glass-lens' : 'glass-canvas';
  host.prepend(canvas);
  return canvas;
}

function tabs(group: HTMLElement) {
  const highlight = group.querySelector<HTMLElement>('[data-glass-highlight]')!;
  // Keep the stationary pill refractive too. Exclude the labels here since
  // the travelling lens draws its own magnified copy on top during a drag.
  const resting = mount(highlight);
  const release = attachLayer(resting, {
    backdrop: '.workflow__controls, .sidebar-demo',
    except: '[role="tab"], .glass-lens',
    swell: false, tint: 0.45, blur: 3,
    optics: { borderColor: '#638dc5', borderAlpha: 0.45, dark: { tintColor: '#688dbd', tint: 0.4 }, shadow: 0.3 },
  });
  const canvas = mount(group, true);
  const lens = attachLens(canvas);
  const select = () => {
    highlight.dispatchEvent(new Event('glass-measure'));
    lens?.sync(true);
  };
  if (lens) {
    group.dataset.lens = '';
    group.addEventListener('glass-select', select);
  }
  return () => {
    group.removeEventListener('glass-select', select);
    delete group.dataset.lens;
    lens?.dispose();
    release?.();
    resting.remove();
    canvas.remove();
  };
}

function layers() {
  // Keep one shared WebGL engine. Release offscreen textures and snapshots
  // when the visitor leaves a section, including hidden slides and dialogs.
  const active = new Map<HTMLElement, () => void>();
  function detach(host: HTMLElement) {
    active.get(host)?.();
    active.delete(host);
  }
  const observer = new IntersectionObserver(entries => {
    for (const entry of entries) {
      const host = entry.target as HTMLElement;
      if (!entry.isIntersecting) {
        detach(host);
      } else if (!active.has(host)) {
        const canvas = mount(host);
        const dispose = attachLayer(canvas, options(host));
        active.set(host, () => {
          dispose?.();
          canvas.remove();
        });
      }
    }
  }, { rootMargin: '160px' });

  // The animated sky uses the same radial optics in its own render pass.
  // A DOM snapshot here would freeze the clouds under the Downloads panel.
  for (const host of document.querySelectorAll('[data-glass]:not([data-glass="sky"])')) observer.observe(host);
  const mobile = matchMedia('(max-width: 52rem)');
  const menu = document.querySelector<HTMLElement>('[data-mobile-glass]');
  function syncMenu() {
    if (!menu) return;
    if (mobile.matches) {
      menu.dataset.glass = 'panel';
      observer.observe(menu);
    } else {
      observer.unobserve(menu);
      detach(menu);
      delete menu.dataset.glass;
    }
  }
  mobile.addEventListener('change', syncMenu);
  syncMenu();
  return () => {
    mobile.removeEventListener('change', syncMenu);
    if (menu) delete menu.dataset.glass;
    observer.disconnect();
    active.forEach(dispose => dispose());
  };
}

export function initGlassControls(simple: MediaQueryList) {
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
