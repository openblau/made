# Liquid Glass

Vendored from [bilalgursen/liquid-glass at 4fe6b2c](https://github.com/bilalgursen/liquid-glass/tree/4fe6b2cbaaedbd348cf7050851206888a5aff000/src/components/liquid-glass).
The [MIT license](../../../public/licenses/liquid-glass.txt) ships with the site.

- `engine.ts` is the shared WebGL2 engine. The production build removes comments and indentation from the embedded GLSL.
- `dom-snapshot.ts` is the upstream backdrop painter with lint and CSS property access adjustments.
- `layer.ts` and `lens.ts` adapt the effects from `glass-layer.tsx` and `glass-lens.tsx` to Astro's existing HTML. They return cleanup callbacks and do not require client-side React. Static cards reuse their backdrop textures. The tab lens preserves the site's SVG strokes, extra clearance and translucent selection colors.
- `../../scripts/glass-controls.ts` mounts the layers, configures the GlassCard profile, and handles user preferences. The moving cockpit applies the same radial bend to its sky textures in `../../scripts/f35-cockpit.js`.
