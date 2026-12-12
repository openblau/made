# Liquid Glass

Vendored from [bilalgursen/liquid-glass at ce60ac1](https://github.com/bilalgursen/liquid-glass/tree/ce60ac1/src/components/liquid-glass).
The [MIT license](../../../public/licenses/liquid-glass.txt) ships with the site.

- `engine.ts` is the shared WebGL2 engine (with a cohesion guard so hidden or fixed-plane buttons do not melt into scrolling page buttons). The production build removes comments and indentation from the embedded GLSL.
- `dom-snapshot.ts` is the upstream backdrop painter with lint and CSS property access adjustments.
- `layer.ts` and `lens.ts` adapt `glass-layer.tsx` and `glass-lens.tsx` directly to Astro's HTML without client-side React. The tab lens preserves the site's computed SVG strokes, extra clearance, and translucent highlight color blending.
- `../../scripts/glass-controls.ts` mounts all glass surfaces (bars, buttons, frames, cards, panels, keys, dialogs, live sky dock, and sliding tab lenses) using the library's WebGL2 renderer.
