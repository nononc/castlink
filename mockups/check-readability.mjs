// node mockups/check-readability.mjs
// 改变手机内容本身的宽度，不把 390 点的外框缩放成 320 点。场景、时间、输入均为本地原型数据。
import assert from 'node:assert/strict';
import {launchChrome} from '../Tools/browser-e2e/cdp.mjs';

const presets = [
  'ready', 'carlist-joining', 'carlist-asking', 'carlist-both', 'carlist-one-on-net', 'carlist-one-bt',
  'carlist-one-away', 'ble-cast-joining', 'ble-car-pairing', 'retry-waiting', 'retry-searching',
  'net-away-not-heard', 'wifi-rejoin', 'preview-connecting', 'preview-waiting', 'preview-recovery',
  'preview-paused', 'preview-live', 'preview-off', 'preview-first-cast', 'add-car-joining', 'add-car-not-found',
  'net-search-wifi', 'net-search-none', 'home-failure', 'browser-switching', 'browser', 'manual-error',
  'add-car-form', 'settings', 'experiments', 'recent-casts', 'cast-detail', 'diagnostics', 'cert-reading',
  'cert-reading-home', 'onboarding-network', 'onboarding-permission', 'fail-timeout', 'connecting',
  'starting', 'reconnecting', 'dpi-car-picker', 'wallpaper-actions',
];

function measure(presets, width, dt, lang) {
  const errors = [];
  const all = s => [...iosEl.querySelectorAll(s)];
  const get = s => iosEl.querySelector(s);
  const box = el => el.getBoundingClientRect();
  const mid = el => box(el).top + box(el).height / 2;
  const L = copyOf(lang);
  prefs.lang = lang;
  prefs.dt = String(dt);
  applyIosPrefs(iosEl);
  iosEl.style.width = `${width}px`;
  for (const preset of presets) {
    live.applyPreset(preset);
    renderLive();
    const check = (ok, note) => { if (!ok) errors.push(`${preset} ${lang} ${width}pt ${dt}×: ${note}`); };
    for (const el of all('.row, .list, .row .t, .row .s, .trail, .nm, .step-meta, .choice-value, .detail-head, .onb .example, .field-row > .t')) {
      if (!el.clientWidth || !el.clientHeight) continue;
      check(el.scrollWidth <= el.clientWidth + 1, `${el.className} 横向截断 ${el.scrollWidth} > ${el.clientWidth}`);
    }
    for (const el of all('.reveal, .sample-hit, .sample-sub button, .cancel-connection, .vehicle .home-action, .deck-help button')) {
      check(el.offsetWidth >= 44 && el.offsetHeight >= 44, `${el.dataset.act} 触区 ${el.offsetWidth}×${el.offsetHeight}`);
    }
    if (preset === 'add-car-form') check(!!get('.sheet .reveal'), '添加车机保留显隐按钮');
    if (['carlist-joining', 'add-car-joining', 'ble-cast-joining'].includes(preset)) {
      const status = get('.home-hero .home-row .s'), timer = get('.step-meta'), cancel = get('.cancel-connection');
      check(status?.innerText === L.b.ble.steps.handing, '主卡只写连接状态');
      check(timer?.querySelector('small')?.innerText === L.b.deck.limit(30), '计时栏必须保留上限');
      check(!!cancel && (dt < 1.6 || box(cancel).top >= box(get('.home-hero .home-row')).bottom), '大字取消按钮与文案分行');
      if (dt === 1.6 && lang === 'zh') {
        check(Math.abs(mid(cancel) - mid(timer)) <= 1 && box(timer).right < box(cancel).left, '取消按钮与两行计时居中对齐');
      }
      for (const value of all('.step-meta span, .step-meta small')) {
        const text = value.firstChild;
        const range = document.createRange();
        range.setStart(text, text.length - 3);
        range.setEnd(text, text.length);
        check(range.getClientRects().length === 1, '时间的数字和单位不能拆开');
      }
    }
    if (['connecting', 'starting', 'reconnecting'].includes(preset)) {
      const spinner = get('.detail-head .spin'), title = get('.detail-head .t');
      check(spinner && title && Math.abs(mid(spinner) - mid(title)) <= 1, '转圈应与标题对齐，不随说明下沉');
    }
    if (preset === 'cast-detail') {
      const code = get('.num.code');
      check(code?.textContent === 'control_connect_timeout' && box(code).right <= box(code.closest('.list')).right,
        '保留完整错误码，不能挤出卡片');
      check(Math.abs(box(code).left - box(code.closest('.row').querySelector('.t')).left) <= 1, '错误码与原因左对齐');
    }
    if (preset === 'wallpaper-actions') {
      const lock = get('[data-act="sample-lock"]'), discard = get('[data-act="sample-discard"]');
      check(lock && discard && box(lock).top >= box(discard).bottom, '壁纸锁定与取消按钮各有独立触区');
    }
  }
  return errors;
}

const chrome = await launchChrome();
try {
  const page = await chrome.newPage();
  await page.send('Emulation.setDeviceMetricsOverride', {width:418, height:872, deviceScaleFactor:1, mobile:false});
  await page.goto(new URL('index.html#preset=ready&embed=1&speed=0', import.meta.url).href);
  await page.waitFor(`document.readyState === 'complete' && !!document.querySelector('#ios .deck-help')`);
  await page.eval('document.fonts.ready.then(() => true)');
  const errors = [];
  let count = 0;
  for (const lang of ['zh','en']) {
    for (const [width, dt] of [[390,1], [320,1], [390,1.6], [320,1.6], [320,3.1]]) {
      const result = await page.eval(`(${measure})(${JSON.stringify(presets)},${width},${dt},'${lang}')`);
      count += presets.length;
      errors.push(...result);
    }
  }
  assert.deepEqual(page.exceptions, []);
  await page.close();
  assert.equal(errors.length, 0, [...new Set(errors)].join('\n'));
  console.log(`PASS ${count} 组状态：标题、计时、错误码、触区和长文本`);
} finally {
  await chrome.close();
}
