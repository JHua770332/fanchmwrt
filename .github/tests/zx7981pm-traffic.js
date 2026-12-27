'use strict';
const assert = require('node:assert/strict');
const fs = require('node:fs');
const base = 'feeds_patches/fanchmwrt/luci-app-fwx-traffic-stat/';
const path = base + 'htdocs/luci-static/resources/fwx-traffic.js';
const t = require(process.argv[2] || '../../' + path);
const day = {
    is_today: 1, available: 1, router_time: '2026-12-01 02:03:04',
    hourly_traffic: Array.from({length: 24}, (_, hour) => ({
        hour, traffic: { up_bytes: 0, down_bytes: hour * 2 ** 32 }
    }))
};
let rows = t.hourly(day), s = t.summary(rows);
assert.equal(s.count, 3);
assert.equal(s.total, 3 * 2 ** 32);
assert.equal(s.peak.label, '02:00');
assert.equal(rows[0].total, 0);
assert.equal(rows[3].status, '未到时段');
assert.equal(t.summary(t.hourly({is_today: 0, available: 0})).count, 0);
assert.equal(t.summary(t.hourly({...day, is_today: 0})).count, 24);
assert.throws(() => t.hourly({...day, hourly_traffic: []}));
assert.equal(t.daily([{date:'2026-12-01', available:true, up_bytes:'4294967296', down_bytes:'1'}], 'month')[0].total, 4294967297);
assert.equal(t.size(s.total), '12 GiB');
assert.equal(t.size(1024), '1 KiB');
assert.equal(t.size(0), '0 B');
assert.equal(t.share(0, 0), '—');
assert.equal(t.share(256, 1024), '25%');
assert.equal(t.share(1, 2000), '<0.1%');
const list = Array.from({length: 31}, (_, i) => ({
    date_str: new Date(Date.UTC(2026, 11, 1 + i)).toISOString().slice(0, 10),
    available: i !== 26, up_bytes: 256, down_bytes: 768
}));
assert.equal(t.daily(list, 'week').length, 7);
assert.equal(t.daily(list, 'month').length, 30);
assert.equal(t.daily(list, 'mtd').length, 31);
assert.equal(t.daily(list.slice(0, 1), 'mtd').length, 1);
rows = t.daily(list, 'week');
assert.equal(t.summary(rows).count, 6);
assert.equal(t.summary(rows).total, 6144);
assert.equal(rows[2].status, '无记录');
assert.match(t.csv(rows, false, '近7天'), /"2026-12-27","","","","无记录"/);
assert.throws(() => t.daily([{ ...list[0], up_bytes: -1 }], 'week'));
assert.equal(t.daily([{date:'2026-12-01', available:true, up_bytes:0, down_bytes:0}], 'month')[0].total, 0);
assert.deepEqual(t.devices({total_count: 0, users: {}}), []);
const users = t.devices({total_count: 2, users: [
    {hostname:'PC', up_bytes:1, down_bytes:2},
    {nickname:'=a,"b"', hostname:'x', up_bytes:2 ** 34, down_bytes:100}
]});
assert.equal(users[0].label, '=a,"b"');
assert.ok(t.csv(users, true).includes(`"'=a,""b"""`));
assert.ok(t.csv(users, true).includes('"17179869284"'));
const html = fs.readFileSync(base + 'luasrc/view/fwx_traffic_stat/traffic_stat.htm', 'utf8');
const js = fs.readFileSync(path, 'utf8');
for (const [, key] of js.matchAll(/(?:el|text)\('([a-z-]+)'/g))
    assert.equal(html.split('id="tr-' + key + '"').length, 2, key);
assert.ok(!js.includes('innerHTML'));
console.log('Traffic ranges, partial days, missing archives, large counters, devices and CSV OK');
