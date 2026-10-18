/* Real Chromium DOM + upstream LuCI DOM helper, no router or real RPC calls. */
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const { chromium } = require('playwright');
const base = path.resolve(__dirname, '..');
const source = fs.readFileSync(process.env.NST_VIEW_SOURCE || path.join(base, 'root/www/luci-static/resources/view/network-stability/main.js'), 'utf8');
const domSource = fs.readFileSync(path.join(__dirname, 'fixtures/luci-dom-25.12.js'), 'utf8');
const version = fs.readFileSync(path.join(base, 'build.py'), 'utf8').match(/VERSION = "([^"]+)"/)[1];

(async () => {
    const channel = process.env.NST_BROWSER_CHANNEL || 'chrome';
    const browser = await chromium.launch({ headless: true, channel: channel === 'bundled' ? undefined : channel });
    try {
        const page = await browser.newPage({ viewport: { width: 1440, height: 1000 } });
        const browserErrors=[];page.on('pageerror',e=>browserErrors.push(e.message));
        await page.setContent('<!doctype html><html><body><main id="app"></main></body></html>');
        await page.addStyleTag({ content: 'body{margin:0;background:#f5f7fb;color:#263445;font:14px/1.5 system-ui,"Microsoft YaHei",sans-serif}main{max-width:1370px;margin:28px auto;padding:0 24px}input,select,textarea{padding:7px;border:1px solid #cdd5df;border-radius:5px;font:inherit}.cbi-button{border:1px solid #cdd5df;border-radius:5px;padding:8px 14px;background:#fff;font:inherit;cursor:pointer}.cbi-button:disabled{opacity:.5}h2{font-size:24px}h3{font-size:18px}' });
        // Reproduce a theme making save captions white on white, with higher
        // selector specificity and !important than the plugin's regular CSS.
        await page.addStyleTag({ content: '#app .cbi-button.cbi-button-save{color:#fff!important;background-color:#fff!important;background-image:linear-gradient(#fff,#fff)!important}' });
        await page.evaluate(() => { window.Class = { singleton: spec => spec }; });
        await page.addScriptTag({ content: domSource });
        async function render(permission, settings = {}, devices = [
            { name: '测试设备', ip: '192.168.1.100', mac: 'aa:bb:cc:dd:ee:02', interface: 'br-lan', presence: 'reachable' },
            { name: '静态地址设备', ip: '192.168.1.101', mac: 'aa:bb:cc:dd:ee:04', interface: 'br-lan', presence: 'discovered' }
        ]) {
            return page.evaluate(({ source, permission, settings, devices, version }) => {
                window.rpcCalls = []; window.nextStartState = null; window.failNextSave = false; window.deferNextSave = false; window.finishSave = null;
                const sample = { version, running: false, applied: false, phase: 'stopped', router_time: '2026-10-12 17:47:00',
                    interfaces: ['br-lan', 'br-guest', 'docker0'], settings, devices };
                window.sample = sample;
                const fs = { exec: (path, args) => {
                    window.rpcCalls.push({ path, args });
                    if (path.endsWith('-status')) return Promise.resolve({ code: 0, stdout: JSON.stringify(sample) });
                    if (path.endsWith('-logs')) return Promise.resolve({ code: 0, stdout: window.previewLogText || '2026-10-12 [信息] 测试日志\n2026-10-12 [错误] 测试错误' });
                    if (args[0] === 'save' && window.failNextSave) { window.failNextSave = false; return Promise.resolve({ code: 1, stderr: '保存失败（测试）' }); }
                    if (args[0] === 'save') { const flag=sample.settings.autostart||'0'; Object.assign(sample.settings,JSON.parse(args[1])); sample.settings.autostart=flag; sample.pending_changes=sample.running; }
                    if (args[0] === 'save_presets') Object.assign(sample.settings, JSON.parse(args[1]));
                    if (args[0] === 'save_logs') Object.assign(sample.settings, JSON.parse(args[1]));
                    if (args[0] === 'start') { Object.assign(sample, window.nextStartState || { running: true, applied: true, phase: 'active' }); sample.session = Object.assign({}, sample.settings); sample.settings.autostart = '1'; sample.pending_changes=false; }
                    if (args[0] === 'stop') { Object.assign(sample, { running: false, applied: false, phase: 'stopped' }); sample.settings.autostart = '0'; }
                    if (args[0] === 'save' && window.deferNextSave) { window.deferNextSave = false; return new Promise(resolve => { window.finishSave = () => resolve({ code: 0, stdout: '已保存。' }); }); }
                    return Promise.resolve({ code: 0, stdout: '操作完成。' });
                } };
                const E = window.testDOM.create.bind(window.testDOM);
                window.plugin = new Function('view', 'fs', 'ui', 'poll', 'E', 'L', source)(
                    { extend: spec => spec }, fs, { showModal() {}, hideModal() {} }, { add(fn) { window.pollTask = fn; } }, E,
                    { hasViewPermission: () => permission });
                document.getElementById('app').replaceChildren(plugin.render(sample));
                return { disabled: Object.values(plugin.fields).some(f => f.disabled && f !== plugin.fields.duration),
                    mode: plugin.fields.mode.value, interface: plugin.fields.interface.value,
                    upload: plugin.fields.upload.checked,
                    schedule: plugin.fields.schedule.value === '1' };
            }, { source, permission, settings, devices, version });
        }
        const save = () => page.getByRole('button', { name: '保存设置', exact: true });
        const pause = () => page.getByRole('button', { name: '暂停计划并恢复', exact: true });
        const rows = page.locator('.nst-weekly-row');
        async function openDevices() { if(!await page.locator('#nst-device-picker').isVisible()) await page.getByRole('button',{name:'选择设备',exact:true}).click(); }
        async function editRow(n) { if(!await rows.nth(n).locator('.nst-slot-editor').isVisible()) await rows.nth(n).getByRole('button',{name:'编辑',exact:true}).click(); }
        async function setLevel(n, value) { await editRow(n); await rows.nth(n).getByRole('combobox',{name:'强度',exact:true}).selectOption(value); }

        await render(true);
        assert.equal(await save().count(), 1);
        assert.equal(await page.getByRole('button', { name: '开始测试', exact: true }).count(), 0);
        assert.equal(await page.locator('#nst-plan-type').count(), 0);
        assert.equal(await page.locator('input[type=number]:visible').count(), 0);
        assert.equal(await rows.count(), 1);
        assert.deepEqual(await page.evaluate(() => plugin.slotValues()), ['1234567|20:30|22:00|mild|continuous']);
        assert.match(await page.evaluate(() => plugin.statusBox.textContent), /计划已暂停/);
        const colors = await save().evaluate(node => { const s=getComputedStyle(node);return [s.color,s.backgroundColor,s.backgroundImage]; });
        assert.deepEqual(colors, ['rgb(255, 255, 255)', 'rgb(97, 107, 231)', 'none']);
        const run = () => page.getByRole('button', {name: /^(启用计划|更新运行计划|计划已启用)$/, exact:true});
        // Default compact layout hides controls without changing or saving data.
        assert.equal(await page.locator('#nst-device-picker').isVisible(),false);
        assert.equal(await page.locator('.nst-slot-editor:visible').count(),0);
        assert.equal(await page.locator('.nst-folds>details').count(),2);
        assert.equal(await page.locator('.nst-summary-days').first().textContent(),'每天');
        await editRow(0);
        await page.evaluate(()=>pollTask());
        assert.equal(await rows.nth(0).locator('.nst-slot-editor').isVisible(),true);
        await rows.nth(0).getByRole('button',{name:'收起',exact:true}).click();
        assert.equal(await rows.nth(0).locator('.nst-slot-editor').isVisible(),false);
        assert.equal(await page.evaluate(()=>rpcCalls.some(c=>c.path.endsWith('-control'))),false);
        // Saving never starts a paused plan. Starting never saves a draft.
        assert.equal(await page.locator('#nst-autostart').count(),0);
        assert.equal(await run().isDisabled(),true); // legacy migration must be saved first
        await page.evaluate(()=>plugin.act('start'));
        assert.match(await page.evaluate(()=>plugin.message.textContent),/先点击.*保存设置/);
        await openDevices();
        await page.locator('.nst-device-select').nth(0).check();
        await save().click(); await page.waitForFunction(()=>!plugin.busy);
        let actions = await page.evaluate(()=>rpcCalls.filter(c=>c.path.endsWith('-control')).map(c=>c.args[0]));
        assert.deepEqual(actions,['save']);
        assert.equal(await page.evaluate(()=>sample.running),false);
        let submitted = await page.evaluate(()=>JSON.parse(rpcCalls.find(c=>c.args[0]==='save').args[1]));
        assert.equal(submitted.plan_type,'weekly');assert.equal(submitted.mild_delay,'30');assert.equal(submitted.log_interval,'5');
        assert.match(await page.locator('#nst-save-notice').textContent(),/全部设置已保存/);
        await run().click();await page.waitForFunction(()=>!plugin.busy);
        actions=await page.evaluate(()=>rpcCalls.filter(c=>c.path.endsWith('-control')).map(c=>c.args[0]));
        assert.deepEqual(actions,['save','start']);
        assert.equal(await page.evaluate(()=>rpcCalls.find(c=>c.args[0]==='start').args.length),1);
        assert.equal(await run().isDisabled(),true);
        await page.evaluate(()=>{ Object.assign(sample, {applied:false,phase:'waiting',router_time:'2026-10-17 23:01:23', next_slot:{weekday:6,start:'23:59',level:'medium',style:'continuous',after_seconds:3457}});return pollTask(); });
        assert.match(await page.evaluate(()=>plugin.statusBox.textContent),/计划已启用 · 等待执行/);
        assert.match(await page.evaluate(()=>plugin.statusBox.textContent),/下次执行：周六 23:59/);
        assert.match(await page.evaluate(()=>plugin.statusBox.textContent),/2026-10-17 周六/);
        // Saving while running leaves the old session active until explicit update.
        await setLevel(0,'severe');
        assert.equal(await run().isDisabled(),true);
        await save().click();await page.waitForFunction(()=>!plugin.busy);
        assert.equal(await page.evaluate(()=>sample.running),true);
        assert.match(await page.evaluate(()=>sample.session.weekly_slots[0]),/mild/);
        assert.equal(await run().textContent(),'更新运行计划');
        assert.match(await page.evaluate(()=>plugin.runNotice.textContent),/当前仍使用旧方案/);
        await run().click();await page.waitForFunction(()=>!plugin.busy);
        assert.match(await page.evaluate(()=>sample.session.weekly_slots[0]),/severe/);
        // Pausing immediately retains unrelated unsaved edits.
        await setLevel(0,'medium');
        await pause().click();await page.waitForFunction(()=>!plugin.busy);
        assert.equal(await page.evaluate(()=>sample.running),false);
        assert.match(await page.locator('#nst-save-notice').textContent(),/未保存/);
        assert.equal(await rows.nth(0).getByRole('combobox',{name:'强度',exact:true}).inputValue(),'medium');
        await save().click();await page.waitForFunction(()=>!plugin.busy);
        assert.equal(await page.evaluate(()=>sample.settings.autostart),'0');
        assert.equal(await page.evaluate(()=>sample.running),false);
        // Old daily plans become a single all-week row without changing their timing or grade.
        await render(true,{mode:'burst',burst_level:'medium',start_time:'23:00',end_time:'02:00',autostart:'1',targets:['aa:bb:cc:dd:ee:02']});
        assert.deepEqual(await page.evaluate(()=>plugin.slotValues()), ['1234567|23:00|02:00|medium|intermittent']);
        // Templates, log preferences and the table are one transaction, with one save button.
        await page.locator('#nst-settings>summary').click();
        await page.locator('#nst-mild_delay').fill('37');
        await page.locator('#nst-logs>summary').click();
        await page.locator('#nst-log_interval').fill('10');
        await page.locator('#nst-log_auto_clear').check();
        await page.locator('#nst-log_clear_time').fill('04:15');
        await save().click(); await page.waitForFunction(()=>!plugin.busy);
        submitted=await page.evaluate(()=>JSON.parse(rpcCalls.find(c=>c.args[0]==='save').args[1]));
        assert.equal(submitted.mild_delay,'37');assert.equal(submitted.log_interval,'10');assert.equal(submitted.log_auto_clear,'1');
        assert.equal(await page.getByRole('button',{name:/^保存/}).count(),1);
        assert.match(await page.locator('#nst-save-notice').textContent(),/全部设置已保存/);
        await page.locator('#nst-severe_loss').fill('31'); await save().click();
        assert.equal(await page.evaluate(()=>document.activeElement.id),'nst-severe_loss');
        assert.equal(await page.evaluate(()=>rpcCalls.filter(c=>c.args[0]==='save').length),1);
        // Failed save and in-flight edits remain dirty, without any run action.
        await render(true,{targets:['aa:bb:cc:dd:ee:02']});
        await setLevel(0,'severe');
        await page.evaluate(()=>{window.failNextSave=true;});
        await save().click();await page.waitForFunction(()=>!plugin.busy);
        assert.match(await page.evaluate(()=>plugin.message.textContent),/保存失败/);
        assert.match(await page.locator('#nst-save-notice').textContent(),/未保存/);
        await page.evaluate(()=>{window.deferNextSave=true;});
        await save().click();await page.waitForFunction(()=>typeof window.finishSave==='function');
        await setLevel(0,'medium');
        await page.evaluate(()=>window.finishSave());await page.waitForFunction(()=>!plugin.busy);
        assert.match(await page.locator('#nst-save-notice').textContent(),/未保存/);
        assert.match(await page.evaluate(()=>sample.settings.weekly_slots[0]),/severe/);
        // Adjacent rows, overlaps and the Sunday-to-Monday boundary.
        await render(true,{plan_type:'weekly',weekly_slots:['7|23:00|01:00|severe|continuous','1|01:00|02:00|mild|intermittent']});
        await save().click();await page.waitForFunction(()=>!plugin.busy);
        assert.equal(await page.evaluate(()=>rpcCalls.filter(c=>c.args[0]==='save').length),1);
        await editRow(1);await rows.nth(1).locator('input[type=time]').nth(0).fill('00:30');await save().click();
        assert.match(await page.evaluate(()=>plugin.message.textContent),/重叠/);
        assert.equal(await page.evaluate(()=>rpcCalls.filter(c=>c.args[0]==='save').length),1);
        await rows.nth(1).getByRole('button',{name:'删除时间段'}).click();
        await editRow(0);await rows.nth(0).getByRole('checkbox',{name:'周日',exact:true}).uncheck();await save().click();
        assert.match(await page.evaluate(()=>plugin.message.textContent),/至少选择一个星期/);
        // Device search and periodic refresh retain unsaved selections.
        await render(true);
        await openDevices();
        await page.locator('.nst-device-select').nth(0).check();await page.locator('.nst-device-select').nth(1).check();
        await page.getByRole('searchbox',{name:'搜索设备'}).fill('192.168.1.101');
        assert.equal(await page.locator('.nst-device-row:visible').count(),1);
        await page.evaluate(()=>pollTask());assert.equal(await page.locator('.nst-device-select:checked').count(),2);
        // Actual runtime and live logs remain separate from the draft.
        await page.evaluate(()=>{ Object.assign(sample,{running:true,applied:true,phase:'active',traffic_available:true,delay:90,jitter:45,loss:3,down_packets:100,up_packets:70,level:'medium',session:{id:'123',mode:'burst',burst_level:'medium',plan_type:'weekly',slot_days:'6',start_time:'22:00',end_time:'23:59'},traffic:[{target:'aa:bb:cc:dd:ee:02',down:10,up:20}]});return pollTask(); });
        assert.match(await page.evaluate(()=>plugin.statusBox.textContent),/正在执行 · 明显 · 间歇/);
        await page.locator('#nst-logs>summary').click();
        await page.waitForFunction(()=>plugin.liveBox.value.includes('接收累计 10'));
        await page.evaluate(()=>{sample.traffic[0].down+=2;sample.traffic[0].up+=3;return pollTask();});
        assert.match(await page.getByRole('textbox',{name:'设备实时日志'}).inputValue(),/接收新增 2 包.*发送新增 3 包/);
        await page.evaluate(()=>{sample.phase='normal';sample.delay=0;sample.jitter=0;sample.loss=0;return pollTask();});
        assert.match(await page.evaluate(()=>plugin.statusBox.textContent),/正常间隔 · 网络保持正常/);
        // A stopped process is not proof that orphan kernel rules are gone.
        await page.evaluate(()=>{Object.assign(sample,{running:false,applied:false,residual_rules:true,error:''});return pollTask();});
        assert.match(await page.evaluate(()=>plugin.statusBox.textContent),/残留测试规则/);
        assert.doesNotMatch(await page.evaluate(()=>plugin.statusBox.textContent),/网络保持正常/);
        assert.equal(await page.locator('.nst-status').getAttribute('data-state'),'error');
        assert.match(await page.evaluate(()=>plugin.runNotice.textContent),/残留测试规则/);
        // All write controls are disabled for read-only sessions.
        await render(false,{plan_type:'weekly',weekly_slots:['6|19:00|20:00|mild|continuous']});
        assert.equal(await rows.locator('input:enabled,select:enabled,button:enabled').count(),0);
        assert.equal(await save().isDisabled(),true);assert.equal(await pause().isDisabled(),true);
        await page.evaluate(()=>plugin.act('save'));assert.equal(await page.evaluate(()=>rpcCalls.some(c=>c.args[0]==='save')),false);
        // Presets, summaries and collapse behavior preserve exact wire values.
        await render(true,{plan_type:'weekly',targets:['aa:bb:cc:dd:ee:02'],weekly_slots:['7|23:00|01:00|severe|continuous']});
        assert.match(await page.locator('#nst-selected-devices').textContent(),/测试设备/);
        assert.match(await rows.nth(0).locator('.nst-summary-time').textContent(),/次日/);
        await editRow(0);
        await rows.nth(0).getByRole('button',{name:'工作日',exact:true}).click();
        assert.deepEqual(await page.evaluate(()=>plugin.slotValues()),['12345|23:00|01:00|severe|continuous']);
        assert.equal(await rows.nth(0).locator('.nst-summary-days').textContent(),'工作日');
        await rows.nth(0).getByRole('button',{name:'周末',exact:true}).click();
        assert.match(await page.evaluate(()=>plugin.slotValues()[0]),/^67\|/);
        await rows.nth(0).getByRole('button',{name:'自选',exact:true}).click();
        await rows.nth(0).getByRole('checkbox',{name:'周六',exact:true}).uncheck();
        assert.equal(await rows.nth(0).locator('.nst-summary-days').textContent(),'周日');
        await rows.nth(0).getByRole('button',{name:'收起',exact:true}).click();
        // Invalid collapsed content is expanded and focused on save.
        await page.evaluate(()=>{plugin.weeklyRows[0].end.value='23:00';plugin.updateMode();});
        await save().click();
        assert.equal(await rows.nth(0).locator('.nst-slot-editor').isVisible(),true);
        assert.equal(await page.evaluate(()=>document.activeElement===plugin.weeklyRows[0].start),true);
        // A new row opens immediately, uses a unique editor id, and survives polling.
        await page.locator('#nst-add-slot').click();
        assert.equal(await rows.count(),2);
        assert.equal(await rows.nth(1).locator('.nst-slot-editor').isVisible(),true);
        const editorIds=await page.locator('.nst-slot-editor').evaluateAll(nodes=>nodes.map(n=>n.id));
        assert.equal(new Set(editorIds).size,2);
        await page.evaluate(()=>pollTask());
        assert.equal(await rows.nth(1).locator('.nst-slot-editor').isVisible(),true);
        // Device summary remains visible when closing and refreshing selection.
        await openDevices();
        await page.locator('.nst-device-select').nth(1).check();
        assert.equal(await page.locator('#nst-selected-devices .nst-device-tag').count(),2);
        await page.getByRole('button',{name:'收起设备列表',exact:true}).click();
        await page.evaluate(()=>pollTask());
        assert.equal(await page.locator('#nst-device-picker').isVisible(),false);
        assert.equal(await page.locator('#nst-selected-devices .nst-device-tag').count(),2);
        // Validation opens nested settings panels before focusing hidden inputs.
        await page.evaluate(()=>{plugin.weeklyRows[0].end.value='01:00';plugin.weeklyRows.splice(1,1)[0].node.remove();plugin.presetFields.severe_loss.value='31';});
        await save().click();
        assert.equal(await page.locator('#nst-settings').evaluate(n=>n.open),true);
        assert.equal(await page.evaluate(()=>document.activeElement.id),'nst-severe_loss');
        // A single save remains visible while editing any lower panel.
        await render(true,{plan_type:'weekly',weekly_slots:['6|19:00|20:00|mild|continuous']});
        for (const id of ['nst-templates','nst-advanced','nst-logs']) {
            await page.locator('#'+id).evaluate(node=>{let parent=node.parentElement.closest('details');if(parent)parent.open=true;node.open=true;node.scrollIntoView({block:'center'});});
            const box=await save().boundingBox();
            assert.ok(box.y>=0 && box.y+box.height<=1000,'save stays in viewport for '+id);
        }
        assert.equal(await page.getByRole('button',{name:/^保存/}).count(),1);
        // Desktop and mobile previews, including the confusing waiting case.
        const previewDevices=[{name:'手机 A',mac:'aa:bb:cc:dd:ee:02',ip:'192.168.100.104',interface:'br-lan',presence:'reachable'},{name:'手机 B',mac:'aa:bb:cc:dd:ee:04',ip:'192.168.100.198',interface:'br-lan',presence:'lease'}];
        await render(true,{autostart:'1',plan_type:'weekly',targets:['aa:bb:cc:dd:ee:02'],weekly_slots:['12345|08:00|23:59|mild|intermittent','67|23:59|07:59|medium|continuous']},previewDevices);
        await page.evaluate(()=>{Object.assign(sample,{running:true,phase:'waiting',router_time:'2026-10-17 23:01:23',next_slot:{weekday:6,start:'23:59',level:'medium',style:'continuous',after_seconds:3457},session:{plan_type:'weekly'}});return pollTask();});
        // Simulate LuCI's sidebar and narrow embedded content on a wide desktop.
        await page.locator('#app').evaluate(n=>n.style.width='660px');
        assert.equal(await page.locator('.nst-table-heading').isVisible(),false);
        assert.equal(await page.locator('.nst-wrap').evaluate(n=>n.scrollWidth<=n.clientWidth),true);
        await page.locator('#app').evaluate(n=>n.style.width='');
        fs.mkdirSync(path.join(base,'dist'),{recursive:true});
        fs.mkdirSync(path.join(base,'../docs/images'), {recursive:true});
        await page.screenshot({path:path.join(base,'../docs/images/desktop.png'),fullPage:true});
        await page.setViewportSize({width:390,height:844});
        assert.equal(await page.evaluate(()=>document.documentElement.scrollWidth<=390),true);
        await page.screenshot({path:path.join(base,'../docs/images/mobile.png'),fullPage:true});
        // Expanded editors and nested settings must fit narrow screens too.
        for(const width of [320,390,768]) {
            await page.setViewportSize({width,height:900});
            await editRow(0);await openDevices();
            await page.locator('#nst-settings').evaluate(n=>{n.open=true;});
            assert.equal(await page.evaluate(()=>document.documentElement.scrollWidth<=innerWidth),true,'expanded width '+width);
        }
        assert.deepEqual(browserErrors,[]);
        console.log('UI PASS: compact summaries and single column, collapsed device picker, inline editors and weekday presets, validation reveal,  one calendar, separate save/start/pause, explicit runtime update, sticky save, migration, next execution, atomic draft tracking, weekly validation, devices, logs, readonly and mobile.');
    } finally { await browser.close(); }
})().catch(error => { console.error(error); process.exitCode = 1; });
