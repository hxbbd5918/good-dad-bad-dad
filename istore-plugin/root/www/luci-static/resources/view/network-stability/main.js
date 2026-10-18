'use strict';
'require view';
'require fs';
'require ui';
'require poll';

var STATUS = '/usr/libexec/network-stability-status';
var CONTROL = '/usr/libexec/network-stability-control';
var LOGS = '/usr/libexec/network-stability-logs';
var defaults = {
    interface: 'br-lan', mode: 'mild', plan_type: 'daily', weekly_slots: [], burst_level: 'mild', upload: '1', autostart: '0', duration: '0',
    schedule: '1', start_time: '20:30', end_time: '22:00', delay: '80', jitter: '20', loss: '1',
    delay_min: '30', delay_max: '100', jitter_min: '5', jitter_max: '25', loss_min: '0', loss_max: '2',
    period_min: '20', period_max: '60', normal_percent: '45', pass_ports: '53 443 67 68 123',
    log_interval: '5', log_auto_clear: '0', log_clear_time: '04:00', targets: []
};
var presetDefaults = {
    mild_delay: '30', mild_jitter: '15', mild_loss: '1',
    medium_delay: '90', medium_jitter: '45', medium_loss: '3',
    severe_delay: '150', severe_jitter: '60', severe_loss: '9'
};
Object.assign(defaults, presetDefaults, { trigger_gap_min: '30', trigger_gap_max: '120', trigger_hold_min: '10', trigger_hold_max: '30' });
function status() {
    return fs.exec(STATUS, []).then(function(r) {
        if (r.code !== 0) throw new Error(r.stderr || '读取状态失败');
        return JSON.parse(r.stdout);
    });
}
function control(action, value) {
    return fs.exec(CONTROL, value == null ? [action] : [action, JSON.stringify(value)]).then(function(r) {
        if (r.code !== 0) throw new Error((r.stderr || r.stdout || '操作失败').trim());
        return r.stdout;
    });
}
function ipv4(value) {
    if (!/^(\d{1,3}\.){3}\d{1,3}$/.test(value)) return false;
    var a = value.split('.');
    return a.every(function(n) { return /^(0|[1-9]\d*)$/.test(n) && +n <= 255; }) && +a[0] > 0 && +a[0] < 224 && +a[0] !== 127;
}
function mac(value) {
    return /^([0-9a-f]{2}:){5}[0-9a-f]{2}$/i.test(value) && !(parseInt(value.slice(0, 2), 16) & 1) && value !== '00:00:00:00:00:00';
}

