// node App/Design/render-cast.mjs
// 引导整幅导出；投屏卡按动画部件拆开，保留 SVG 的阴影，App 无须解释 SVG 或加载网页。
import { strict as assert } from 'node:assert';
import { mkdirSync, readFileSync, writeFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { launchChrome } from '../../Tools/browser-e2e/cdp.mjs';

const here = dirname(fileURLToPath(import.meta.url));
const output = join(here, '../../Sources/AppUI/Artwork');
const prototype = join(here, '../../mockups/index.html');
const layers = [
  // 原图坐标。对应 CastArtwork.swift 里的中心点、宽和高。
  ['CastPhone', '.phone-mark', [58, 51, 96, 84]],
  ['CastCar', '.unit-mark', [295, 31, 168, 128]],
  ['CastWave1', '.wave:nth-child(1)', [160, 65, 46, 60]],
  ['CastWave2', '.wave:nth-child(2)', [182, 50, 50, 90]],
  ['CastWave3', '.wave:nth-child(3)', [206, 36, 60, 118]],
];

async function render(source, name, layers) {
  const canvas = document.createElement('canvas');
  canvas.width = 1120;
  canvas.height = 396;
  const ctx = canvas.getContext('2d', { willReadFrequently: true });
  async function paint(svg) {
    svg.setAttribute('width', canvas.width);
    svg.setAttribute('height', canvas.height);
    const image = new Image();
    image.src = 'data:image/svg+xml;charset=utf-8,' + encodeURIComponent(new XMLSerializer().serializeToString(svg));
    await image.decode();
    ctx.clearRect(0, 0, canvas.width, canvas.height);
    ctx.drawImage(image, 0, 0);
  }
  const svg = new DOMParser().parseFromString(source, 'image/svg+xml').documentElement;
  const base = svg.cloneNode(true);
  for (const node of layers.map(([, selector]) => base.querySelector(selector))) node.remove();
  await paint(base);
  const parts = { [name]: canvas.toDataURL() };
  const composite = canvas.cloneNode();
  const merged = composite.getContext('2d', { willReadFrequently: true });
  merged.drawImage(canvas, 0, 0);
  for (const [key, selector, rect] of layers) {
    const piece = svg.cloneNode(true);
    // 只留下此部件、它的坐标变换及渐变定义。设备轮廓的投影已经在底图上。
    for (let node = piece.querySelector(selector); node !== piece; node = node.parentNode) {
      for (const sibling of [...node.parentNode.children]) {
        if (sibling !== node && sibling.localName !== 'defs') sibling.remove();
      }
      if (node.getAttribute('filter') === 'url(#lift)') node.removeAttribute('filter');
    }
    await paint(piece);
    merged.drawImage(canvas, 0, 0);
    const [x, y, w, h] = rect.map(n => n * 2);
    const crop = document.createElement('canvas');
    crop.width = w;
    crop.height = h;
    crop.getContext('2d').drawImage(canvas, -x, -y);
    parts[key] = crop.toDataURL();
    ctx.clearRect(x + 1, y + 1, w - 2, h - 2);
    if (ctx.getImageData(0, 0, 1120, 396).data.some((v, i) => i % 4 === 3 && v > 1)) {
      throw new Error(key + ' 的内容超出切图范围');
    }
  }
  await paint(svg);
  const pixels = c => c.getImageData(0, 0, 1120, 396).data;
  const original = pixels(ctx), actual = pixels(merged);
  let difference = 0;
  for (let i = 0; i < original.length; i += 4) {
    for (let j = 0; j < 3; ++j) {
      difference += Math.abs(original[i + j] * original[i + 3] - actual[i + j] * actual[i + 3]) / 255;
    }
  }
  if (difference / original.length > 0.2) throw new Error('分层合成后与原稿不一致');
  return parts;
}

const chrome = await launchChrome();
try {
  const page = await chrome.newPage();
  const images = new Map();
  const templates = [];
  for (const theme of ['', '-Dark']) {
    for (const item of ['CastWelcome', 'CastDevices']) {
      const svg = readFileSync(join(here, item + theme + '.svg'), 'utf8');
      templates.push(`<template id="${item}${theme}">\n${svg.trim()}\n</template>`);
      const args = [svg, item, item === 'CastDevices' ? layers : []];
      const parts = await page.eval(`(${render})(...${JSON.stringify(args)})`);
      for (const [key, data] of Object.entries(parts)) {
        const name = key + (['CastPhone', 'CastCar'].includes(key) ? '' : theme);
        const png = Buffer.from(data.split(',')[1], 'base64');
        if (images.has(name)) assert.deepEqual(images.get(name), png, name);
        images.set(name, png);
      }
    }
  }
  assert.deepEqual(page.exceptions, []);
  // 原型保持单文件离线可用，和 App 的分层切图都从同一套 SVG 生成。
  const html = readFileSync(prototype, 'utf8');
  const start = '<!-- CAST-ART:BEGIN -->', end = '<!-- CAST-ART:END -->';
  assert(html.includes(start) && html.indexOf(end) > html.indexOf(start));
  const embedded = [
    html.slice(0, html.indexOf(start) + start.length),
    '<!-- 由 App/Design/render-cast.mjs 生成；改图请编辑 App/Design 下的 SVG。 -->',
    ...templates, html.slice(html.indexOf(end)),
  ].join('\n');
  mkdirSync(output, { recursive: true });
  for (const [name, png] of images) writeFileSync(join(output, name + '.png'), png);
  if (embedded !== html) writeFileSync(prototype, embedded);
  console.log(`已生成 ${images.size} 张投屏插画与分层切图，原型内嵌 ${templates.length} 份同源 SVG`);
} finally {
  await chrome.close();
}
