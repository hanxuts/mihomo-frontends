'use strict';

// 共用配置的导出与合并；用例与手机模块（webd/shareconfig_test.go）共用
import * as fs from 'fs';
import * as P from 'mihomo.paths';
import * as Y from 'mihomo.yaml';
import * as F from 'mihomo.forms';
import * as SH from 'mihomo.share';
import { ok, eq, done } from 'lib';

function load(name, file) {
	return join(P.HOME, split(fs.readfile('/tmp/mlt/fixtures/share/' + name + '/' + file), '@HOME@'));
}

function data(text) {
	let f = P.RUN_DIR + '/t.yaml';
	fs.writefile(f, text);
	return Y.query(f, 'explode(.)');
}

function same(got, want, name) {
	ok(F.same(data(got), data(want)), name, got);
}

for (let name in ['merge-phone', 'merge-desktop', 'merge-anchors']) {
	let shared = load(name, 'shared.yaml');
	let r = SH.merge_shared(shared, load(name, 'local.yaml'));
	ok(r.ok, name + ' 合并成功', r.error);
	same(r.content, load(name, 'want.yaml'), name + ' 的数据与预期一致');
	eq(SH.merge_shared(shared, r.content).content, r.content, name + ' 重复合并后内容不变');
}

let r = SH.merge_shared(load('merge-phone', 'shared.yaml'), load('merge-phone', 'local.yaml'));
for (let s in ['  interval: 3600 # 每小时更新\n', '    <<: *p\n', '  # 手动选择\n', '  - name: 🚀 节点选择\n', '# 以下是本机设置'])
	ok(index(r.content, s) >= 0, '保留原文 ' + trim(s));
for (let s in ['别人的端口', 'other-device', 'ghfast.top', trim(SH.SHARE_HEADER)])
	ok(index(r.content, s) < 0, '不保留 ' + s);

// 导出
let device = load('export-phone', 'device.yaml');
r = SH.export_shared(device);
ok(r.ok, '导出成功', r.error);
same(r.content, load('export-phone', 'want.yaml'), '导出的数据与预期一致');
ok(index(r.content, SH.SHARE_HEADER) == 0 && index(r.content, '# 订阅\n') > 0 && index(r.content, '🇭🇰 香港') > 0, '导出内容带说明并保留注释', r.content);
for (let s in ['secret', 'tskey', 'my-phone', '7890', P.HOME, '# 端口', '# 面板'])
	ok(index(r.content, s) < 0, '导出内容不含 ' + s);
let back = SH.merge_shared(r.content, device);
ok(back.ok && index(back.content, 'my-secret') > 0 && index(back.content, 'my-phone') > 0, '导出内容可以合并回本机', back.error);

// 没有本机配置：只有共用部分
r = SH.merge_shared(load('merge-desktop', 'shared.yaml'), '');
ok(r.ok && data(r.content).tun == null && length(data(r.content).rules) == 2, '没有本机配置时只保留共用部分', r);

for (let bad in ['', '404: Not Found', '<html></html>', '- a\n- b\n', 'a: [', 'mixed-port: 1\n'])
	ok(!SH.merge_shared(bad, 'rules: ["MATCH,DIRECT"]\n').ok, '拒绝 ' + sprintf('%J', bad));
eq(length(filter(fs.lsdir(P.RUN_DIR) ?? [], (n) => match(n, /^share-/))), 0, '不留临时文件');
done();
