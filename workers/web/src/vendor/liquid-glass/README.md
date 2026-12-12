# Liquid Glass

Vendored from [bilalgursen/liquid-glass at ce60ac1](https://github.com/bilalgursen/liquid-glass/tree/ce60ac1/src/components/liquid-glass).
The [MIT license](../../../public/licenses/liquid-glass.txt) ships with the site.

- `engine.ts` is the shared WebGL2 engine. It waits for parallel shader compilation where supported, blends reflections on the GPU and keeps fixed and scrolling buttons on separate planes. The production build removes comments and indentation from the embedded GLSL.
- `dom-snapshot.ts` prepares the sky bitmap before the first glass frame. Only canvases created by the glass renderer can skip the canvas readback check.
- `layer.ts` and `lens.ts` adapt `glass-layer.tsx` and `glass-lens.tsx` directly to Astro's HTML without client-side React. The tab lens preserves the site's computed SVG strokes, extra clearance, and translucent highlight color blending.
- `../../scripts/glass-controls.ts` stages surfaces as they approach the viewport. Each optical layer fades in over the CSS fallback after its first draw.
