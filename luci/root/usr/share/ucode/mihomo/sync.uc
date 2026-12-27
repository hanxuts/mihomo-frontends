'use strict';

// 配置同步：按计划从私有仓库（或任意 https 地址）取共用配置，与本机设置合并后走 apply.uc 的保存流程
// （校验 → 备份 → 替换 → 热重载或重启 → 失败回滚）。只拉取，不上传。
// 设置与令牌在 STATE_DIR/sync.json（0600），令牌不会通过 rpc 返回，也不出现在命令行里。
import * as fs from 'fs';
import * as P from 'mihomo.paths';
import * as U from 'mihomo.util';
import * as C from 'mihomo.check';
import * as CORE from 'mihomo.core';
import * as SU from 'mihomo.setup';
import * as SH from 'mihomo.share';

const CONF = P.STATE_DIR + '/sync.json';
const HOURS = [1, 3, 6, 12, 24];
const DEFAULT_HOURS = 6;
const MAX_CONTENT = 4 * 1024 * 1024;
const TOKEN_RE = /^[A-Za-z0-9_.~+\/=-]{1,512}$/;
const CRON_MARK = '# mihomo-luci-sync';

function fail(msg) {
	return { ok: false, error: msg };
}

function conf_read() {
	let c = U.read_json(CONF);
	return (type(c) == 'object') ? c : {};
}

function conf_write(c) {
	U.mkdir_p(P.STATE_DIR);
	return U.write_json(CONF, c);
}

/* ---------- 地址 ---------- */

