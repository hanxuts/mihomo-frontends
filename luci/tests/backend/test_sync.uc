'use strict';

// 配置同步：地址换算、令牌保护、计划任务、合并后应用与失败回滚
import * as fs from 'fs';
import * as A from 'mihomo.apply';
import * as P from 'mihomo.paths';
import * as U from 'mihomo.util';
import * as Y from 'mihomo.yaml';
import * as SY from 'mihomo.sync';
import { ok, eq, done } from 'lib';

const RAW = 'https://raw.githubusercontent.com/o/r/';
const REMOTE = 'proxies:\n  - {name: remote, type: socks5, server: 127.0.0.1, port: 2}\n' +
	'proxy-groups:\n  - {name: G, type: select, proxies: [remote, DIRECT]}\nrules:\n  - MATCH,G\nmixed-port: 1\nsecret: other\n';

function remote(text) {
	fs.writefile(P.RUN_DIR + '/remote.yaml', text);
}

function run(args) {
	let r = A.begin('sync', args ?? {});
	if (!r.ok)
		return r;
	for (let i = 0; i < 80; i++) {
		let s = A.job_status(r.job);
		if (s.state != 'running')
			return s;
		sleep(300);
	}
	return { state: 'timeout' };
}

function config() {
	return Y.query(P.CONFIG, 'explode(.)');
}

function calls() {
	return length(filter(split(fs.readfile(P.RUN_DIR + '/curl.args') ?? '', '\n'), (l) => l != ''));
}

/* ---------- 地址与令牌 ---------- */

for (let c in [
	['https://github.com/o/r', RAW + 'HEAD/config.yaml'],
	['https://github.com/o/r.git/', RAW + 'HEAD/config.yaml'],
	['https://www.github.com/o/r/blob/main/dir/a.yaml?plain=1#L3', RAW + 'main/dir/a.yaml'],
	['https://github.com/o/r/raw/main/a.yaml', RAW + 'main/a.yaml'],
	['https://github.com/o/r/tree/dev', RAW + 'dev/config.yaml'],
	['https://raw.githubusercontent.com/o/r/main/a.yaml?token=TEMP', RAW + 'main/a.yaml'],
	['https://dav.example.com/a.yaml?x=1', 'https://dav.example.com/a.yaml?x=1'],
	['https://gh-proxy.com/https://github.com/o/r/raw/main/a.yaml', 'https://gh-proxy.com/https://github.com/o/r/raw/main/a.yaml']
])
	eq(SY.normalize_url(c[0]).url, c[1], '地址换算 ' + c[0]);
for (let bad in ['', 'ftp://x', 'https://github.com/o', 'https://github.com/o/r/issues'])
	ok(!SY.normalize_url(bad).ok, '拒绝地址 ' + bad);

let st = SY.status();
eq([st.enabled, st.has_token, st.hours, st.last], [false, false, 6, null], '默认关闭');
eq(A.begin('sync', {}).ok, false, '没有地址时不能同步');
ok(!SY.set({ enabled: true, url: '' }).ok, '开启时必须有地址');
ok(!SY.set({ url: 'http://nas.local/a.yaml', token: 'tok' }).ok, '令牌不能发给 http 地址');
ok(!SY.set({ url: 'https://gh-proxy.com/https://raw.githubusercontent.com/o/r/main/a.yaml', token: 'tok' }).ok, '令牌不能发给镜像');
ok(!SY.set({ url: RAW + 'main/a.yaml', token: 'a"b' }).ok, '令牌字符校验');
ok(!SY.set({ url: RAW + 'main/a.yaml', hours: 5 }).ok, '间隔校验');

/* ---------- 设置与计划任务 ---------- */

