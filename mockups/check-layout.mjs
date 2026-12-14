// node mockups/check-layout.mjs
// 在真实浏览器里量 v4 定稿的设计点。点按走屏幕坐标，模拟时间只用于推进虚拟车机。
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { launchChrome } from '../Tools/browser-e2e/cdp.mjs';

const source = new URL('index.html', import.meta.url);
const html = readFileSync(source, 'utf8');
for (const name of ['CastDevices', 'CastDevices-Dark', 'CastWelcome', 'CastWelcome-Dark']) {
  const svg = readFileSync(new URL(`../App/Design/${name}.svg`, import.meta.url), 'utf8').trim();
  assert(html.includes(`<template id="${name}">\n${svg}\n</template>`), `${name} 已过期：运行 node App/Design/render-cast.mjs`);
}

const ready = {
  '.home-nav': [0, 51, 390, 71],
  '.deck-tools': [270, 60, 101, 44],
  '.home-hero .list': [16, 122, 358, 292],
  '.cast-signal': [61, 219, 268, 95],
  '.home-hero .home-action': [32, 343, 326, 54],
  '.other-cars .list': [16, 470, 358, 150],
  '.vehicle .home-action': [270, 485.5, 86, 44],
  '.deck-help .list': [16, 642, 358, 57],
  '.tabbar': [0, 758, 390, 86],
};
const joining = {
  '.home-hero .list': ready['.home-hero .list'],
  '.cancel-connection': [284, 140, 73, 44],
  '.deck-steps li:first-child b': [51, 229, 48, 48],
  '.deck-steps li:nth-child(2) b': [171, 229, 48, 48],
  '.deck-steps li:last-child b': [291, 229, 48, 48],
  '.step-meta': [35, 335, 320, 79],
  '.other-cars .list': ready['.other-cars .list'],
};
const live = {
  '.home-hero .list': ready['.home-hero .list'],
  '.preview-wrap .preview': [32, 205, 326, 115],
  '.preview-controls [data-act="preview-tap"]': [32, 338, 147, 55],
  '.preview-controls .preview-op': [189, 338, 169, 55],
  '.connection-status .list': [16, 470, 358, 151],
  '.dock-action': [16, 666, 358, 56],
};
const fullOnly = {
  '.home-hero .list': [16, 122, 358, 155],
  '.preview-controls .preview-op': [32, 205, 326, 54],
  '.connection-status .list': [16, 338, 358, 151],
  '.dock-action': live['.dock-action'],
};
const guide = { '.guide-top': [24, 51, 342, 71], '.dots': [173.5, 698, 43, 9], '.onb .cta': [24, 735, 342, 56] };
const chrome = await launchChrome();