return view.extend({
    load: function() { return status(); },
    render: function(data) {
        var self = this, editable = L.hasViewPermission(), settings = Object.assign({}, defaults, data.settings || {});
        this.fields = {}; this.logFields = {}; this.presetFields = {}; this.buttons = []; this.weeklyRows = []; this.rowSequence = 0;
        this.savedDrafts = null; this.needsMigration = settings.plan_type !== 'weekly';
        this.liveLines = []; this.livePrevious = {}; this.liveClearId = ''; this.busy = false; this.startRequested = 0;
        this.data = data; this.deviceSignature = ''; this.manualInterface = false;
        this.selectedTargets = new Set((settings.targets || []).map(function(value) { return value.toLowerCase(); }));
        function input(key, label, description, type, min, max) {
            var attrs = { id: 'nst-' + key, type: type || 'number', class: 'nst-input', disabled: editable ? null : true };
            if (type === 'checkbox') attrs.checked = settings[key] === '1' ? true : null;
            else attrs.value = settings[key] == null || settings[key] === '' ? defaults[key] : settings[key];
            if (min != null) { attrs.min = min; attrs.max = max; attrs.step = 1; }
            var node = E('input', attrs);
            (key.indexOf('log_') === 0 ? self.logFields : Object.hasOwn(presetDefaults, key) ? self.presetFields : self.fields)[key] = node;
            return E('div', { class: 'nst-field' }, [E('label', { for: attrs.id }, label), node, description ? E('small', {}, description) : '']);
        }
        function button(text, action, cls) {
            var node = E('button', { type: 'button', class: 'cbi-button ' + (cls || ''), disabled: editable ? null : true, click: function() { self.act(action); } }, text);
            if (action === 'save') {
                node.style.setProperty('color', '#fff', 'important'); node.style.setProperty('background', '#616be7', 'important');
                node.style.setProperty('border-color', '#616be7', 'important'); node.style.setProperty('text-shadow', 'none', 'important');
            }
            self.buttons.push(node); return node;
        }
        function card(title, children) { return E('section', { class: 'nst-card' }, [E('h3', {}, title), E('div', { class: 'nst-grid' }, children)]); }
        function fold(title, children, id) { return E('details', { class: 'nst-fold', id: id }, [E('summary', {}, title)].concat(children)); }
        // Keep wire compatibility in one place. All visible scheduling is weekly.
        Object.keys(defaults).forEach(function(key) {
            if (key === 'targets' || key === 'weekly_slots' || key.indexOf('log_') === 0 || Object.hasOwn(presetDefaults, key)) return;
            self.fields[key] = E('input', { type: 'hidden', value: String(defaults[key]), disabled: editable ? null : true });
        });
        this.fields.plan_type.value = 'weekly';
        this.statusBox = E('div', { class: 'nst-status', 'aria-live': 'polite' });
        this.message = E('div', { class: 'nst-message', 'aria-live': 'polite' });
        this.planSaveNotice = E('p', { class: 'nst-plan-note', id: 'nst-save-notice', 'aria-live': 'polite' });
        this.templateSaveNotice = E('p', { class: 'nst-hint', 'aria-live': 'polite' });
        this.logSaveNotice = E('p', { class: 'nst-hint', 'aria-live': 'polite' });
        this.recoveryHint = E('span', {}, '时间段外保持正常 · 暂停后重启也保持暂停');
        this.deviceCount = E('span', { class: 'nst-count' });
        this.deviceSummary = E('div', { class: 'nst-device-summary', id: 'nst-selected-devices' });
        this.deviceBox = E('div', { id: 'nst-devices', class: 'nst-device-list' });
        this.deviceSearch = E('input', { type: 'search', class: 'nst-input nst-device-search', placeholder: '搜索名称或地址', 'aria-label': '搜索设备' });
        this.deviceSearch.addEventListener('input', function() { self.filterDevices(); });
        this.deviceTotal = E('span');
        this.devicePanel = E('div', { id: 'nst-device-picker', hidden: true }, [
            E('div', { class: 'nst-device-toolbar' }, [this.deviceSearch, E('button', { type: 'button', class: 'cbi-button', click: function() { self.refreshDevices(this); } }, '刷新设备列表')]),
            this.deviceBox, E('div', { class: 'nst-device-footer' }, [this.deviceTotal, E('span', {}, '最多选择 32 台')])
        ]);
        this.chooseDevices = E('button', { type: 'button', class: 'cbi-button', 'aria-expanded': 'false', 'aria-controls': 'nst-device-picker', click: function() {
            self.devicePanel.hidden = !self.devicePanel.hidden;
            self.chooseDevices.setAttribute('aria-expanded', String(!self.devicePanel.hidden));
            self.chooseDevices.textContent = self.devicePanel.hidden ? '选择设备' : '收起设备列表';
        } }, '选择设备');
        var interfaces = (data.interfaces || []).slice();
        if (interfaces.indexOf(settings.interface) < 0) interfaces.unshift(settings.interface);
        this.fields.interface = E('select', { id: 'nst-interface', class: 'nst-input', disabled: editable ? null : true }, interfaces.map(function(name) {
            return E('option', { value: name, selected: name === settings.interface ? true : null }, name);
        }));
        this.fields.interface.addEventListener('change', function() { self.manualInterface = true; self.updateDevices(self.data.devices || []); });
        this.weeklyBox = E('div', { class: 'nst-weekly-rows', id: 'nst-weekly-rows' });
        this.slotCount = E('span', { class: 'nst-count' });
        this.addSlotButton = E('button', { type: 'button', id: 'nst-add-slot', class: 'cbi-button', disabled: editable ? null : true, click: function() {
            if (self.weeklyRows.length >= 32) { self.message.textContent = '最多设置 32 个时间段。'; return; }
            var last = self.slotValues().slice(-1)[0], p = last ? last.split('|') : ['1234567', '19:00', '19:00'];
            var start = p[2], end = (+start.slice(0, 2) * 60 + +start.slice(3) + 30) % 1440;
            var row = self.addWeeklyRow(p[0] + '|' + start + '|' + String(Math.floor(end / 60)).padStart(2, '0') + ':' + String(end % 60).padStart(2, '0') + '|mild|continuous');
            self.setRowOpen(row, true); self.updateMode(); row.start.focus();
        } }, '＋ 添加时间段');
        this.buttons.push(this.addSlotButton);
        this.weeklyCard = E('section', { class: 'nst-card nst-calendar', id: 'nst-weekly-plan' }, [
            E('div', { class: 'nst-card-heading' }, [E('h3', {}, '执行时间表'), this.slotCount]),
            E('div', { class: 'nst-table-heading', 'aria-hidden': 'true' }, ['重复日期', '时间段', '强度', '运行方式', '操作'].map(function(label) { return E('span', {}, label); })),
            this.weeklyBox,
            E('div', { class: 'nst-calendar-footer' }, [this.addSlotButton, E('span', { class: 'nst-hint' }, '空档保持正常 · 支持跨午夜 · 最多 32 段')])
        ]);
        var slots = Array.isArray(settings.weekly_slots) && settings.plan_type === 'weekly' ? settings.weekly_slots : [];
        if (!slots.length) {
            var grade = ['mild', 'medium', 'severe'].indexOf(settings.mode) >= 0 ? settings.mode : settings.burst_level || 'mild';
            slots = ['1234567|' + (settings.start_time || '20:30') + '|' + (settings.end_time || '22:00') + '|' + grade + '|' + (settings.mode === 'burst' ? 'intermittent' : 'continuous')];
        }
        slots.forEach(function(slot) { self.addWeeklyRow(slot); });
        this.templatePanel = fold('强度模板', [E('p', { class: 'nst-hint' }, '三档参数由时间表引用。修改或恢复默认后，点击底部“保存设置”。'), this.templateSaveNotice,
            E('div', { class: 'nst-template-grid' }, [['mild', '轻微'], ['medium', '明显'], ['severe', '较强']].map(function(p) {
                return card(p[1], [input(p[0] + '_delay', '附加延迟（毫秒）', '', null, 0, 2000), input(p[0] + '_jitter', '抖动（毫秒）', '', null, 0, 1000), input(p[0] + '_loss', '丢包率（%）', '', null, 0, 30),
                    E('div', { class: 'nst-wide' }, button('恢复' + p[1] + '默认', 'reset_preset_' + p[0]))]);
            }))], 'nst-templates');
        this.advancedPanel = fold('间歇节奏与连接', [
            card('间歇节奏', [input('trigger_gap_min', '正常间隔最短（秒）', '', null, 5, 3600), input('trigger_gap_max', '正常间隔最长（秒）', '', null, 5, 3600), input('trigger_hold_min', '触发最短持续（秒）', '', null, 5, 600), input('trigger_hold_max', '触发最长持续（秒）', '所有间歇时段共用。间隔和持续时长随机，强度保持所选档位。', null, 5, 600)]),
            card('连接', [E('div', { class: 'nst-field' }, [E('label', { for: 'nst-interface' }, '设备所在网络'), this.fields.interface]), input('upload', '同时测试发送与接收', '', 'checkbox'), input('pass_ports', '保持正常的 UDP 端口', '通常保留默认。', 'text')]),
            E('div', { class: 'nst-actions' }, [button('检查环境', 'check'), button('卸载插件', 'uninstall', 'cbi-button-negative')])], 'nst-advanced');
        this.templatePanel.open = true;
        this.settingsPanel = fold('参数设置', [this.templatePanel, this.advancedPanel], 'nst-settings');
        this.statsBox = E('div', { class: 'nst-hint' });
        this.logBox = E('textarea', { class: 'nst-input nst-targets', rows: 10, readonly: true, 'aria-label': '运行日志' });
        this.liveBox = E('textarea', { class: 'nst-input nst-targets', rows: 7, readonly: true, 'aria-label': '设备实时日志' });
        this.liveUpdated = E('p', { class: 'nst-hint' });
        this.logPanel = fold('运行日志', [this.liveUpdated, this.liveBox, E('p', { class: 'nst-hint' }, '逐设备包数为进入测试队列前匹配的 UDP；丢弃数为所有设备合计。'), this.statsBox, this.logBox,
            E('div', { class: 'nst-actions' }, [E('button', { class: 'cbi-button', click: function() { self.refreshLogs(); } }, '刷新日志'), E('button', { class: 'cbi-button', click: function() { self.copyLogs(); } }, '复制日志'), button('清空日志', 'clear_logs')]),
            card('日志设置', [input('log_interval', '历史摘要间隔（分钟）', '', null, 1, 60), input('log_auto_clear', '每天自动清空', '', 'checkbox'), input('log_clear_time', '自动清空时间', '点击底部“保存设置”，不改变计划启停状态。', 'time')]), this.logSaveNotice], 'nst-logs');
        this.logPanel.addEventListener('toggle', function() { if (self.logPanel.open) { self.updateLiveLogs(self.data); self.refreshLogs(); } });
        this.saveButton = button('保存设置', 'save', 'cbi-button-save');
        this.runButton = button('启用计划', 'start');
        this.runNotice = E('p', { class: 'nst-hint', 'aria-live': 'polite' });
        this.saveTitle = E('strong', {}, '全部设置已保存');
        var css = `
.nst-wrap{container-type:inline-size;--nst-border:var(--border-color,#e2e6ef);--nst-surface:var(--background-color-high,#fff);--nst-muted:var(--text-color-secondary,#667085);--nst-soft:var(--background-color-low,#f6f7fb);--nst-accent:#616be7;width:100%;max-width:1180px;margin:0 auto;padding-bottom:16px;color:var(--text-color,#263445);font-size:14px;line-height:1.55}
.nst-wrap *{box-sizing:border-box}.nst-wrap [hidden]{display:none!important}.nst-wrap h2,.nst-wrap h3,.nst-wrap p{padding:0;box-shadow:none;background:none;height:auto;min-height:0;border:0}
.nst-heading{display:flex;align-items:center;justify-content:space-between;gap:16px;margin-bottom:18px}.nst-heading h2{font-size:23px!important;font-weight:650;margin:0!important;line-height:1.4!important}.nst-heading p{margin:5px 0 0;color:var(--nst-muted);font-size:12px}.nst-version,.nst-count{font-size:12px;white-space:nowrap;padding:4px 10px;border-radius:20px}.nst-version{color:var(--nst-muted);border:1px solid var(--nst-border)}.nst-count{background:#616be712;color:var(--nst-accent)}
.nst-card,.nst-runtime,.nst-fold{border:1px solid var(--nst-border);border-radius:10px;background:var(--nst-surface)}.nst-card{padding:18px 20px;margin:0 0 16px}.nst-card h3{margin:0;font-size:15px!important;line-height:1.5!important;font-weight:600}.nst-card-heading{display:flex;align-items:center;justify-content:space-between;gap:12px;margin-bottom:14px}.nst-device-heading{display:flex;align-items:center;gap:12px;flex-wrap:wrap}.nst-grid{display:grid;grid-template-columns:repeat(2,minmax(0,1fr));gap:14px 18px}.nst-wide{grid-column:1/-1}.nst-field{min-width:0}.nst-field label{display:block;margin:0 0 6px;font-size:12px;font-weight:500}.nst-field input,.nst-field select{scroll-margin-block:100px}.nst-input{width:100%;max-width:100%!important;min-height:38px;border:1px solid var(--nst-border)!important;border-radius:6px!important;background:var(--nst-surface);color:inherit;font:inherit;font-size:13px;padding:8px 10px!important;box-shadow:none!important}.nst-input:focus{outline:2px solid #616be733!important;outline-offset:1px;border-color:var(--nst-accent)!important}.nst-input[type=checkbox]{width:17px;height:17px;min-height:17px;padding:0!important}.nst-field small,.nst-hint{display:block;color:var(--nst-muted);line-height:1.65;font-size:12px;margin:7px 0 0}.nst-actions{display:flex;gap:10px;flex-wrap:wrap;margin:14px 0 0}.nst-wrap .cbi-button{min-height:35px;border:1px solid var(--nst-border)!important;border-radius:6px!important;box-shadow:none!important;font:inherit;font-size:12px;padding:7px 12px;cursor:pointer;background:var(--nst-surface);color:inherit}.nst-wrap .cbi-button:hover{filter:brightness(.97)}.nst-wrap .cbi-button:disabled{opacity:.5;cursor:default}.nst-wrap input[type=checkbox]{accent-color:var(--nst-accent)}.nst-wrap .nst-stop{color:#b54747!important;border-color:#e8caca!important}.nst-wrap [data-unsaved=true]{color:#a15c0b!important}
.nst-runtime{margin-bottom:16px}.nst-status{padding:17px 20px}.nst-status-head{display:flex;justify-content:space-between;align-items:center;gap:10px 16px;flex-wrap:wrap}.nst-state{display:inline-flex;align-items:center;gap:8px;font-size:14px;font-weight:600}.nst-state:before{content:'';width:8px;height:8px;background:#929bad;border-radius:50%;flex:none}.nst-status[data-state=active] .nst-state:before{background:#159879}.nst-status[data-state=waiting] .nst-state:before{background:#d99a25}.nst-status[data-state=error] .nst-state:before{background:#c84444}.nst-status-meta{display:flex;gap:8px 16px;flex-wrap:wrap;color:var(--nst-muted);font-size:12px}.nst-metrics{display:flex;flex-wrap:wrap;gap:14px 28px;margin-top:14px}.nst-metric{display:flex;align-items:baseline;gap:7px;flex-wrap:wrap}.nst-metric-label,.nst-metric small{font-size:12px;color:var(--nst-muted)}.nst-metric-value{font-size:17px;font-weight:600;font-variant-numeric:tabular-nums}.nst-metric-unit{font-size:12px;font-weight:400;margin-left:3px;color:var(--nst-muted)}.nst-status-note{display:flex;gap:5px 16px;flex-wrap:wrap;font-size:12px;color:var(--nst-muted);margin-top:10px}.nst-status-note p{margin:0}.nst-runtime-controls{display:flex;align-items:center;justify-content:space-between;gap:12px 20px;padding:12px 20px;border-top:1px solid var(--nst-border)}.nst-runtime-controls>.nst-hint{margin:0;flex:1}.nst-toolbar-actions{display:flex;gap:8px;flex-wrap:wrap;flex:none}.nst-toolbar-actions .cbi-button{min-height:38px}.nst-message{white-space:pre-wrap;overflow-wrap:anywhere;line-height:1.6;font-size:13px;margin-bottom:16px;padding:10px 14px;border-radius:7px;background:var(--nst-soft)}.nst-message:empty{display:none}.nst-error{color:#b42318}.nst-ok{color:#067647}
.nst-device-summary{display:flex;align-items:center;flex-wrap:wrap;gap:7px}.nst-device-summary .nst-hint{margin:0}.nst-device-tag{background:var(--nst-soft);border-radius:5px;padding:5px 10px;font-size:12px;overflow-wrap:anywhere;max-width:100%}#nst-device-picker{margin-top:16px;padding-top:16px;border-top:1px solid var(--nst-border)}.nst-device-toolbar{display:flex;align-items:center;gap:10px;margin-bottom:12px}.nst-device-search{flex:1;min-width:0}.nst-device-toolbar .cbi-button{white-space:nowrap;flex:none}.nst-device-list{display:grid;grid-template-columns:repeat(2,minmax(0,1fr));gap:7px;max-height:350px;overflow:auto;padding:2px 6px 2px 2px;scrollbar-width:thin;scrollbar-color:#bdc5d5 transparent}.nst-device-row{display:flex!important;align-items:center;gap:10px;padding:10px 12px;margin:0!important;border:1px solid transparent;border-radius:7px;background:var(--nst-soft);min-height:60px;cursor:pointer;min-width:0}.nst-device-row:hover{border-color:#616be755}.nst-device-row[data-selected=true]{border-color:#616be777;background:#616be709}.nst-device-row input{flex:none;width:17px;height:17px;margin:0}.nst-device-info{display:flex;align-items:center;justify-content:space-between;gap:10px;min-width:0;flex:1}.nst-device-name{min-width:0;flex:1}.nst-device-name strong{display:block;font-size:12px;font-weight:600;overflow:hidden;text-overflow:ellipsis;white-space:nowrap}.nst-device-name small{display:block;font-size:11px;color:var(--nst-muted);margin-top:2px;overflow-wrap:anywhere}.nst-presence{font-size:11px;color:var(--nst-muted);white-space:nowrap}.nst-presence[data-presence=reachable]{color:#07866d}.nst-device-row:has(input:disabled){opacity:.65}.nst-device-empty{grid-column:1/-1;padding:16px!important;margin:0!important}.nst-device-footer{display:flex;justify-content:space-between;gap:10px;flex-wrap:wrap;font-size:12px;color:var(--nst-muted);margin-top:12px}
.nst-table-heading,.nst-slot-summary{display:grid;grid-template-columns:minmax(100px,1fr) minmax(190px,1.5fr) minmax(70px,.65fr) minmax(70px,.65fr) 160px;align-items:center;gap:12px;padding:10px 12px}.nst-table-heading{font-size:12px;color:var(--nst-muted);border-radius:5px;background:var(--nst-soft)}.nst-table-heading>span:last-child{text-align:right}.nst-weekly-row{border-bottom:1px solid var(--nst-border)}.nst-slot-summary{min-height:58px;font-size:13px}.nst-slot-summary>span{min-width:0;overflow-wrap:anywhere}.nst-summary-time{font-variant-numeric:tabular-nums}.nst-row-actions{display:flex;justify-content:flex-end;gap:6px}.nst-wrap .nst-row-link{border-color:transparent!important;background:transparent!important;color:var(--nst-accent);padding:5px 7px;min-height:32px}.nst-wrap .nst-remove-slot{color:var(--nst-muted);font-size:12px}.nst-slot-editor{display:grid;grid-template-columns:repeat(4,minmax(0,1fr));gap:12px 16px;padding:16px;background:var(--nst-soft);border-radius:7px;margin:0 0 12px}.nst-weekdays{grid-column:1/-1}.nst-days{display:flex;gap:10px;flex-wrap:wrap}.nst-day{display:flex!important;align-items:center;gap:5px;font-size:12px!important;margin:0!important}.nst-day-presets{display:flex;flex-wrap:wrap;gap:7px;margin:0 0 10px}.nst-day-presets .cbi-button[aria-pressed=true]{border-color:var(--nst-accent)!important;color:var(--nst-accent);background:#616be70c}.nst-slot-editor>.nst-hint{margin:0}.nst-calendar-footer{display:flex;justify-content:space-between;align-items:center;gap:12px;margin-top:14px}.nst-calendar-footer>.nst-hint{margin:0}
.nst-folds{display:grid;grid-template-columns:repeat(2,minmax(0,1fr));gap:16px;align-items:start}.nst-fold{padding:0;min-width:0}.nst-fold>summary{padding:14px 18px;cursor:pointer;font-size:13px;font-weight:500;list-style-position:inside}.nst-fold[open]{grid-column:1/-1}.nst-fold[open]>summary{border-bottom:1px solid var(--nst-border)}.nst-fold>p,.nst-fold>.nst-hint,.nst-fold>.nst-actions,.nst-fold>textarea,.nst-fold>.nst-card,.nst-fold>.nst-fold{margin:16px 18px}.nst-fold>textarea{width:calc(100% - 36px)}.nst-fold .nst-card{padding:14px}.nst-fold .nst-card h3{margin-bottom:14px}.nst-template-grid{display:grid;grid-template-columns:repeat(3,minmax(0,1fr));gap:14px;margin:16px 18px}.nst-template-grid .nst-grid{grid-template-columns:1fr}.nst-targets{font:12px/1.7 ui-monospace,Consolas,monospace;resize:vertical}.nst-stats{display:flex;gap:14px;flex-wrap:wrap}
.nst-savebar{position:sticky;bottom:12px;z-index:20;display:flex;align-items:center;justify-content:space-between;gap:16px;background:var(--nst-surface);border:1px solid var(--nst-border);border-radius:9px;padding:13px 18px;margin-top:16px;box-shadow:0 4px 20px #15254012}.nst-savebar>div{min-width:0}.nst-savebar strong{font-size:13px;font-weight:600}.nst-plan-note{font-size:12px;color:var(--nst-muted);margin:4px 0 0!important}.nst-savebar .cbi-button{flex:none;min-height:40px;padding:9px 20px}.nst-footnote{font-size:11px;color:var(--nst-muted);margin:14px 0 0!important}
@media(max-width:900px){.nst-table-heading,.nst-slot-summary{grid-template-columns:minmax(80px,1fr) minmax(170px,1.5fr) 55px 55px 145px;gap:8px;padding-left:4px;padding-right:4px}.nst-device-info{align-items:start;flex-direction:column;gap:3px}.nst-slot-editor{grid-template-columns:repeat(2,minmax(0,1fr))}.nst-runtime-controls{flex-wrap:wrap}.nst-runtime-controls>.nst-hint{min-width:200px}}
@container(max-width:900px){.nst-table-heading,.nst-slot-summary{grid-template-columns:minmax(80px,1fr) minmax(170px,1.5fr) 55px 55px 145px;gap:8px;padding-left:4px;padding-right:4px}.nst-device-info{align-items:start;flex-direction:column;gap:3px}.nst-slot-editor{grid-template-columns:repeat(2,minmax(0,1fr))}.nst-runtime-controls{flex-wrap:wrap}.nst-runtime-controls>.nst-hint{min-width:200px}}
@media(max-width:700px){.nst-table-heading{display:none}.nst-slot-summary{grid-template-columns:repeat(2,minmax(0,1fr));gap:8px;padding:14px 2px}.nst-summary-days,.nst-summary-time,.nst-row-actions{grid-column:1/-1}.nst-summary-days{font-weight:600}.nst-summary-level:before{content:'强度：';color:var(--nst-muted)}.nst-summary-style:before{content:'方式：';color:var(--nst-muted)}.nst-row-actions{margin-top:2px}.nst-device-list{grid-template-columns:1fr;max-height:320px}.nst-device-info{flex-direction:row;align-items:center}.nst-template-grid{grid-template-columns:1fr}.nst-template-grid .nst-grid{grid-template-columns:repeat(2,minmax(0,1fr))}.nst-folds{grid-template-columns:1fr}.nst-calendar-footer{align-items:start;flex-direction:column;gap:8px}.nst-runtime-controls{align-items:start;flex-direction:column}.nst-runtime-controls>.nst-hint{min-width:0}.nst-toolbar-actions{width:100%}.nst-toolbar-actions .cbi-button{flex:1}.nst-metrics{gap:8px 20px}.nst-status-meta{font-size:11px}}
@container(max-width:700px){.nst-table-heading{display:none}.nst-slot-summary{grid-template-columns:repeat(2,minmax(0,1fr));gap:8px;padding:14px 2px}.nst-summary-days,.nst-summary-time,.nst-row-actions{grid-column:1/-1}.nst-summary-days{font-weight:600}.nst-summary-level:before{content:'强度：';color:var(--nst-muted)}.nst-summary-style:before{content:'方式：';color:var(--nst-muted)}.nst-row-actions{margin-top:2px}.nst-device-list{grid-template-columns:1fr;max-height:320px}.nst-device-info{flex-direction:row;align-items:center}.nst-template-grid{grid-template-columns:1fr}.nst-template-grid .nst-grid{grid-template-columns:repeat(2,minmax(0,1fr))}.nst-folds{grid-template-columns:1fr}.nst-calendar-footer{align-items:start;flex-direction:column;gap:8px}.nst-runtime-controls{align-items:start;flex-direction:column}.nst-runtime-controls>.nst-hint{min-width:0}.nst-toolbar-actions{width:100%}.nst-toolbar-actions .cbi-button{flex:1}.nst-metrics{gap:8px 20px}.nst-status-meta{font-size:11px}}
@media(max-width:480px){.nst-heading h2{font-size:20px!important}.nst-version{display:none}.nst-card{padding:15px}.nst-status{padding:15px}.nst-runtime-controls{padding:12px 15px}.nst-card-heading{gap:8px}.nst-device-heading{gap:5px}.nst-device-heading .nst-count{font-size:11px;padding:2px 5px}.nst-device-toolbar{align-items:stretch;flex-direction:column;gap:8px}.nst-presence{display:none}.nst-slot-editor{padding:12px;gap:12px}.nst-grid{gap:12px}.nst-template-grid .nst-grid{grid-template-columns:1fr}.nst-savebar{padding:12px;gap:10px;bottom:8px}.nst-savebar .cbi-button{padding:10px 12px}.nst-slot-editor .nst-input{font-size:16px}.nst-fold>p,.nst-fold>.nst-hint,.nst-fold>.nst-actions,.nst-fold>.nst-card,.nst-fold>.nst-fold{margin:12px}.nst-template-grid{margin:12px}.nst-days{gap:10px 8px}}
@container(max-width:480px){.nst-heading h2{font-size:20px!important}.nst-version{display:none}.nst-card{padding:15px}.nst-status{padding:15px}.nst-runtime-controls{padding:12px 15px}.nst-card-heading{gap:8px}.nst-device-heading{gap:5px}.nst-device-heading .nst-count{font-size:11px;padding:2px 5px}.nst-device-toolbar{align-items:stretch;flex-direction:column;gap:8px}.nst-presence{display:none}.nst-slot-editor{padding:12px;gap:12px}.nst-grid{gap:12px}.nst-template-grid .nst-grid{grid-template-columns:1fr}.nst-savebar{padding:12px;gap:10px;bottom:8px}.nst-savebar .cbi-button{padding:10px 12px}.nst-slot-editor .nst-input{font-size:16px}.nst-fold>p,.nst-fold>.nst-hint,.nst-fold>.nst-actions,.nst-fold>.nst-card,.nst-fold>.nst-fold{margin:12px}.nst-template-grid{margin:12px}.nst-days{gap:10px 8px}}
`;
        var root = E('div', { class: 'nst-wrap' }, [E('style', {}, css),
            E('div', { class: 'nst-heading' }, [E('div', {}, [E('h2', {}, '好爸爸坏爸爸'), E('p', {}, '先保存设置，再启用计划。保存与运行分别控制。')]), E('span', { class: 'nst-version' }, 'v' + data.version)]),
            E('section', { class: 'nst-runtime', 'aria-label': '运行状态与控制' }, [this.statusBox,
                E('div', { class: 'nst-runtime-controls' }, [this.runNotice, E('div', { class: 'nst-toolbar-actions' }, [this.runButton, button('暂停计划并恢复', 'stop', 'nst-stop')])])]), this.message,
            editable ? '' : E('p', { class: 'nst-error' }, '当前账号只有查看权限。'),
            E('section', { class: 'nst-card nst-device-card' }, [E('div', { class: 'nst-card-heading' }, [E('div', { class: 'nst-device-heading' }, [E('h3', {}, '目标设备'), this.deviceCount]), this.chooseDevices]), this.deviceSummary, this.devicePanel]),
            this.weeklyCard,
            E('div', { class: 'nst-folds' }, [this.settingsPanel, this.logPanel]),
            E('div', { class: 'nst-savebar' }, [E('div', {}, [this.saveTitle, this.planSaveNotice]), this.saveButton]),
            E('p', { class: 'nst-footnote' }, ['按路由器星期和时间运行 · 状态每 5 秒刷新 · ', this.recoveryHint])
        ]);
        this.updateDevices(data.devices || []); this.updateStatus(data);
        this.savedDrafts = { plan: this.draftStamp('plan'), presets: this.draftStamp('presets'), logs: this.draftStamp('logs') };
        this.updateMode();
        ['input', 'change'].forEach(function(event) { root.addEventListener(event, function() { self.updateMode(); }); });
        poll.add(function() { if (self.uninstalled) return Promise.resolve(); return status().then(function(d) { self.updateStatus(d); if (self.logPanel.open) return self.refreshLogs(); }).catch(function(err) { self.message.className = 'nst-message nst-error'; self.message.textContent = '读取状态失败：' + err.message; }); }, 5);
        return root;
    },
    addWeeklyRow: function(encoded) {
        var self = this, parts = String(encoded).split('|'), editable = L.hasViewPermission(), row = { days: [] };
        function field(label, node) { return E('div', { 'class': 'nst-field' }, [E('label', {}, label), node]); }
        function select(options, value, label) {
            return E('select', { 'class': 'nst-input', 'aria-label': label, 'disabled': editable ? null : true }, options.map(function(item) {
                return E('option', { 'value': item[0], 'selected': item[0] === value ? true : null }, item[1]);
            }));
        }
        var dayBox = E('div', { 'class': 'nst-days' }, ['一', '二', '三', '四', '五', '六', '日'].map(function(day, index) {
            var check = E('input', { 'type': 'checkbox', 'aria-label': '周' + day, 'checked': parts[0].indexOf(String(index + 1)) >= 0 ? true : null, 'disabled': editable ? null : true });
            row.days.push(check); return E('label', { 'class': 'nst-day' }, [check, E('span', {}, '周' + day)]);
        }));
        row.start = E('input', { 'class': 'nst-input', 'type': 'time', 'aria-label': '开始时间', 'value': parts[1] || '', 'disabled': editable ? null : true });
        row.end = E('input', { 'class': 'nst-input', 'type': 'time', 'aria-label': '结束时间', 'value': parts[2] || '', 'disabled': editable ? null : true });
        row.level = select([['mild', '轻微'], ['medium', '明显'], ['severe', '较强']], parts[3], '强度');
        row.style = select([['continuous', '持续'], ['intermittent', '间歇']], parts[4], '运行方式');
        var remove = E('button', { type: 'button', 'class': 'cbi-button nst-row-link nst-remove-slot', 'disabled': editable ? null : true, 'click': function() {
            self.buttons = self.buttons.filter(function(button) { return !row.node.contains(button); });
            self.weeklyRows.splice(self.weeklyRows.indexOf(row), 1); row.node.remove(); self.updateMode(); self.addSlotButton.focus();
        } }, '删除时间段');
        var editorId = 'nst-slot-editor-' + (++this.rowSequence);
        row.edit = E('button', { type: 'button', class: 'cbi-button nst-row-link', disabled: editable ? null : true, 'aria-expanded': 'false', 'aria-controls': editorId, click: function() { self.setRowOpen(row, row.editor.hidden); } }, '编辑');
        row.summaryDays = E('span', { class: 'nst-summary-days' });
        row.summaryTime = E('span', { class: 'nst-summary-time' });
        row.summaryLevel = E('span', { class: 'nst-summary-level' });
        row.summaryStyle = E('span', { class: 'nst-summary-style' });
        row.presets = [];
        var presets = E('div', { class: 'nst-day-presets', 'aria-label': '重复日期快捷选择' }, [['每天', '1234567'], ['工作日', '12345'], ['周末', '67'], ['自选', '']].map(function(item) {
            var node = E('button', { type: 'button', class: 'cbi-button', disabled: editable ? null : true, 'aria-pressed': 'false', click: function() {
                if (item[1]) row.days.forEach(function(day, i) { day.checked = item[1].indexOf(String(i + 1)) >= 0; });
                self.updateMode(); if (!item[1]) row.days[0].focus();
            } }, item[0]);
            row.presets.push({ node: node, days: item[1] }); self.buttons.push(node); return node;
        }));
        row.editor = E('div', { id: editorId, class: 'nst-slot-editor', hidden: true }, [
            E('div', { class: 'nst-field nst-weekdays' }, [E('label', {}, '重复星期'), presets, dayBox]),
            field('开始时间', row.start), field('结束时间', row.end), field('强度', row.level), field('运行方式', row.style),
            E('p', { class: 'nst-hint nst-wide' }, '持续：整段使用所选强度；间歇：在正常与所选强度之间交替。跨午夜归开始那天，空档保持正常。')
        ]);
        this.buttons.push(remove, row.edit);
        row.node = E('div', { class: 'nst-weekly-row', role: 'group' }, [E('div', { class: 'nst-slot-summary' }, [row.summaryDays, row.summaryTime, row.summaryLevel, row.summaryStyle,
            E('div', { class: 'nst-row-actions' }, [row.edit, remove])]), row.editor]);
        this.weeklyRows.push(row); this.weeklyBox.append(row.node);
        return row;
    },
    setRowOpen: function(row, open) {
        row.editor.hidden = !open;
        row.edit.setAttribute('aria-expanded', String(open));
        row.edit.textContent = open ? '收起' : '编辑';
    },
    weekdayLabel: function(days) {
        if (days === '1234567') return '每天';
        if (days === '12345') return '工作日';
        if (days === '67') return '周末';
        return days ? '周' + days.split('').map(function(day) { return '一二三四五六日'[+day - 1]; }).join('、') : '请选择星期';
    },
    slotValues: function() {
        return this.weeklyRows.map(function(row) { return [row.days.map(function(day, i) { return day.checked ? i + 1 : ''; }).join(''), row.start.value, row.end.value, row.level.value, row.style.value].join('|'); });
    },
    validateSlots: function() {
        var self = this, slots = this.slotValues(), ranges = [];
        function fail(index, message, node) { var error = new Error('第 ' + (index + 1) + ' 个时间段：' + message); error.weeklyNode = node || self.weeklyRows[index].start; throw error; }
        if (slots.length > 32) throw new Error('最多设置 32 个每周时间段。');
        if (this.fields.plan_type.value === 'weekly' && !slots.length) { var error = new Error('请至少添加一个每周时间段。'); error.weeklyNode = this.weeklyCard.querySelector('#nst-add-slot'); throw error; }
        slots.forEach(function(slot, index) {
            var p = slot.split('|'), row = self.weeklyRows[index];
            if (!p[0]) fail(index, '请至少选择一个星期。', row.days[0]);
            if (!/^([01]\d|2[0-3]):[0-5]\d$/.test(p[1]) || !/^([01]\d|2[0-3]):[0-5]\d$/.test(p[2]) || p[1] === p[2]) fail(index, '请填写不同的有效起止时间。');
            var start = +p[1].slice(0, 2) * 60 + +p[1].slice(3), end = +p[2].slice(0, 2) * 60 + +p[2].slice(3);
            function add(a, b) {
                var clash = ranges.find(function(range) { return a < range.end && b > range.start; });
                if (clash) fail(index, '与第 ' + (clash.index + 1) + ' 个时间段重叠，请调整（包括跨午夜）。');
                ranges.push({ start: a, end: b, index: index });
            }
            p[0].split('').forEach(function(day) {
                var a = (+day - 1) * 1440 + start, b = (+day - 1) * 1440 + end + (end < start ? 1440 : 0);
                if (b > 10080) { add(a, 10080); add(0, b - 10080); } else add(a, b);
            });
        });
        return slots;
    },
    draftStamp: function(group) {
        var fields = group === 'presets' ? this.presetFields : group === 'logs' ? this.logFields : this.fields;
        var values = Object.keys(fields).filter(function(key) { return key !== 'autostart'; }).sort().map(function(key) {
            var field = fields[key];
            return [key, field.type === 'checkbox' ? (field.checked ? '1' : '0') : field.value.trim()];
        });
        if (group === 'plan') { values.push(['targets', Array.from(this.selectedTargets).sort()]); values.push(['weekly_slots', this.slotValues()]); }
        return JSON.stringify(values);
    },
    updateSaveNotices: function() {
        if (!this.savedDrafts) return;
        var dirty = {}, self = this;
        ['plan', 'presets', 'logs'].forEach(function(group) { dirty[group] = self.draftStamp(group) !== self.savedDrafts[group]; });
        var extras = [];
        if (dirty.presets) extras.push('模板');
        if (dirty.logs) extras.push('日志设置');
        this.unsaved = dirty.plan || extras.length > 0 || this.needsMigration;
        this.saveTitle.textContent = this.unsaved ? '有未保存的修改' : '全部设置已保存';
        this.planSaveNotice.textContent = this.unsaved ? '有未保存的修改，点击“保存设置”。保存不会启动或重启计划。' : '全部设置已保存。运行状态由上方的启用、更新和暂停按钮控制。';
        this.planSaveNotice.setAttribute('data-unsaved', String(this.unsaved));
        this.templateSaveNotice.textContent = dirty.presets ? '模板有未保存的修改，点击底部“保存设置”。' : '模板暂无未保存修改。';
        this.templateSaveNotice.setAttribute('data-unsaved', String(dirty.presets));
        this.logSaveNotice.textContent = dirty.logs ? '日志设置有未保存的修改，点击底部“保存设置”。' : '日志设置暂无未保存修改。';
        this.logSaveNotice.setAttribute('data-unsaved', String(dirty.logs));
        var running = !!this.data.running, pending = !!this.data.pending_changes;
        this.runButton.textContent = running ? (pending ? '更新运行计划' : '计划已启用') : '启用计划';
        this.runButton.disabled = this.busy || !L.hasViewPermission() || this.unsaved || (running && !pending);
        this.runNotice.textContent = !running && this.data.residual_rules ? '检测到残留测试规则，点击“暂停计划并恢复”核验并清理；不能仅凭暂停状态判断网络已恢复。' : this.unsaved ? '先保存修改，再启用或更新运行计划；当前运行不受编辑影响。' : running && pending ?
            '新方案已保存；当前仍使用旧方案，点击“更新运行计划”后切换。' : running ?
            '已启用，按时间表执行；暂停后重启路由器也保持暂停。' : '已暂停。点击“启用计划”后按已保存的时间表执行。';
    },
    updateMode: function() {
        var self = this, levels = { mild: '轻微', medium: '明显', severe: '较强' };
        this.weeklyRows.forEach(function(row, i) {
            var days = row.days.map(function(day, index) { return day.checked ? index + 1 : ''; }).join('');
            row.node.setAttribute('aria-label', '时间段 ' + (i + 1));
            row.summaryDays.textContent = self.weekdayLabel(days);
            row.summaryTime.textContent = row.start.value + '—' + row.end.value + (row.end.value < row.start.value ? '（次日）' : '');
            row.summaryLevel.textContent = levels[row.level.value] || '请选择强度';
            row.summaryStyle.textContent = row.style.value === 'intermittent' ? '间歇' : '持续';
            row.presets.forEach(function(preset) { preset.node.setAttribute('aria-pressed', String(preset.days ? preset.days === days : ['1234567', '12345', '67'].indexOf(days) < 0)); });
        });
        this.slotCount.textContent = '每周循环 · ' + this.weeklyRows.length + ' 个时段';
        this.updateSaveNotices();
    },
    updateDeviceSummary: function() {
        var self = this;
        this.deviceCount.textContent = '已选择 ' + this.selectedTargets.size + ' 台';
        var tags = Array.from(this.selectedTargets).map(function(address) {
            var device = (self.knownDevices || {})[address], label = device && device.name && device.name !== '*' ? device.name : device && device.ip || address;
            return E('span', { class: 'nst-device-tag', title: [device && device.name, device && device.ip, address].filter(Boolean).join(' · ') }, label);
        });
        this.deviceSummary.replaceChildren.apply(this.deviceSummary, tags.length ? tags : [E('span', { class: 'nst-hint' }, '尚未选择设备，点击“选择设备”添加。')]);
    },
    updateDevices: function(devices) {
        var self = this, byMac = {}, rows = [], editable = L.hasViewPermission();
        (devices || []).forEach(function(device) {
            var address = String(device.mac || '').toLowerCase();
            if (!mac(address)) return;
            var current = byMac[address];
            if (!current) { current = byMac[address] = Object.assign({}, device, { mac: address }); rows.push(current); }
            else if ((!current.name || current.name === '*') && device.name && device.name !== '*') current.name = device.name;
        });
        // Migrate previously saved IPv4 selections when discovery identifies the MAC.
        rows.forEach(function(device) {
            String(device.addresses || device.ip || '').split(/\s+/).forEach(function(ip) {
                if (self.selectedTargets.has(ip)) { self.selectedTargets.delete(ip); self.selectedTargets.add(device.mac); }
            });
        });
        this.knownDevices = byMac;
        this.updateDeviceSummary();
        if (!this.manualInterface && this.selectedTargets.size) {
            var selectedDevices = Array.from(this.selectedTargets).map(function(address) { return byMac[address]; });
            var network = selectedDevices[0] && selectedDevices[0].interface;
            if (network && selectedDevices.every(function(device) { return device && device.interface === network; }) &&
                Array.from(this.fields.interface.options).some(function(option) { return option.value === network; })) this.fields.interface.value = network;
        }
        this.selectedTargets.forEach(function(address) {
            if (!byMac[address]) rows.push({ mac: address, name: '此前选择的设备', ip: ipv4(address) ? address : '', presence: 'missing' });
        });
        rows.sort(function(a, b) { return (a.name || '').localeCompare(b.name || '') || a.mac.localeCompare(b.mac); });
        var signature = JSON.stringify([rows, Array.from(this.selectedTargets).sort(), this.fields.interface.value, editable]);
        if (signature === this.deviceSignature) return;
        this.deviceSignature = signature;
        this.deviceCount.textContent = '已选择 ' + this.selectedTargets.size + ' 台';
        var labels = { reachable: '最近有连接', lease: '路由器已记录', discovered: '已识别', missing: '暂未发现' };
        var content = rows.map(function(device) {
            var selected = self.selectedTargets.has(device.mac);
            var checkbox = E('input', { 'type': 'checkbox', 'class': 'nst-device-select', 'value': device.mac,
                'checked': selected ? true : null, 'disabled': editable ? null : true });
            checkbox.addEventListener('change', function() {
                if (checkbox.checked && self.selectedTargets.size >= 32) {
                    checkbox.checked = false; self.message.className = 'nst-message nst-error'; self.message.textContent = '最多选择 32 台设备。'; return;
                }
                if (checkbox.checked && device.interface) {
                    var conflict = Array.from(self.selectedTargets).some(function(address) {
                        var chosen = byMac[address]; return chosen && chosen.interface && chosen.interface !== device.interface;
                    });
                    if (conflict || (self.manualInterface && self.fields.interface.value !== device.interface)) {
                        checkbox.checked = false; self.message.className = 'nst-message nst-error';
                        self.message.textContent = '这些设备不在同一个网络，请分开测试。'; return;
                    }
                    if (!self.manualInterface && Array.from(self.fields.interface.options).some(function(option) { return option.value === device.interface; })) self.fields.interface.value = device.interface;
                }
                if (checkbox.checked) self.selectedTargets.add(device.mac); else self.selectedTargets.delete(device.mac);
                self.updateDeviceSummary();
                checkbox.closest('.nst-device-row').setAttribute('data-selected', String(checkbox.checked));
            });
            var named = device.name && device.name !== '*';
            var name = named ? device.name : (device.ip || device.mac);
            var details = named ? (device.ip || device.mac) : device.mac;
            var presence = labels[device.presence] || '已发现';
            return E('label', { 'class': 'nst-device-row', 'data-selected': String(selected),
                'data-search': [name, device.ip, device.mac, device.addresses || ''].join(' ').toLowerCase() }, [checkbox,
                E('span', { 'class': 'nst-device-info' }, [E('span', { 'class': 'nst-device-name' }, [E('strong', {}, [name]), E('small', {}, [details])]),
                    E('span', { 'class': 'nst-presence', 'data-presence': device.presence }, presence)])]);
        });
        if (!content.length) content.push(E('p', { 'class': 'nst-hint nst-device-empty' }, '暂未发现设备。请让目标设备连接路由器并访问网络，再点击“刷新设备列表”。'));
        var scroll = this.deviceBox.scrollTop;
        this.deviceBox.replaceChildren.apply(this.deviceBox, content);
        this.deviceBox.append(E('p', { 'class': 'nst-hint nst-device-empty nst-search-empty', 'hidden': true }, '没有找到匹配的设备。'));
        this.filterDevices();
        this.deviceBox.scrollTop = scroll;
    },
    filterDevices: function() {
        var query = this.deviceSearch.value.trim().toLowerCase(), visible = 0;
        var rows = this.deviceBox.querySelectorAll('.nst-device-row');
        rows.forEach(function(row) {
            var show = !query || row.getAttribute('data-search').indexOf(query) >= 0;
            // The theme and our row style use display:flex!important; hidden alone
            // can be overridden, so use an explicit important display value.
            if (show) { row.style.removeProperty('display'); visible++; }
            else row.style.setProperty('display', 'none', 'important');
        });
        var empty = this.deviceBox.querySelector('.nst-search-empty');
        if (empty) empty.hidden = !query || visible > 0 || rows.length === 0;
        this.deviceTotal.textContent = query ? '找到 ' + visible + ' / ' + rows.length + ' 台设备' : '自动发现 ' + rows.length + ' 台设备';
    },
    refreshDevices: function(button) {
        var self = this;
        if (this.uninstalled) return Promise.resolve();
        button.disabled = true;
        return status().then(function(data) { self.updateStatus(data); })
            .catch(function(err) { self.message.className = 'nst-message nst-error'; self.message.textContent = '刷新设备失败：' + err.message; })
            .finally(function() { button.disabled = false; });
    },
    refreshLogs: function() {
        var self = this;
        return fs.exec(LOGS, []).then(function(r) {
            if (r.code !== 0) throw new Error(r.stderr || '读取日志失败');
            self.logBox.value = r.stdout.trim() || '暂无运行日志。';
            self.logBox.scrollTop = self.logBox.scrollHeight;
        }).catch(function(err) { self.logBox.value = '读取日志失败：' + err.message; });
    },
    copyLogs: function() {
        var self = this, contents = '设备实时记录\n' + this.liveBox.value + '\n\n历史摘要与事件\n' + this.logBox.value;
        function fallback() {
            var temporary = E('textarea', { 'style': 'position:fixed;left:-10000px;top:0', 'readonly': true });
            temporary.value = contents; document.body.append(temporary);
            try {
                temporary.focus(); temporary.select();
                if (!document.execCommand('copy')) throw new Error('请选中日志文本后按 Ctrl+C 复制。');
            } finally { temporary.remove(); }
        }
        var task = navigator.clipboard && navigator.clipboard.writeText ?
            navigator.clipboard.writeText(contents).catch(fallback) : Promise.resolve().then(fallback);
        return task.then(function() { self.message.className = 'nst-message nst-ok'; self.message.textContent = '日志已复制。'; })
            .catch(function(err) { self.message.className = 'nst-message nst-error'; self.message.textContent = err.message; });
    },
    updateStatus: function(d) {
        this.data = d;
        this.updateMode();
        this.updateDevices(d.devices || []);
        this.updateSaveNotices();
        if (d.running) this.startRequested = 0;
        var session = d.session || {}, settings = d.settings || {};
        var mode = session.mode || settings.mode || defaults.mode;
        var modeLabels = { random: '轻微随机', mild: '轻微', medium: '明显', severe: '较强', custom: '自己调整', burst: '间歇' };
        var burstLabel = modeLabels[session.burst_level || d.level] || '轻微';
        var starting = this.startRequested && !d.running && !d.error && Date.now() - this.startRequested < 15000;
        var title = !d.running && d.residual_rules ? '残留测试规则 · 请恢复网络' : d.error && !d.running ? '计划异常 · 请查看日志' : starting ? '正在启用计划……' : !d.running ?
            (settings.autostart === '1' ? '计划未运行 · 请点击启用计划' : '计划已暂停 · 网络保持正常') :
            d.phase === 'waiting' ? '计划已启用 · 等待执行' : d.phase === 'normal' ? '正常间隔 · 网络保持正常' :
                '正在执行 · ' + (mode === 'burst' ? burstLabel + ' · 间歇' : (modeLabels[mode] || '测试') + ' · 持续');
        this.statusBox.setAttribute('data-state', !d.running && (d.error || d.residual_rules) ? 'error' : d.phase === 'waiting' ? 'waiting' : d.running ? 'active' : 'stopped');
        var meta = [];
        if (d.running) {
            var clockLabel = (session.plan_type === 'weekly' ? '每周分时段计划' : '每天') + ' ' + (session.start_time || settings.start_time || defaults.start_time) + '—' + (session.end_time || settings.end_time || defaults.end_time);
            if (session.plan_type === 'weekly' && d.phase === 'waiting') clockLabel = '每周分时段计划 · 当前无匹配时段';
            if (session.plan_type === 'weekly' && session.slot_days && d.phase !== 'waiting') clockLabel = '周' + session.slot_days.split('').map(function(n) { return ['一', '二', '三', '四', '五', '六', '日'][+n - 1]; }).join('、') + ' ' + session.start_time + '—' + session.end_time;
            meta.push(E('span', {}, clockLabel));
        }
        if (d.router_time) {
            var stamp = d.router_time, weekday = new Date(+stamp.slice(0, 4), +stamp.slice(5, 7) - 1, +stamp.slice(8, 10)).getDay();
            meta.push(E('span', {}, '路由器 ' + stamp.slice(0, 10) + ' 周' + ['日', '一', '二', '三', '四', '五', '六'][weekday] + ' ' + stamp.slice(-8)));
        }
        var nextSlot = d.next_slot || {};
        if (d.running && d.phase === 'waiting' && nextSlot.start) meta.push(E('span', { class: 'nst-next-slot' },
            '下次执行：周' + ['一', '二', '三', '四', '五', '六', '日'][+nextSlot.weekday - 1] + ' ' + nextSlot.start + ' · ' + (modeLabels[nextSlot.level] || '') + ' / ' + (nextSlot.style === 'intermittent' ? '间歇' : '持续')));
        if (d.applied && d.change_remaining > 0) {
            var nextAction = mode === 'burst' ? (d.phase === 'normal' ? '触发' : '恢复正常') : '切换';
            meta.push(E('span', {}, '约 ' + d.change_remaining + ' 秒后' + nextAction));
        }
        var children = [E('div', { 'class': 'nst-status-head' }, [E('strong', { 'class': 'nst-state' }, title), E('div', { 'class': 'nst-status-meta' }, meta)])];
        function metric(label, value, unit, detail, cls) {
            return E('div', { 'class': 'nst-metric ' + (cls || '') }, [E('span', { 'class': 'nst-metric-label' }, label),
                E('span', { 'class': 'nst-metric-value' }, [String(value), E('span', { 'class': 'nst-metric-unit' }, unit)]),
                detail ? E('small', {}, detail) : '']);
        }
        if (d.applied) children.push(E('div', { 'class': 'nst-metrics' }, [
            metric('附加延迟', d.applied ? d.delay : '—', '毫秒'), metric('附加抖动', d.applied ? d.jitter : '—', '毫秒'),
            metric('设定丢包率', d.applied ? d.loss : '—', '%'),
            metric('下载通过', d.applied ? d.down_packets || 0 : '—', '包', '丢弃 ' + (d.down_drops || 0) + ' 包', 'nst-download'),
            metric('上传通过', d.applied ? d.up_packets || 0 : '—', '包', '丢弃 ' + (d.up_drops || 0) + ' 包', 'nst-upload')
        ]));
        var notes = [], diagnostic = [];
        if (d.running && d.phase === 'waiting') notes.push(E('p', {}, '当前没有覆盖现在的时间段。计划已启用，到点自动执行；现在不增加网络波动。'));
        else if (d.running && ['mild', 'medium', 'severe', 'custom'].indexOf(mode) >= 0) notes.push(E('p', {}, '固定程度持续运行，每 ' + ((d.settings || {}).log_interval || '5') + ' 分钟记录历史摘要。'));
        if (d.applied) {
            var matched = (+d.down_packets || 0) + (+d.down_drops || 0) + (+d.up_packets || 0) + (+d.up_drops || 0);
            notes.push(E('p', { 'title': '统计为所选设备合计；包数增加表示有新流量经过。不会识别具体游戏。' }, matched > 0 ?
                '已检测到目标 UDP 流量 · 所选设备合计' : '尚未检测到目标 UDP 流量，请确认勾选的设备正在使用网络。'));
        }
        if (d.remaining > 0) notes.push(E('p', {}, '还有 ' + Math.ceil(d.remaining / 60) + ' 分钟自动停止'));
        if (notes.length) children.push(E('div', { 'class': 'nst-status-note' }, notes));
        var packetStats = E('div', { 'class': 'nst-stats' }, [E('span', {}, '下载：通过 ' + (d.down_packets || 0) + ' 包 / 丢弃 ' + (d.down_drops || 0) + ' 包'),
            E('span', {}, '上传：通过 ' + (d.up_packets || 0) + ' 包 / 丢弃 ' + (d.up_drops || 0) + ' 包')]);
        diagnostic.push(packetStats);
        if (d.error) children.push(E('div', { 'class': 'nst-error' }, [d.error]));
        this.statusBox.replaceChildren.apply(this.statusBox, children);
        this.statsBox.replaceChildren.apply(this.statsBox, diagnostic);
        if (this.logPanel.open) this.updateLiveLogs(d);
    },
    updateLiveLogs: function(d) {
        var self = this, stamp = d.router_time || '', session = d.session || {};
        this.liveUpdated.textContent = '实时设备记录 · 每 5 秒刷新 · 最近读取 ' + (stamp || '未知时间');
        if (this.liveClearId !== (d.log_cleared || '')) {
            this.liveLines = []; this.livePrevious = {}; this.liveClearId = d.log_cleared || '';
        }
        var state = !d.running ? '已停止' : !d.applied ? '等待下个时间段' : !d.traffic_available ? '逐设备计数暂不可读，请检查测试队列。' : '';
        if (state) {
            if (this.liveState !== state) this.liveLines.push(stamp + ' ' + state);
            this.liveState = state; this.livePrevious = {};
        } else {
            this.liveState = '';
            var previous = {};
            (d.traffic || []).forEach(function(row) {
                var target = String(row.target || '').toLowerCase(), device = (d.devices || []).find(function(device) {
                    return String(device.mac || '').toLowerCase() === target || String(device.addresses || device.ip || '').split(/\s+/).indexOf(target) >= 0;
                });
                var name = device && device.name && device.name !== '*' ? device.name : device && device.ip || target;
                var before = self.livePrevious[target], down = +row.down || 0, up = +row.up || 0;
                var same = before && before.id === session.id && down >= before.down && up >= before.up;
                var deltaDown = same ? down - before.down : down, deltaUp = same ? up - before.up : up;
                var level = { mild: '轻微模板', medium: '明显模板', severe: '较强模板' }[d.level];
                self.liveLines.push(stamp + ' [' + name + ' · ' + target + '] ' + (same ? '接收新增 ' : '首次读取：接收累计 ') + deltaDown +
                    ' 包，' + (same ? '发送新增 ' : '发送累计 ') + deltaUp + ' 包；' + (d.phase === 'normal' ? '正常间隔；' : level ? level + '；' : '') + '附加延迟 ' + d.delay + ' 毫秒，抖动 ' + d.jitter + ' 毫秒，设定丢包 ' + d.loss + '%');
                previous[target] = { id: session.id, down: down, up: up };
            });
            this.livePrevious = previous;
        }
        this.liveLines = this.liveLines.slice(-200);
        this.liveBox.value = this.liveLines.join('\n') || '当前方案尚无可读取的设备记录。';
        this.liveBox.scrollTop = this.liveBox.scrollHeight;
    },
    collect: function() {
        var self = this, result = { targets: Array.from(this.selectedTargets).sort() };
        [this.fields, this.presetFields, this.logFields].forEach(function(group) {
            Object.keys(group).forEach(function(key) {
                var field = group[key], value = field.type === 'checkbox' ? (field.checked ? '1' : '0') : field.value.trim();
                result[key] = value;
                if (field.type === 'number' && (!/^(0|[1-9]\d*)$/.test(value) || +value < +field.min || +value > +field.max)) {
                    var error = new Error(field.previousElementSibling.textContent + '：请填写 ' + field.min + '～' + field.max + ' 的整数。'); error.field = key; throw error;
                }
            });
        });
        result.plan_type = 'weekly'; result.schedule = '1'; result.duration = '0';
        result.weekly_slots = this.validateSlots();
        ['trigger_gap', 'trigger_hold'].forEach(function(key) {
            if (+result[key + '_min'] > +result[key + '_max']) { var error = new Error('最短时间不能大于最长时间。'); error.field = key + '_min'; throw error; }
        });
        if (!/^([01]\d|2[0-3]):[0-5]\d$/.test(result.log_clear_time)) { var error = new Error('请设置有效的日志清空时间。'); error.field = 'log_clear_time'; throw error; }
        if (result.targets.length > 32) throw new Error('最多选择 32 台设备。');
        result.targets.forEach(function(value) {
            if (!ipv4(value) && !mac(value)) throw new Error('设备地址无效：' + value);
            var device = self.knownDevices[value];
            if (device && device.interface && device.interface !== result.interface) throw new Error('所选设备不在同一个网络，请检查设备所在网络。');
        });
        return result;
    },
    act: function(action) {
        if (this.busy || !L.hasViewPermission()) return;
        if (['reset_preset_mild', 'reset_preset_medium', 'reset_preset_severe'].indexOf(action) >= 0) {
            var prefix = action.slice('reset_preset_'.length), self = this;
            ['delay', 'jitter', 'loss'].forEach(function(key) { self.presetFields[prefix + '_' + key].value = presetDefaults[prefix + '_' + key]; });
            this.message.className = 'nst-message nst-ok'; this.message.textContent = '已填入默认值。请点击底部“保存设置”。';
            this.updateSaveNotices();
            return;
        }
        if (action === 'uninstall') {
            var that = this;
            ui.showModal('卸载好爸爸坏爸爸', [E('p', {}, '停止测试并删除插件，保留设备设置和共享依赖。'),
                E('div', { 'class': 'right' }, [E('button', { 'class': 'cbi-button', 'click': ui.hideModal }, '取消'), ' ',
                    E('button', { 'class': 'cbi-button cbi-button-negative', 'click': function() { ui.hideModal(); that.act('uninstall-confirmed'); } }, '确认卸载')])]);
            return;
        }
        var self = this, task;
        try {
            if (action === 'save') {
                var values = this.collect();
                var stamps = { plan: this.draftStamp('plan'), presets: this.draftStamp('presets'), logs: this.draftStamp('logs') };
                task = function() { return control('save', values).then(function(text) {
                    self.savedDrafts = stamps;
                    self.needsMigration = false;
                    return text;
                }); };
            } else if (action === 'start') {
                this.updateSaveNotices();
                if (this.unsaved) throw new Error('请先点击底部“保存设置”，再启用或更新计划。');
                if (!this.selectedTargets.size) throw new Error('请至少勾选一台目标设备并保存设置。');
                task = function() { return control('start'); };
            } else task = function() { return control(action === 'uninstall-confirmed' ? 'uninstall' : action); };
        } catch (err) {
            this.message.className = 'nst-message nst-error'; this.message.textContent = err.message;
            if (err.weeklyNode) {
                this.weeklyRows.forEach(function(row) { if (row.editor.contains(err.weeklyNode)) self.setRowOpen(row, true); });
                this.fields.plan_type.value = 'weekly'; this.updateMode(); err.weeklyNode.focus(); err.weeklyNode.scrollIntoView({ block: 'center' });
            } else if (err.field && this.presetFields[err.field]) {
                this.settingsPanel.open = true; this.templatePanel.open = true; this.presetFields[err.field].focus();
            } else if (err.field && this.logFields[err.field]) {
                this.logPanel.open = true; this.logFields[err.field].focus();
            } else if (err.field && this.fields[err.field]) {
                if (this.advancedPanel.contains(this.fields[err.field])) { this.settingsPanel.open = true; this.advancedPanel.open = true; }
                this.fields[err.field].focus();
                this.fields[err.field].scrollIntoView({ block: 'center' });
            }
            return;
        }
        this.busy = true;
        this.buttons.forEach(function(b) { b.disabled = true; });
        this.message.className = 'nst-message'; this.message.textContent = '正在处理，请稍候……';
        return task().then(function(text) {
            self.message.className = 'nst-message nst-ok'; self.message.textContent = text.trim();
            if (action === 'start') self.startRequested = Date.now();
            if (action === 'stop') {
                self.startRequested = 0;
            }
            if (action === 'uninstall-confirmed') { self.uninstalled = true; return; }
            return status().then(function(d) { self.updateStatus(d); return self.refreshLogs(); });
        }).catch(function(err) {
            self.message.className = 'nst-message nst-error'; self.message.textContent = err.message;
            return self.refreshLogs();
        }).finally(function() {
            self.busy = false; self.buttons.forEach(function(b) { b.disabled = !!self.uninstalled || !L.hasViewPermission(); });
            self.updateSaveNotices();
        });
    },
    handleSaveApply: null,
    handleSave: null,
    handleReset: null
});
