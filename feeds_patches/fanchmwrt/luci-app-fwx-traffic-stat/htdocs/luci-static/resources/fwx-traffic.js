(function () {
    'use strict';

    function size(n) {
        if (n == null) return '—';
        const units = ['B', 'KiB', 'MiB', 'GiB', 'TiB', 'PiB'];
        let i = 0;
        while (n >= 1024 && i < units.length - 1) { n /= 1024; i++; }
        return Number(n.toFixed(i ? 2 : 0)) + ' ' + units[i];
    }

    function share(n, total) {
        if (n == null || !total) return '—';
        const pct = n / total * 100;
        return pct > 0 && pct < 0.1 ? '<0.1%' : Number(pct.toFixed(1)) + '%';
    }

    function counter(value) {
        // Some LuCI bindings serialize 64-bit counters as decimal strings.
        return typeof value === 'string' && /^\d+$/.test(value) ? Number(value) : value;
    }

    function row(label, data, status) {
        const result = { label, status };
        if (!status) {
            const up = counter(data.up_bytes), down = counter(data.down_bytes);
            if (![up, down, up + down].every(n => Number.isSafeInteger(n) && n >= 0))
                throw Error('Invalid traffic counters');
            Object.assign(result, { up, down, total: up + down });
        }
        return result;
    }

    function daily(list, period) {
        if (!Array.isArray(list) || !list.length) throw Error('Missing history');
        const last = list[list.length - 1];
        const count = period === 'week' ? 7 : period === 'mtd' ? Number(last.date_str.slice(-2)) : 30;
        return list.slice(-count).map(d => {
            const label = d.date_str || d.date;
            if (!/^\d{4}-\d{2}-\d{2}$/.test(label)) throw Error('Invalid date');
            return row(label, d, d.available ? '' : '无记录');
        });
    }

    function hourly(day) {
        const now = day.is_today ? Number(day.router_time.slice(11, 13)) : 23;
        if (day.available && (!Array.isArray(day.hourly_traffic) || day.hourly_traffic.length !== 24))
            throw Error('Missing counters');
        return Array.from({ length: 24 }, (_, i) => {
            const item = day.hourly_traffic && day.hourly_traffic[i];
            const label = String(i).padStart(2, '0') + ':00';
            if (day.available && (!item || item.hour !== i)) throw Error('Invalid hour');
            return row(label, item && item.traffic, i > now ? '未到时段' : day.available ? '' : '无记录');
        });
    }

    function summary(rows) {
        const s = { up: 0, down: 0, total: 0, count: 0, peak: null };
        for (const r of rows) {
            if (r.status) continue;
            s.up += r.up;
            s.down += r.down;
            s.total += r.total;
            s.count++;
            if (r.total && (!s.peak || r.total > s.peak.total)) s.peak = r;
        }
        return s;
    }

    function devices(data) {
        if (!data || !Number.isInteger(data.total_count)) throw Error('Invalid ranking');
        if (data.total_count === 0) return [];
        if (!Array.isArray(data.users)) throw Error('Missing devices');
        return data.users.map(d => ({
            ...row(d.nickname || d.hostname || d.mac, d, ''),
            ip: d.ip, mac: d.mac, hostname: d.hostname
        })).sort((a, b) => b.total - a.total);
    }

    function csv(rows, users, scope) {
        const lines = [[...(users ? ['设备', 'IP', 'MAC'] : ['统计范围', '日期或时段']),
            '下载 (B)', '上传 (B)', '合计 (B)', '状态']];
        for (const r of rows) {
            lines.push([...(users ? [r.label, r.ip, r.mac] : [scope, r.label]),
                r.down, r.up, r.total, r.status || '有记录']);
        }
        function quote(value) {
            let text = value == null ? '' : String(value);
            if (/^\s*[=+@-]|^[\t\r\n]/.test(text)) text = "'" + text;
            return '"' + text.replace(/"/g, '""') + '"';
        }
        return '\ufeff' + lines.map(line => line.map(quote).join(',')).join('\r\n');
    }

    if (typeof module !== 'undefined' && module.exports) {
        module.exports = { size, share, daily, hourly, summary, devices, csv };
        return;
    }

    const root = document.getElementById('traffic');
    const el = key => document.getElementById('tr-' + key);
    const text = (key, value) => { el(key).textContent = value; };
    const select = (button, active) => button.setAttribute('aria-pressed', String(active));
    const pageSize = 8, historyDays = 31;
    let period = 'today', selectedDay = '', device = null, page = 0, users = true;
    let report = [], ranking = [], visible = [], history, rankInfo, chart, generation = 0;
    let rankMessage = '', reportMessage = '', scope = '', byHour = true;

    async function request(name, params) {
        const controller = new AbortController();
        const timer = setTimeout(() => controller.abort(), 12000);
        try {
            const url = root.dataset.api + '/' + name + '?' + new URLSearchParams(params);
            const response = await fetch(url, { cache: 'no-store', signal: controller.signal });
            if (!response.ok) throw Error(name);
            const data = await response.json();
            if (!data.router_time) throw Error(name);
            return data;
        } finally {
            clearTimeout(timer);
        }
    }

    function draw() {
        if (el('report').hidden) return;
        if (!window.echarts) {
            text('note', '图表加载失败，可在下方查看流量明细。');
            el('chart').hidden = true;
            return;
        }
        const style = getComputedStyle(root);
        const color = name => style.getPropertyValue('--' + name).trim();
        if (!chart) {
            chart = echarts.init(el('chart'), null, { renderer: 'svg' });
            chart.on('click', e => { if (!device && !byHour) openDay(report[e.dataIndex]); });
        }
        if (chart.getWidth() !== el('chart').clientWidth || chart.getHeight() !== el('chart').clientHeight)
            chart.resize();
        const compact = root.clientWidth < 580;
        chart.setOption({
            animation: false, animationDuration: 0, animationDurationUpdate: 0,
            grid: { top: 12, left: 3, right: 12, bottom: 2, containLabel: true },
            tooltip: {
                trigger: 'axis', confine: true, renderMode: 'richText',
                axisPointer: { type: 'shadow' },
                formatter: items => {
                    const r = items.length && report[items[0].dataIndex];
                    if (!r) return '';
                    return r.label + '\n' + (r.status || '下载  ' + size(r.down) + '\n上传  ' +
                        size(r.up) + '\n合计  ' + size(r.total));
                }
            },
            xAxis: {
                type: 'category', axisTick: { show: false },
                axisLine: { lineStyle: { color: color('line') } },
                axisLabel: { color: color('sub'), hideOverlap: true, fontSize: 11,
                    interval: Math.max(0, Math.ceil(report.length / (compact ? 5 : 12)) - 1) },
                data: report.map(r => byHour ? r.label : r.label.slice(5))
            },
            yAxis: {
                type: 'value', splitNumber: 4, minInterval: 1,
                axisLabel: { color: color('sub'), formatter: size, fontSize: 11 },
                splitLine: { lineStyle: { type: 'dashed', color: color('line') } }
            },
            series: ['down', 'up'].map((key, i) => ({
                name: i ? '上传' : '下载', type: 'bar', stack: 'total', barMaxWidth: 40,
                cursor: device || byHour ? 'default' : 'pointer',
                itemStyle: { color: color(key), borderRadius: i ? [4, 4, 0, 0] : 0 },
                data: report.map(r => r.status ? null : r[key])
            }))
        }, true);
    }

    function renderReport() {
        const s = summary(report);
        const unit = byHour ? ' 个小时' : ' 天';
        const noData = reportMessage || (!s.count && '所选时段没有可用记录');
        el('status').hidden = !noData;
        text('status', noData || '');
        el('report').hidden = !!noData;
        text('range', scope);
        if (noData) return;
        text('total-label', device ? '设备总流量' : '总流量');
        text('total', size(s.total));
        text('avg', (byHour ? '每小时平均 ' : '日均 ') + size(s.total / s.count));
        for (const k of ['up', 'down']) {
            text(k, size(s[k]));
            text(k + '-pct', s.total ? '占总流量 ' + share(s[k], s.total) : '暂无流量');
        }
        text('peak-label', byHour ? '用量最高时段' : '用量最高日');
        text('peak', s.peak ? size(s.peak.total) : '—');
        text('peak-time', s.peak ? s.peak.label + (byHour ? ' – ' + String(Number(s.peak.label.slice(0, 2)) + 1).padStart(2, '0') + ':00' : '') : '暂无流量');
        text('trend', byHour ? '每小时流量' : '每日流量');
        const missing = report.filter(r => r.status === '无记录').length;
        text('note', '平均值按有记录的 ' + s.count + unit + '计算' +
            (missing ? '，另有 ' + missing + unit + '无记录' : '') +
            (byHour && period === 'today' ? '，含当前未结束的小时' : '') +
            (!byHour && !device ? '。点击柱形或明细日期查看小时分布。' : '。'));
        draw();
    }

    function node(tag, value, cls) {
        const n = document.createElement(tag);
        if (value != null) n.textContent = value;
        if (cls) n.className = cls;
        return n;
    }

    function renderList() {
        const key = el('search').value.trim().toLowerCase();
        select(el('users'), users);
        select(el('detail'), !users);
        el('search').hidden = !users;
        const message = users ? rankMessage : reportMessage;
        const total = users ? (rankInfo && rankInfo.traffic_total) : summary(report).total;
        visible = users ? ranking.filter(r => [r.label, r.ip, r.mac, r.hostname].join(' ').toLowerCase().includes(key))
            : report.filter(r => r.status !== '未到时段').reverse();
        const list = el('list');
        list.replaceChildren();
        el('export').disabled = !visible.length || !!message;
        el('pager').hidden = visible.length <= pageSize;
        if (message || !visible.length) {
            text('count', message || (users ? (key ? '没有匹配的设备' : '今天还没有终端流量') : '暂无明细'));
            return;
        }
        const limited = users && rankInfo.total_count > ranking.length;
        text('count', users ? '今日有流量的设备 ' + rankInfo.total_count + ' 台' +
            (limited ? '，仅列出前 ' + ranking.length + ' 台' : '') + (key ? '，匹配 ' + visible.length + ' 台' : '') +
            '。点击设备查看近 30 天用量。' : scope + ' · ' + (byHour ? '每小时' : '每日') + '明细，最新在前');
        const columns = [users ? '设备 / 地址' : byHour ? '时段' : '日期', '下载', '上传', '合计', users ? '占今日流量' : '占比'];
        const header = node('div', null, 'row');
        columns.forEach(label => header.append(node('span', label)));
        list.append(header);
        const pages = Math.ceil(visible.length / pageSize);
        page = Math.min(page, pages - 1);
        text('page', (page + 1) + ' / ' + pages + ' 页');
        el('prev').disabled = page === 0;
        el('next').disabled = page + 1 >= pages;
        visible.slice(page * pageSize, (page + 1) * pageSize).forEach(r => {
            const line = node('div', null, 'row');
            const name = node('div');
            if (users || (!device && !byHour && !r.status)) {
                const link = node('button', r.label + ' ›', 'link');
                link.onclick = () => users ? openDevice(r) : openDay(r);
                name.append(link);
            } else name.textContent = r.label;
            if (users) name.append(node('small', [r.ip, r.mac].filter(Boolean).join(' · ')));
            line.append(name);
            [r.down, r.up, r.total].forEach((n, index) => {
                const cell = node(index === 2 ? 'strong' : 'span', size(n), 'amount');
                cell.dataset.label = columns[index + 1];
                if (n != null) cell.title = n + ' B';
                line.append(cell);
            });
            const ratio = node('span', r.status || share(r.total, total), 'share');
            if (!r.status && total) {
                const bar = node('span', null, 'track'), fill = node('i');
                fill.style.width = Math.min(100, 100 * r.total / total) + '%';
                bar.append(fill);
                ratio.prepend(bar);
            }
            line.append(ratio);
            list.append(line);
        });
    }

    async function loadReport() {
        const id = ++generation;
        report = [];
        scope = '';
        byHour = ['today', 'yesterday', 'date'].includes(period);
        reportMessage = '正在读取流量明细…';
        el('focus').hidden = !device && period !== 'date';
        text('name', device ? device.label + ' · ' + device.mac : selectedDay);
        text('back', device ? '返回全部终端' : '返回每日流量');
        for (const btn of el('period').children) select(btn, !device && btn.dataset.period === period);
        renderReport();
        renderList();
        if (!history) {
            if (!el('refresh').disabled) {
                reportMessage = '暂时无法读取流量数据，请刷新重试。';
                renderReport();
                renderList();
            }
            return;
        }
        try {
            const days = history.list;
            if (device) {
                const data = await request('get_device_history', { mac: device.mac });
                if (id !== generation) return;
                report = daily(data.list, 'month');
            } else if (byHour) {
                const day = period === 'date' ? days.find(d => d.date_str === selectedDay)
                    : days[days.length - (period === 'today' ? 1 : 2)];
                if (!day) throw Error('Unknown date');
                scope = day.date_str;
                const data = await request('get_today_traffic', { date: day.date });
                if (id !== generation) return;
                if (data.date !== day.date) throw Error('Date mismatch');
                report = hourly(data);
            } else {
                report = daily(days, period);
            }
            if (!byHour) scope = report[0].label + ' 至 ' + report[report.length - 1].label;
            reportMessage = '';
        } catch (_) {
            if (id !== generation) return;
            reportMessage = '流量明细读取失败，请刷新重试。';
        }
        renderReport();
        renderList();
    }

    let previous = 'today';
    function openDay(r) {
        if (!r || r.status) return;
        previous = period;
        selectedDay = r.label;
        change('date');
        root.scrollIntoView({ block: 'start' });
    }
    function openDevice(r) {
        change('month', r);
        root.scrollIntoView({ block: 'start' });
    }
    function change(next, target) {
        device = target || null;
        period = next;
        users = period === 'today';
        page = 0;
        loadReport();
    }

    async function refresh() {
        el('refresh').disabled = true;
        ++generation;
        history = rankInfo = null;
        ranking = report = [];
        scope = '';
        rankMessage = reportMessage = '正在读取统计数据…';
        renderReport();
        renderList();
        text('time', '正在读取路由器数据…');
        const [days, clients] = await Promise.all([
            request('get_history_traffic', { days: historyDays }).catch(() => null),
            request('get_devices').catch(() => null)
        ]);
        try {
            if (!days || !Array.isArray(days.list) || days.list.length !== historyDays ||
                days.list[historyDays - 1].date_str !== days.router_time.slice(0, 10)) throw Error('Missing history');
            history = days;
            text('time', '路由器时间 ' + days.router_time);
        } catch (_) {
            text('time', '历史统计读取失败，请刷新重试。');
            reportMessage = '暂时无法读取流量数据';
        }
        try {
            ranking = devices(clients);
            rankInfo = clients;
            if (history && history.end_date === clients.date)
                rankInfo.traffic_total = counter(history.list[history.list.length - 1].total_bytes);
            rankMessage = '';
        } catch (_) {
            rankMessage = '今日设备读取失败，请刷新重试。';
        }
        if (history) await loadReport();
        else { renderReport(); renderList(); }
        el('refresh').disabled = false;
    }

    el('refresh').onclick = refresh;
    el('period').onclick = e => { if (e.target.dataset.period) change(e.target.dataset.period); };
    el('back').onclick = () => change(device ? 'today' : previous);
    el('users').onclick = () => { users = true; page = 0; renderList(); };
    el('detail').onclick = () => { users = false; page = 0; renderList(); };
    el('search').oninput = () => { page = 0; renderList(); };
    el('prev').onclick = () => { page--; renderList(); };
    el('next').onclick = () => { page++; renderList(); };
    el('export').onclick = () => {
        const body = csv(visible, users, device ? device.mac + ' ' + scope : scope);
        const url = URL.createObjectURL(new Blob([body], { type: 'text/csv;charset=utf-8' }));
        const link = node('a');
        link.href = url;
        link.download = (users ? '今日设备-' + rankInfo.router_time.slice(0, 10) : '流量明细-' + scope) + '.csv';
        link.click();
        setTimeout(() => URL.revokeObjectURL(url), 1000);
    };
    if (window.ResizeObserver) new ResizeObserver(draw).observe(el('chart'));
    else window.addEventListener('resize', draw);
    new MutationObserver(draw).observe(document.documentElement, { attributes: true, attributeFilter: ['data-darkmode', 'data-fwx-style'] });
    refresh();
})();
