// Generates the 50 bundled avatars (av_01 .. av_50) from DiceBear styles.
//
// The PNGs are committed, so building or running the app never needs the
// internet, npm or a CDN: this script is only run when the avatar set changes.
//
//   cd scripts/avatars && npm ci && node generate-avatars.js
//
// Outputs:
//   app/assets/avatars/av_01.png .. av_50.png   (Flutter assets, 256x256)
//   server/web/avatars/av_01.png .. av_50.png   (served to the guest page)
//   app/assets/avatars/LICENSE.md               (styles and their licences)
//
// Licences (see LICENSE.md and THIRD_PARTY_NOTICES.md): DiceBear core MIT;
// styles used here are CC0 1.0, CC BY 4.0 or "free for personal and commercial
// use"; the CC BY styles are credited to their authors.
const fs = require('fs');
const path = require('path');
const { Resvg } = require('@resvg/resvg-js');
const { createAvatar } = require('@dicebear/core');
const collection = require('@dicebear/collection');

const COUNT = 50;
const SIZE = 256; // 128 logical pixels at 2x, sharp on desktop and phones.
const APP_OUT = path.join(__dirname, '..', '..', 'app', 'assets', 'avatars');
const WEB_OUT = path.join(__dirname, '..', '..', 'server', 'web', 'avatars');

// A small, colourful palette for the style backgrounds (no transparency, so
// the avatars read the same in light and dark themes).
const BACKGROUNDS = ['b6e3f4', 'c0aede', 'd1d4f9', 'ffd5dc', 'ffdfbf', 'c7f9cc', 'f9e2ae', 'cfd8ff'];

// The styles, in the order they are cycled through. Every avatar id keeps its
// style forever: the seed is the id and the style comes from its number.
const STYLES = [
  { name: 'avataaars', ...collection.avataaars },
  { name: 'lorelei', ...collection.lorelei },
  { name: 'adventurer', ...collection.adventurer },
  { name: 'bottts', ...collection.bottts },
  { name: 'thumbs', ...collection.thumbs },
  { name: 'micah', ...collection.micah },
];

/** Deterministic options per avatar id: same id, same picture, every time. */
function optionsFor(seed, index) {
  const scheme = index % 3; // light, medium and deeper backgrounds
  const background =
    scheme === 0 ? [BACKGROUNDS[index % BACKGROUNDS.length]]
    : scheme === 1 ? [BACKGROUNDS[(index + 3) % BACKGROUNDS.length]]
    : [BACKGROUNDS[(index + 5) % BACKGROUNDS.length]];
  return {
    seed,
    size: SIZE,
    radius: 50, // a circle, like the app's identity circle
    backgroundType: ['solid'],
    backgroundColor: background,
    scale: 80,
    // Content is clipped to the circle, so a wide style cannot spill out of
    // the round frame (the same circle the app draws behind avatars).
    clip: true,
  };
}

/** The style for one avatar id (cycles through the list). */
function styleFor(index) {
  return STYLES[index % STYLES.length];
}

function render(style, options) {
  const svg = createAvatar(style, options).toString();
  const resvg = new Resvg(svg, {
    fitTo: { mode: 'width', value: SIZE },
    background: 'rgba(0,0,0,0)',
  });
  return resvg.render().asPng();
}

function licenseMd() {
  const lines = [
    '# Bundled avatars',
    '',
    `The ${COUNT} avatars in this folder (av_01 .. av_50) are rendered from`,
    'DiceBear (https://www.dicebear.com) styles by `scripts/avatars/generate-avatars.js`.',
    'They are committed as PNGs, so no network access, npm package or CDN is',
    'needed to build or run the app.',
    '',
    '| Style | Creator | Licence |',
    '|-------|---------|---------|',
  ];
  const seen = new Set();
  for (const style of STYLES) {
    if (seen.has(style.name)) continue;
    seen.add(style.name);
    const meta = style.meta || {};
    const license = meta.license || {};
    lines.push(`| ${meta.title || style.name} | ${meta.creator || 'unknown'} | ${license.name || 'see source'} |`);
  }
  lines.push(
    '',
    '## Attribution',
    '',
    'Styles under CC BY 4.0 need a credit:',
    '',
  );
  for (const style of STYLES) {
    const meta = style.meta || {};
    const license = meta.license || {};
    if (!/CC BY/i.test(license.name || '')) continue;
    lines.push(
      `- **${meta.title || style.name}** by ${meta.creator} — ${license.name}` +
        ` (${license.url})${meta.source ? `, source: ${meta.source}` : ''}`,
    );
  }
  lines.push(
    '',
    'CC0 styles need no attribution but are listed above anyway.',
    'DiceBear itself is MIT licensed: https://github.com/dicebear/dicebear',
    'The PNGs are generated with @resvg/resvg-js (MPL-2.0) at build time only.',
    '',
  );
  return lines.join('\n');
}

function main() {
  fs.mkdirSync(APP_OUT, { recursive: true });
  fs.mkdirSync(WEB_OUT, { recursive: true });
  let total = 0;
  for (let i = 0; i < COUNT; i++) {
    const id = `av_${String(i + 1).padStart(2, '0')}`;
    const png = render(styleFor(i), optionsFor(id, i));
    total += png.length;
    for (const dir of [APP_OUT, WEB_OUT]) {
      fs.writeFileSync(path.join(dir, `${id}.png`), png);
    }
  }
  fs.writeFileSync(path.join(APP_OUT, 'LICENSE.md'), licenseMd());
  const kb = (total / 1024).toFixed(0);
  console.log(`Wrote ${COUNT} avatars (${kb} KB of PNG, ~${(total / 1024 / COUNT).toFixed(1)} KB each).`);
  console.log(`  ${APP_OUT}`);
  console.log(`  ${WEB_OUT}`);
}

main();
