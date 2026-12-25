import { readdir } from 'node:fs/promises';
import { resolve } from 'node:path';
import sharp from 'sharp';

// The native capture tool owns the PNGs. Generate both appearances at build
// time so the page and the zoom dialog can share one full-resolution download.
export async function getStaticPaths() {
  const directory = resolve('public/screenshots/cockpit');
  return (await readdir(directory))
    .filter(file => /^cockpit-[a-z-]+-(light|dark)\.png$/.test(file))
    .map(file => ({
      params: { capture: file.slice(0, -4) },
      props: { source: resolve(directory, file) },
    }));
}

export async function GET({ props }) {
  const bytes = await sharp(props.source).webp({ lossless: true, exact: true, effort: 2 }).toBuffer();
  return new Response(bytes, { headers: { 'Content-Type': 'image/webp' } });
}