// 把 GitHub 的仓库、分支、文件页面地址换成 raw 地址（仓库地址默认取 config.yaml）；其他地址原样返回。
// 返回 { ok, url } 或 { ok:false, error }。手机模块的 webd/sync.go 是同样的规则
function normalize_url(v) {
	let url = C.url(trim(v ?? ''));
	if (!url)
		return fail('地址无效（需要 https:// 开头）');
	url = replace(url, /#.*$/, '');
	// 浏览器里的 raw 地址带 ?token= 临时参数，很快失效
	if (match(url, /^https:\/\/raw\.githubusercontent\.com\//))
		return { ok: true, url: replace(url, /\?.*$/, '') };
	let m = match(replace(url, /\?.*$/, ''), /^https?:\/\/(www\.)?github\.com\/([^\/]+)\/([^\/]+)(\/.*)?$/);
	if (!m)
		return match(url, /^https?:\/\/(www\.)?github\.com(\/|$)/) ? fail('请填写仓库地址，或仓库里配置文件的地址') : { ok: true, url: url };
	let base = 'https://raw.githubusercontent.com/' + m[2] + '/' + replace(m[3], /\.git$/, '') + '/';
	let rest = rtrim(m[4] ?? '', '/');
	if (rest == '')
		return { ok: true, url: base + 'HEAD/config.yaml' };
	let f = match(rest, /^\/(blob|raw)\/([^\/]+\/.+)$/);
	if (f)
		return { ok: true, url: base + f[2] };
	let t = match(rest, /^\/tree\/([^\/]+)$/);
	return t ? { ok: true, url: base + t[1] + '/config.yaml' } : fail('请填写仓库地址，或仓库里配置文件的地址');
}

// 令牌只能直接发给目标网站：必须是 https，且不能套在镜像地址后面
function token_allowed(url) {
	if (!match(url, /^https:\/\//))
		return '使用令牌时地址必须是 https';
	if (match(substr(url, 8), /https?:\/\//))
		return '使用令牌时不能套用镜像地址，否则令牌会发给镜像站';
	return null;
}

function host_of(url) {
	return replace(lc(url ?? ''), /^([a-z]+:\/\/[^\/]*).*$/, '$1');
}

/* ---------- 定时（cron） ---------- */

function cron_line(c) {
	let m = int(c.minute ?? 0) % 60, h = int(c.hours ?? DEFAULT_HOURS);
	return sprintf('%d %s * * * %s %s', m, h == 1 ? '*' : (h == 24 ? '4' : '*/' + h), P.SYNC_AUTO, CRON_MARK);
}

// 让 crontab 与设置一致；其他行保持不变。内容没变时不动 cron
function cron_apply(c) {
	let text = fs.readfile(P.CRONTAB) ?? '';
	let lines = filter(split(rtrim(text, '\n'), '\n'), (l) => l != '' && index(l, CRON_MARK) < 0);
	if (c.enabled)
		push(lines, cron_line(c));
	let next = length(lines) ? join('\n', lines) + '\n' : '';
	let old = filter(split(rtrim(text, '\n'), '\n'), (l) => l != '');
	if (join('\n', old) == join('\n', lines))
		return true;
	U.mkdir_p(fs.dirname(P.CRONTAB));
	if (!U.write_file(P.CRONTAB, next))
		return false;
	if (c.enabled)
		U.run(U.shq(P.CRON_INIT) + ' enable');
	U.run(U.shq(P.CRON_INIT) + ' restart');
	return true;
}

/* ---------- 设置与状态 ---------- */

function status() {
	let c = conf_read();
	// 系统升级后 crontab 可能丢失，打开页面时补上
	if (c.enabled)
		cron_apply(c);
	return {
		ok: true, enabled: c.enabled === true, url: c.url ?? '', has_token: type(c.token) == 'string' && c.token != '',
		hours: c.hours ?? DEFAULT_HOURS, last: c.last ?? null, has_config: fs.stat(P.CONFIG) != null
	};
}

// token 为空表示不改；clear_token 为真时删除。换到别的网站时旧令牌自动删除，不会发给新网站
function set(a) {
	let c = conf_read(), url = '';
	if (trim(a.url ?? '') != '') {
		let n = normalize_url(a.url);
		if (!n.ok)
			return n;
		url = n.url;
	}
	if (a.enabled && url == '')
		return fail('请先填写共用配置的地址');
	let hours = a.hours || DEFAULT_HOURS;
	if (index(HOURS, hours) < 0)
		return fail('同步间隔无效');
	let token = trim(a.token ?? '');
	if (token != '' && !match(token, TOKEN_RE))
		return fail('令牌含有无效字符');
	if (token == '' && !a.clear_token && host_of(url) == host_of(c.url))
		token = c.token ?? '';
	if (token != '') {
		let e = token_allowed(url);
		if (e)
			return fail(e);
	}
	let next = { enabled: !!a.enabled, url: url, token: token, hours: hours,
		minute: c.minute ?? (hex(U.rand_hex(1)) % 60), last: c.last };
	// 地址没变时保留已应用的版本，换了地址就重新同步
	if (url == c.url) {
		next.sha = c.sha;
		next.failed_sha = c.failed_sha;
	} else
		delete next.last;
	if (!conf_write(next))
		return fail('保存设置失败');
	if (!cron_apply(next))
		return fail('无法写入计划任务 ' + P.CRONTAB);
	return status();
}

function export_config() {
	let text = fs.readfile(P.CONFIG);
	return (text == null) ? fail('还没有配置文件') : SH.export_shared(text);
}

/* ---------- 下载 ---------- */

function explain(err, has_token) {
	if (match(err, /error: 404/))
		return '找不到文件（404）：请检查地址；私有仓库还需要有读取权限的令牌';
	if (match(err, /error: 40[13]/))
		return has_token ? '没有权限：令牌无效、已过期，或没有这个仓库的读取权限' : '没有权限：需要填写访问令牌';
	if (index(err, 'Maximum file size') >= 0)
		return '文件过大（超过 4 MB）';
	return '下载失败：' + err;
}

// 下载远端配置；令牌经临时文件交给 curl，跳转到别的网站时 curl 不会带上它。返回 { text, sha } 或 { error }
function download(c) {
	U.mkdir_p(P.RUN_DIR);
	let id = U.rand_hex(4), out = P.RUN_DIR + '/sync-' + id, head = null;
	let args = ['--max-filesize', '' + MAX_CONTENT];
	if (c.token) {
		let e = token_allowed(c.url);
		if (e)
			return { error: e };
		head = P.RUN_DIR + '/sync-' + id + '.head';
		if (!U.write_file(head, 'Authorization: Bearer ' + c.token + '\n'))
			return { error: '无法写入临时文件' };
		push(args, '--proto', '=https', '--proto-redir', '=https', '-H', '@' + head);
	}
	let r = CORE.fetch(c.url, out, { routes: CORE.routes({ mirror: '' }, CORE.proxy_port()), args: args });
	if (head)
		fs.unlink(head);
	if (!r.ok)
		return { error: explain(r.error, !!c.token) };
	let res = { text: fs.readfile(out), sha: CORE.sha256(out) };
	fs.unlink(out);
	return (length(res.text ?? '') && res.sha) ? res : { error: '下载的文件为空' };
}

/* ---------- 任务（apply.uc 的 sync 任务调用） ---------- */

// 在 apply.begin 中执行（持有锁）
function prepare(args) {
	if (!conf_read().url)
		return { error: '请先填写共用配置的地址' };
	fs.unlink(P.CANDIDATE);
	return { opts: { auto: !!args.auto } };
}

// 下载并合并，写好候选文件。返回 { sha } 加上 { error }、{ unchanged } 或 { adapted }
function job_pre(ctx, opts) {
	let c = conf_read();
	ctx.step('download');
	let d = download(c);
	if (d.error)
		return d;
	// 定时任务：远端没有变化，或这个版本上次没能应用时不再重试，避免反复重启服务
	if (opts?.auto && (d.sha == c.sha || d.sha == c.failed_sha))
		return { sha: d.sha, unchanged: true, known_bad: d.sha == c.failed_sha };
	ctx.step('merge');
	let cur = fs.readfile(P.CONFIG);
	let m = SH.merge_shared(d.text, cur ?? '');
	if (!m.ok)
		return { sha: d.sha, error: m.error };
	if (m.content == cur)
		return { sha: d.sha, unchanged: true };
	if (!U.write_file(P.CANDIDATE, m.content))
		return { sha: d.sha, error: '无法写入候选配置' };
	if (cur != null)
		return { sha: d.sha };
	// 全新的路由器：按本机情况生成入站、控制器等设置
	ctx.step('adapt');
	let a = SU.adapt(P.CANDIDATE, { lan: SU.lan_default() });
	return a.ok ? { sha: d.sha, adapted: a.adapted } : { sha: d.sha, error: '补全失败：' + a.error };
}

// 记录结果；state 为 done 时记下已应用的版本
function record(sha, j) {
	let c = conf_read();
	let good = j?.state == 'done';
	if (sha && !j?.known_bad) {
		c.failed_sha = good ? null : sha;
		if (good)
			c.sha = sha;
	}
	// 之前失败的版本仍未更新：保留上次的失败原因
	if (!j?.known_bad)
		c.last = { time: time(), ok: good, unchanged: j?.unchanged === true, error: good ? null : (j?.error ?? '同步失败') };
	conf_write(c);
}

// config_body：apply.uc 的配置保存流程
function job(ctx, opts, config_body) {
	let pre = job_pre(ctx, opts), j;
	if (pre.error) {
		fs.unlink(P.CANDIDATE);
		j = ctx.finish('failed', { error: pre.error });
	} else if (pre.unchanged)
		j = ctx.finish('done', { unchanged: true, restarted: false, known_bad: pre.known_bad });
	else
		j = config_body(ctx, { adapted: pre.adapted });
	record(pre.sha, j);
	return j;
}

export { HOURS, normalize_url, token_allowed, cron_line, cron_apply, conf_read, status, set, export_config, prepare, job };