fs.writefile(P.CRONTAB, '0 3 * * * reboot-check\n');
st = SY.set({ enabled: true, url: 'https://github.com/o/r', token: 'ghp_TOKEN', hours: 12 });
eq([st.ok, st.enabled, st.url, st.has_token, st.hours], [true, true, RAW + 'HEAD/config.yaml', true, 12], '保存设置');
ok(index(sprintf('%J', st), 'ghp_TOKEN') < 0, '状态不返回令牌');
eq(fs.stat(P.STATE_DIR + '/sync.json').mode & 0o777, 0o600, '设置文件只有 root 可读');
let cron = fs.readfile(P.CRONTAB);
ok(match(cron, /^0 3 \* \* \* reboot-check\n[0-9]+ \*\/12 \* \* \* \/usr\/libexec\/mihomo-luci\/sync-auto # mihomo-luci-sync\n$/), '加入计划任务，保留其他行', cron);
SY.set({ enabled: true, url: RAW + 'HEAD/config.yaml', hours: 1 });
eq(SY.conf_read().token, 'ghp_TOKEN', '令牌留空表示不改');
ok(match(fs.readfile(P.CRONTAB), /\n[0-9]+ \* \* \* \* \/usr\/libexec/), '改间隔后替换原来的行');
SY.set({ enabled: false, url: RAW + 'HEAD/config.yaml', hours: 24 });
eq(fs.readfile(P.CRONTAB), '0 3 * * * reboot-check\n', '关闭后移除计划任务');
SY.set({ enabled: true, url: 'https://dav.example.com/a.yaml', hours: 24 });
eq(SY.status().has_token, false, '换网站时不沿用旧令牌');
SY.set({ enabled: true, url: 'https://github.com/o/r', token: 'ghp_TOKEN', hours: 6 });

/* ---------- 同步 ---------- */

system(P.INIT + ' start');
sleep(2500);
remote(REMOTE);
let s = run();
eq(s.state, 'done', '同步成功', s);
let x = config();
eq([x['mixed-port'], x.secret, x.rules, x.proxies[0].name], [17890, 'test-secret', ['MATCH,G'], 'remote'], '共用部分来自远端，本机设置不变');
let args = fs.readfile(P.RUN_DIR + '/curl.args');
ok(index(args, 'ghp_TOKEN') < 0 && index(args, '--proto =https') > 0, '令牌不出现在命令行', args);
eq(split(fs.readfile(P.RUN_DIR + '/curl.head'), '\n')[0], 'Authorization: Bearer ghp_TOKEN', '请求带令牌');
eq(split(fs.readfile(P.RUN_DIR + '/curl.head'), '\n')[1], '600', '令牌临时文件只有 root 可读');
eq(length(filter(fs.lsdir(P.RUN_DIR), (n) => match(n, /^sync-/))), 0, '不留临时文件');
eq([SY.status().last.ok, SY.status().last.error], [true, null], '记录结果');

s = run({ auto: true });
eq([s.state, s.unchanged], ['done', true], '远端没有变化时不应用');
s = run();
eq([s.state, s.unchanged], ['done', true], '手动同步但内容相同');

// 校验不过：保留原配置，定时任务不再重试同一版本，手动可以重试
let before = fs.readfile(P.CONFIG);
remote(replace(REMOTE, 'MATCH,G', 'MATCH,NOPE'));
s = run({ auto: true });
eq(s.state, 'failed', '引用不存在的策略组时校验失败');
eq(fs.readfile(P.CONFIG), before, '原配置不变');
let why = SY.status().last.error;
s = run({ auto: true });
eq([s.state, s.unchanged, SY.status().last.error], ['done', true, why], '定时任务不重试失败的版本，保留失败原因');
eq(run().state, 'failed', '手动同步会重试');

// 修好以后恢复
remote(REMOTE + '# 新版本\n');
s = run({ auto: true });
eq([s.state, SY.status().last.ok], ['done', true], '远端修复后自动恢复', s);

// 下载失败
fs.writefile(P.RUN_DIR + '/remote.code', '404');
s = run({ auto: true });
ok(s.state == 'failed' && index(s.error, '404') > 0, '找不到文件的说明', s);
fs.writefile(P.RUN_DIR + '/remote.code', '401');
ok(index(run().error, '令牌无效') > 0, '令牌无效的说明');
fs.unlink(P.RUN_DIR + '/remote.code');
remote('<html>login</html>\n');
ok(index(run().error, '不是 YAML') > 0, '拒绝网页内容');
ok(!fs.stat(P.LOCK) && !fs.stat(P.CANDIDATE), '失败后释放锁并清理候选文件');

// 导出
let e = SY.export_config();
ok(e.ok && index(e.content, 'test-secret') < 0 && index(e.content, 'name: remote') > 0, '导出共用配置', e);

// 全新的路由器：没有本机配置时按本机情况补全
system(P.INIT + ' stop');
fs.unlink(P.CONFIG);
if (getenv('MIHOMO_TEST_LOCAL'))
	fs.writefile('/tmp/mlt/uci/stub.json', '{"network":{"lan":{".type":"interface","device":"br-lan"}}}');
SY.set({ enabled: false, url: 'https://github.com/o/r', hours: 6 });
remote(REMOTE);
s = run();
x = config();
ok(s.state == 'done' && length(s.adapted) > 0, '没有本机配置时补全', s);
eq([x?.listeners?.[0]?.type, x?.rules?.[0], x?.['mixed-port']], ['ebpf', 'DST-PORT,53,DNS_Hijack', null], '生成本机入站与 DNS 规则');
ok(calls() > 5, '每次同步都访问远端');
done();
