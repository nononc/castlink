// node --test mockups/check-preview.mjs
// 整屏预览：状态机用虚拟时间，指针捕获必须交给浏览器，不能用合成的 pointerup 代替。
import assert from 'node:assert/strict';
import { after, before, test } from 'node:test';
import { launchChrome } from '../Tools/browser-e2e/cdp.mjs';

let browser, page;
const paint = () => page.eval('new Promise(done => requestAnimationFrame(() => requestAnimationFrame(() => done(true))))');

before(async () => {
  browser = await launchChrome();
  page = await browser.newPage();
  await page.send('Emulation.setDeviceMetricsOverride', {width:1160, height:870, deviceScaleFactor:1, mobile:true});
  await page.send('Emulation.setTouchEmulationEnabled', {enabled:true, maxTouchPoints:5});
  await page.goto(new URL('index.html#preset=preview-operate&orient=landscape&speed=0', import.meta.url).href);
  await page.waitFor('!!document.querySelector("#ios .pstage-dock")');
});
after(async () => { await browser?.close(); });

for (const [preset, width, height] of [
  ['preview-operate-16x9', 1920, 1080], ['preview-operate-2x1', 1920, 960], ['preview-operate', 1904, 672],
]) {
  test(`${preset}：首轮、断线等待和再次协商用同一个画幅`, async () => {
    const values = await page.eval(`(() => {
      const p = new Proto({});
      p.applyPreset('${preset}');
      const session = () => [p.snap.session.phase.format.width,p.snap.session.phase.format.height];
      const first = session();
      p.interrupt();
      const cached = sizeOfB(p,sizeKeyB(p.snap.session.peer));
      const waiting = stageLayout(p).picture;
      p.advance(12000);
      return {first,cached,ratio:waiting.w/waiting.h,again:session(),count:p.snap.session.reconnects};
    })()`);
    assert.deepEqual(values.first,[width,height]);
    assert.equal(values.count,1);
    assert.deepEqual([values.cached,values.again], [values.first,values.first]);
    assert(Math.abs(values.ratio-width/height)<1e-6);
  });
}

for (const dismiss of ['继续观看', '到期']) {
  test(`新画面恢复后${dismiss}，提示消失但不自动恢复触控`, async () => {
    const result = await page.eval(`(() => {
      const p = new Proto({}), L = copyOf('zh');
      p.applyPreset('preview-operate');
      p.interrupt();
      for (let n=0;n<120 && !p.hasStagePicture();n++) p.advance(100);
      const notice = () => previewStageB(p,L).includes(L.b.preview.updated);
      const shown = notice();
      ${dismiss === '到期' ? 'p.advance(2200);' : "p.stageSelect('watch');"}
      const visible = notice();
      const mode = p.ui.stage.mode, blocked = p.stageTouch('began',1,.5,.5);
      p.stageSelect('operate');
      return {shown,visible,mode,blocked,confirmed:p.stageTouch('began',2,.5,.5)};
    })()`);
    assert.deepEqual(result, {shown:true,visible:false,mode:'watch',blocked:'notCasting',confirmed:'delivered'});
  });
}

test('第一次恢复提示的到期不能把第二次的车机接管提示清掉', async () => {
  const result = await page.eval(`(() => {
    const p = new Proto({}), L = copyOf('zh');
    p.applyPreset('preview-operate');
    p.interrupt();
    for (let n=0;n<120 && !p.hasStagePicture();n++) p.advance(100);
    p.advance(1300);
    const updated = previewStageB(p,L).includes(L.b.preview.updated);
    p.stageSelect('operate');
    p.world.carTouching = true;
    p.stageTouch('began',1,.3,.5);
    p.advance(900);
    const blocked = previewStageB(p,L).includes(L.b.preview.blockedByCar);
    p.advance(1200);
    return {updated,blocked,expired:!p.ui.stage.blocked,mode:p.ui.stage.mode};
  })()`);
  assert.deepEqual(result,{updated:true,blocked:true,expired:true,mode:'watch'});
});

test('16:9：侧栏收起后画面右边缘仍能点击', async () => {
  await page.eval(`live.applyPreset('preview-operate-16x9');live.emit()`);
  await paint();
  await page.eval(`document.querySelector('#ios').scrollIntoView({block:'center'});
    document.querySelector('#ios [data-act="stage-grip"]').click()`);
  await paint();
  const hit = await page.eval(`(() => {
    const d = document.querySelector('#ios .pstage-dock.compact').getBoundingClientRect();
    const v = document.querySelector('#ios .pstage-picture').getBoundingClientRect();
    return {clear:d.left >= v.right, clickable:!!document.elementFromPoint(v.right-2,v.top+v.height/2)?.closest('[data-stage-picture]')};
  })()`);
  assert.deepEqual(hit,{clear:true,clickable:true});
});

test('一指按住画面，第二指把工具栏拖到第一指下面，第一指仍能移动和抬起', async () => {
  await page.eval(`live.applyPreset('preview-operate-2x1');live.emit()`);
  await paint();
  await page.eval(`document.querySelector('#ios').scrollIntoView({block:'center'})`);
  await paint();
  const {map,grip,destination} = await page.eval(`(() => {
    const video = document.querySelector('#ios .pstage-picture').getBoundingClientRect();
    const grip = document.querySelector('#ios [data-act="stage-grip"]').getBoundingClientRect();
    const map = {id:1,x:video.left+video.width*.3,y:video.top+video.height*.5};
    return {map,grip:{id:2,x:grip.left+grip.width/2,y:grip.top+grip.height/2},
      destination:{id:2,x:map.x-grip.width*1.4,y:map.y}};
  })()`);
  await page.touch('touchStart',[map]);
  await page.touch('touchStart',[map,grip]);
  await page.touch('touchMove',[map,destination]);
  await paint();
  // CDP 这里列出的是本次抬起的触点；地图上的手指仍然按着。
  await page.touch('touchEnd',[destination]);
  await paint();
  assert(await page.eval(`!!document.elementFromPoint(${map.x},${map.y})?.closest('.pstage-dock')`));
  await page.touch('touchMove',[{...map, x:map.x+6, y:map.y+3}]);
  await page.touch('touchEnd',[]);
  await paint();
  const events = await page.eval(`({down:live.ui.touches.down.size,log:live.ui.touches.log.map(e=>[e.slot,e.phase])})`);
  assert.deepEqual(events, {down:0,log:[[0,'began'],[0,'moved'],[0,'ended']]});
});