async function run(width, height, touch) {
  const page = await chrome.newPage();
  const evaluate = (expression) => page.eval(expression);
  const wait = (expression) => page.waitFor(expression, { timeout: 4500 });
  const settled = () => evaluate(`(async () => {
    await document.fonts.ready;
    await new Promise(done => requestAnimationFrame(() => requestAnimationFrame(done)));
    const moving = document.getAnimations().filter(a => a.effect.getTiming().iterations !== Infinity && !a.effect.target.closest('.cast-signal'));
    await Promise.allSettled(moving.map(a => a.finished));
    return true;
  })()`);
  let turn = 0;
  async function open(preset, flags = '') {
    const url = `${source.href}?scenario=${++turn}#preset=${preset}&speed=0${flags}`;
    await page.goto(url);
    await wait(`location.href === ${JSON.stringify(url)} && document.readyState === 'complete' && !!document.querySelector('#ios .content') && live.preset === ${JSON.stringify(preset)}`);
    await settled();
    const overflow = await evaluate('document.documentElement.scrollWidth - document.documentElement.clientWidth');
    assert(overflow <= 1, `${width} × ${height} ${preset}${flags}：页面横向超出 ${overflow}px`);
  }
  async function measure(targets) {
    const boxes = await evaluate(`(() => {
      const screen = document.querySelector('#ios'), origin = screen.getBoundingClientRect(), scale = origin.width / screen.offsetWidth;
      return Object.fromEntries(${JSON.stringify(Object.keys(targets))}.map(selector => {
        const r = screen.querySelector(selector)?.getBoundingClientRect();
        return [selector, r ? [r.left - origin.left, r.top - origin.top, r.width, r.height].map(x => x / scale) : null];
      }));
    })()`);
    for (const [selector, box] of Object.entries(boxes)) {
      assert(box && box.every((x,i) => Math.abs(x - targets[selector][i]) <= 1),
        `${width} × ${height} ${selector}: ${JSON.stringify(box)}，期望 ${JSON.stringify(targets[selector])}`);
    }
  }
  async function press(selector) {
    const target = await evaluate(`(async () => {
      const button = document.querySelector(${JSON.stringify(selector)});
      if (!button || button.disabled) return null;
      (button.closest('.pstage') ? button.closest('#ios') : button).scrollIntoView({block:'center', inline:'nearest'});
      await new Promise(r => requestAnimationFrame(r));
      const rect = button.getBoundingClientRect();
      const x = rect.x + rect.width / 2, y = rect.y + rect.height / 2;
      const hit = document.elementFromPoint(x,y);
      window.lastTap = null;
      button.addEventListener('click', e => { if (e.isTrusted) window.lastTap = ${JSON.stringify(selector)}; }, { once:true, capture:true });
      return {x,y,hit:button.contains(hit),actual:hit?.closest('[data-act]')?.dataset.act};
    })()`);
    assert(target?.hit, `${width} × ${height} 无法点击 ${selector}: ${JSON.stringify(target)}`);
    const { x, y } = target;
    if (touch) {
      await page.touch('touchStart', [{x, y, id: 1}]);
      await page.touch('touchEnd', []);
    } else {
      await page.mouse('mousePressed', x, y, 1);
      await page.mouse('mouseReleased', x, y);
    }
    // 浏览器会在 touchEnd 之后才分发 click；以实际命中为准，再等视图刷新。
    await wait(`window.lastTap === ${JSON.stringify(selector)}`);
    await settled();
  }
  const act = (name) => press(`#ios [data-act="${name}"]`);
  const advance = async (ms) => {
    await evaluate(`live.advance(${ms});live.emit();`);
    await settled();
  };
  // 直接看图标上的动画，外圈、文字或标题在动都不算。切换步骤后原来的图标应停下来。
  async function checkStepMotion(reduced) {
    const motion = () => evaluate(`[...document.querySelectorAll('#ios .deck-steps li')].map(li => [
      li.hasAttribute('aria-current'), li.querySelector('b > svg').getAnimations({subtree:true}).some(a => a.playState === 'running')
    ])`);
    for (const [index, ms] of [0, 2450, 900].entries()) {
      if (ms) await advance(ms);
      await measure(joining);
      assert.deepEqual(await motion(), [0, 1, 2].map(i => [i === index, i === index && !reduced]),
        `连接步骤 ${index + 1}，减弱动态效果：${reduced}`);
    }
    await advance(500);
    assert.deepEqual(await motion(), [], '出画面后不再显示连接步骤');
  }
  // 在视频内按下、拖动和抬起。坐标来自旋转后的实框，不包括 3 点外描边。
  async function dragPicture(sendsTouches) {
    const box = await evaluate(`(async () => {
      const picture = document.querySelector('#ios .pstage-picture');
      picture.closest('#ios').scrollIntoView({block:'center'});
      await new Promise(r => requestAnimationFrame(r));
      const {left, top, width, height} = picture.getBoundingClientRect();
      return {left, top, width, height, rotation:Number(picture.closest('.pstage').dataset.rot), count:live.ui.touches?.log.length ?? 0};
    })()`);
    const point = (u,v) => {
      const [x,y] = box.rotation === 90 ? [1-v,u] : box.rotation === -90 ? [v,1-u] : [u,v];
      return { x:box.left + box.width*x, y:box.top + box.height*y, id:1 };
    };
    const from = point(.25,.7), to = point(.75,.4);
    if (touch) {
      await page.touch('touchStart', [from]);
      await page.touch('touchMove', [to]);
      // 在终点按稳再抬起。单帧划过半屏后立刻松手，Chrome 当成快速甩动，会吞掉下一个独立点按。
      await evaluate(`new Promise(done => {
        const stop = performance.now() + 150;
        const hold = now => now >= stop ? done(true) : requestAnimationFrame(hold);
        requestAnimationFrame(hold);
      })`);
      await page.touch('touchEnd', []);
    } else {
      await page.mouse('mousePressed', from.x, from.y, 1);
      await page.mouse('mouseMoved', to.x, to.y, 1);
      await page.mouse('mouseReleased', to.x, to.y);
    }
    await settled();
    const log = await evaluate(`live.ui.touches?.log.slice(${box.count}) ?? []`);
    if (!sendsTouches) return assert.deepEqual(log, []);
    assert.equal(log[0]?.phase, 'began');
    assert(log.some(item => item.phase === 'moved'));
    assert.equal(log.at(-1)?.phase, 'ended');
    for (const [sample,x,y] of [[log[0],.25,.7], [log.at(-1),.75,.4]]) {
      assert(Math.abs(sample.x-x) < .02 && Math.abs(sample.y-y) < .02, `${width} × ${height} 触摸落点：${JSON.stringify(log)}`);
    }
  }
  try {
    await page.send('Emulation.setDeviceMetricsOverride', {width, height, deviceScaleFactor: 1, mobile: touch});
    await page.send('Emulation.setTouchEmulationEnabled', {enabled: touch});
    for (const theme of ['light', 'dark']) {
      await open('ready', `&theme=${theme}`);
      await measure(ready);
      await act('signal-replay');
      assert(await evaluate(`!live.snap.session && live.ui.castStack.length === 0 &&
        document.querySelector('#ios button.cast-signal').getAnimations({subtree:true}).length === 5`));
      await open('carlist-joining', `&theme=${theme}`);
      assert(await evaluate(`!document.querySelector('#ios .vehicle .home-action, #ios .preview, #ios .connection-status')`));
      await checkStepMotion(false);
      await open('preview-off', `&theme=${theme}`);
      await measure(fullOnly);
      await open('preview-live', `&theme=${theme}`);
      await measure(live);
      await wait(`document.querySelector('#ios .preview img.cp')?.naturalWidth > 0`);
      await evaluate('live.interrupt()');
      await wait(`!!document.querySelector('#ios .preview.restoring')`);
      await measure(live);
      assert(await evaluate(`!document.querySelector('#ios .preview .cp, #ios .audio-wave, #ios .preview-controls button:enabled')
        && document.querySelector('#ios .deck-audio').innerText.includes('等待恢复')
        && !document.querySelector('#ios .dock-action').disabled`));
      assert.deepEqual(await evaluate(`[...document.querySelectorAll('#ios .deck-metrics b')].map(b => b.innerText)`), ['—','—','—']);
      await advance(12000);
      await wait(`document.querySelector('#ios .preview img.cp')?.naturalWidth > 0`);
      await measure(live);
      assert(await evaluate(`document.querySelectorAll('#ios .preview-controls button:enabled').length === 2`));
      await open('onboarding', `&theme=${theme}`);
      await measure({ ...guide, '.welcome': [22.5, 248, 345, 122], '.onb h1': [22, 424, 346, 31] });
      if (theme === 'dark') {
        await act('onb-next');
        await measure({ ...guide, '.onb .art': [117, 189, 156, 156], '.onb .example': [22, 508, 346, 80] });
      }
      await act('onb-skip');
      await measure({ ...guide, '.onb .art': [117, 164, 156, 156], '.onb .purposes': [22, 483, 346, 130] });
      assert(await evaluate(`!live.discovering && live.ui.onboarding.page === 2 && !!document.querySelector('#ios .onb .purposes')`));
    }
    await act('onb-next');
    await act('ln-allow');
    await act('bt-allow');
    assert(await evaluate('live.store.onboarded && !live.ui.onboarding'));

    await open('ready');
    await act('open-recent');
    assert.equal(await evaluate('live.ui.castStack.at(-1)'), 'recent-casts');
    await act('back');
    await act('connection-help');
    assert.equal(await evaluate('live.ui.castStack.at(-1)'), 'connection-help');
    await act('back');
    await act('add-car');
    for (const [field,value] of [['name','Car-AP-0001'], ['password','car-pass-0001']]) {
      await press(`#ios [data-add-car="${field}"]`);
      await page.send('Input.insertText', {text: value});
    }
    await wait(`document.querySelector('#ios [data-act="add-car-start"]')?.disabled === false`);
    await act('add-car-start');
    await advance(1200);
    assert(await evaluate(`!!live.ui.adding && !!document.querySelector('#ios .cancel-connection')`));
    await act('add-cancel');
    await advance(6000);
    assert(await evaluate('!live.ui.adding && !live.snap.session'));

    await open('ready');
    await press('#ios .vehicle .home-row');
    assert.equal(await evaluate(`document.querySelector('#ios .nav-title').innerText.trim()`), '旅行车');
    await act('back');
    await press('#ios .vehicle .home-action');
    await advance(8000);
    assert.equal(await evaluate('live.snap.session?.peer.name'), '旅行车');
    await act('preview-tap');
    assert(await evaluate(`!live.hasStagePicture() && !document.querySelector('#ios .preview img.cp')`));
    await advance(1000);
    await wait(`document.querySelector('#ios .preview img.cp')?.naturalWidth > 0`);
    await act('preview-tap');
    assert.equal(await evaluate('live.ui.previewMode'), 'paused');
    await act('preview-operate');
    assert(await evaluate(`!live.hasStagePicture() && !document.querySelector('#ios [data-stage-picture]')`));
    await dragPicture(false);
    await advance(1000);
    await wait(`document.querySelector('#ios [data-stage-picture] img.cp')?.naturalWidth > 0`);
    await dragPicture(true);
    await act('stage-rotate');
    assert.equal(await evaluate('live.ui.stageOrient'), 'portrait');
    await dragPicture(true);
    await evaluate('live.interrupt();live.emit();');
    await wait(`document.querySelector('#ios [data-act="stage-mode"][data-id="operate"]')?.disabled`);
    await dragPicture(false);
    await advance(12000);
    assert(await evaluate(`live.ui.stage?.mode === 'watch' && !document.querySelector('#ios [data-stage-picture]')`));
    await dragPicture(false);
    await press('#ios [data-act="stage-mode"][data-id="operate"]');
    assert(await evaluate(`!!document.querySelector('#ios [data-stage-picture]')`));
    await dragPicture(true);
    await act('stage-done');
    await act('open-diagnostics');
    assert(await evaluate(`!!document.querySelector('#ios [data-stat="transport"]')`));
    await act('back');
    await press('#ios .tab[data-id="settings"]');
    await act('toggle-preview');
    await press('#ios .tab[data-id="cast"]');
    assert(await evaluate(`!document.querySelector('#ios .preview-wrap .preview') && !!document.querySelector('#ios .preview-op')`));
    for (let visit=0; visit<2; visit++) {
      await act('preview-operate');
      assert(await evaluate(`!live.hasStagePicture() && !document.querySelector('#ios [data-stage-picture]')`));
      await dragPicture(false);
      await advance(1000);
      await wait(`document.querySelector('#ios [data-stage-picture] img.cp')?.naturalWidth > 0`);
      await dragPicture(true);
      await act('stage-done');
      assert(await evaluate(`!live.ui.previewMode && !live.ui.stage && !live.snap.settings.showsPreview`));
    }
    await press('#ios .dock-action');
    assert(await evaluate('!live.snap.session && !live.snap.settings.showsPreview'));

    // 没有失败记录的等待：旧地址上的发现行尚未确认身份，不能拿它做等待操作的目标。
    await open('first');
    await evaluate(`(() => {
      const sinkID = protocolOf(live);
      const peer = {sinkID,id:'192.0.2.77:5',identity:'wanted',name:'原车'};
      live.castWhenListed(peer);
      live.discovered({kind:'appeared',peer:{...peer,identity:null,origin:'probed',name:'候选'}},sinkID,live.round);
      live.emit();
    })()`);
    await wait(`document.querySelector('#ios .home-hero .nm')?.innerText === '原车'`);
    assert(await evaluate(`!live.snap.session && !live.snap.lastFailure && live.snap.awaitedReceiver.state === 'waiting'
      && !document.querySelector('#ios .vehicle .home-action') && !!document.querySelector('#ios .cancel-connection')`));
    await advance(60000);
    assert(await evaluate(`!live.snap.session && live.snap.awaitedReceiver.state === 'timedOut'`));
    await act('wait-again');
    await act('open-wait');
    assert(await evaluate(`document.querySelector('#ios .content').innerText.includes('正在等待车机重新出现')`));
    await act('stop-waiting');
    assert(await evaluate(`!live.snap.session && !live.snap.awaitedReceiver && !live.ui.castStack.length`));

    await open('preview-live');
    await act('open-diagnostics');
    await evaluate('live.stopCasting();live.emit()');
    await wait(`!live.ui.castStack.length && !!document.querySelector('#ios .home-nav')`);
    assert(await evaluate(`!document.querySelector('#ios [data-stat]')`));
    for (const lang of ['zh','en']) {
      await open('carlist-both', `&lang=${lang}`);
      assert(await evaluate(`(() => {
        const label = document.querySelector('#ios .home-hero .home-row').getAttribute('aria-label');
        return label.split(copyOf(prefs.lang).b.cars.foundOnWiFi).length === 2;
      })()`), `${lang} 双通道发现需明确读出 Wi-Fi，且只说一次`);
      await open('ble-cast-joining', `&lang=${lang}`);
      await advance(1500);
      assert(await evaluate(`(() => {
        const L = copyOf(prefs.lang), card = document.querySelector('#ios .home-hero');
        const step = card.querySelector('.deck-steps [aria-current="step"]');
        return card.querySelector('.home-row .s').innerText.trim() === L.card.searching
          && step.innerText.trim() === L.b.deck.find
          && step.querySelector('b > svg').getAnimations({subtree:true}).some(a => a.playState === 'running');
      })()`), `${lang} 热点连通后主卡应切到查找，当前图标显示搜索波纹`);
      await press('#ios .home-hero .home-row');
      assert(await evaluate(`(() => {
        const L = copyOf(prefs.lang), head = document.querySelector('#ios .detail-head');
        return head.querySelector('.t').innerText.trim() === L.card.searching
          && head.querySelector('.s').innerText.trim() === L.b.ble.joinedHotspotSearchDetail;
      })()`), `${lang} 车机详情应与查找步骤一致`);
    }
    await open('preview-operate-portrait');
    await measure({
      '.pstage-picture': [13, 327, 364, 128],
      '.pstage-foot .pstage-seg': [32, 722, 186, 54],
      '.pstage-foot .pstage-btn': [238, 723, 120, 52],
    });
    await open('preview-operate', '&orient=landscape');
    await measure({
      '.pstage-picture': [67, 71, 710, 251],
      '.pstage-bar .pstage-seg': [335, 10, 174, 50],
      '.pstage-bar .primary': [714, 12, 70, 46],
    });
    await dragPicture(true);
    await page.send('Emulation.setEmulatedMedia', { features: [{name:'prefers-reduced-motion',value:'reduce'}] });
    await open('carlist-joining');
    await checkStepMotion(true);
    await open('ready', '&lang=en&orient=landscape');
    assert(await evaluate(`!!document.querySelector('#ios .cast-signal') && !document.querySelector('#ios button.cast-signal')`));
    assert.deepEqual(page.exceptions, []);
    assert.deepEqual(page.console.filter(line => line.startsWith('[error]')), []);
    console.log(`PASS ${width}×${height} ${touch ? 'touch' : 'mouse'}：定位、引导、添加、详情、投屏、预览、中断、诊断、设置与停止`);
  } finally {
    await page.close();
  }
}

try {
  for (const [w,h,touch] of [[1440,1100,false], [390,844,true], [320,568,true]]) await run(w,h,touch);
} finally {
  await chrome.close();
}
