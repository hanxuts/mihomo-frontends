'use strict';

// 共用配置：从本机配置导出可共用的部分，以及把远端的共用配置与本机设置合并。
//
// 归属按顶层键划分：LOCAL_KEYS 里的键属于设备自己（端口、控制器、eBPF 入站、IPv6 等），导出时去掉、拉取时保留本机的；
// 其余的键（订阅、节点、策略组、规则、规则集、DNS 上游……）属于共用部分，以远端为准。
// 手机模块的 webd/shareconfig.go 是同样的规则，两边共用 tests/fixtures/share 里的用例，修改时保持一致。
import * as fs from 'fs';
import * as P from 'mihomo.paths';
import * as U from 'mihomo.util';
import * as Y from 'mihomo.yaml';
import * as F from 'mihomo.forms';
import * as CORE from 'mihomo.core';

const LOCAL_KEYS = [
	'port', 'socks-port', 'mixed-port', 'redir-port', 'tproxy-port', 'allow-lan', 'bind-address',
	'lan-allowed-ips', 'lan-disallowed-ips', 'authentication', 'skip-auth-prefixes',
	'secret', 'external-controller', 'external-controller-tls', 'external-controller-unix', 'external-controller-pipe',
	'external-controller-cors', 'external-ui', 'external-ui-name', 'external-ui-url', 'external-doh-server', 'tls',
	'listeners', 'tunnels', 'ss-config', 'vmess-config', 'tuic-server', 'tun', 'ebpf', 'iptables',
	'interface-name', 'routing-mark', 'ipv6', 'mode', 'log-level', 'find-process-mode', 'geodata-loader', 'geox-path',
	'keep-alive-idle', 'keep-alive-interval', 'disable-keep-alive'
];
const LOCAL_DNS = ['listen', 'ipv6'];
// tailscale 出站里属于设备自己的键：登录身份、本机名，以及这台设备对外提供的服务
const LOCAL_TS = ['hostname', 'auth-key', 'state-dir', 'ephemeral', 'listen-port',
	'advertise-routes', 'advertise-exit-node', 'advertise-tags', 'serve'];
const PROVIDER_DIRS = { 'proxy-providers': 'proxy_provider', 'rule-providers': 'rule_provider' };
// 已停止服务的 GitHub 镜像
const DEAD_MIRROR = 'https://ghfast.top/';
const SHARE_HEADER = '# mihomo 共用配置：不含端口、面板密钥、入站等本机设置。含有订阅地址，只能放在私有仓库。\n';
const LOCAL_HEADER = '# 以下是本机设置，同步共用配置时保留\n';

function fail(msg) {
	return { ok: false, error: msg };
}

function obj(v) {
	return (type(v) == 'object') ? v : {};
}

function arr(v) {
	return (type(v) == 'array') ? v : [];
}

function clone(v) {
	return (v == null) ? null : json(sprintf('%J', v));
}

function is_local(k) {
	return index(LOCAL_KEYS, k) >= 0;
}

/* ---------- 临时文件与解析 ---------- */

function temp(text) {
	U.mkdir_p(P.RUN_DIR);
	let path = P.RUN_DIR + '/share-' + U.rand_hex(4) + '.yaml';
	return U.write_file(path, text) ? path : null;
}

// 解析成展开了锚点与合并键的数据；不是映射时返回 null
function parse(text) {
	let f = temp(text);
	if (!f)
		return null;
	let x = Y.query(f, 'explode(.)');
	fs.unlink(f);
	return (type(x) == 'object') ? x : null;
}

/* ---------- 按顶层段落改写原文 ---------- */

function commented_key(line) {
	let m = match(line, /^#+[ \t]*([A-Za-z0-9_][A-Za-z0-9_.-]*):( |$)/);
	return m ? m[1] : null;
}

// 删掉属于设备自己的段落、紧贴在它们上方的注释，以及被注释掉的本机设置（可能含有旧密钥）；结构无法识别时返回 null
function drop_sections(text) {
	let lines = split(text, '\n');
	let secs = Y.sections(lines);
	if (secs == null)
		return null;
	let removed = {};
	for (let s in secs) {
		if (!is_local(s.key))
			continue;
		let start = s.start;
		while (start > 0 && substr(lines[start - 1], 0, 1) == '#')
			start--;
		for (let i = start; i < s.end; i++)
			removed[i] = true;
	}
	let kept = [];
	for (let i = 0; i < length(lines); i++) {
		let k = commented_key(lines[i]);
		if (!removed[i] && !(k != null && is_local(k)))
			push(kept, lines[i]);
	}
	return join('\n', kept);
}

// 把数据编码成 YAML 文本（用 yq，与其他写回途径的格式一致）
function encode(data) {
	let f = temp('{}\n');
	if (!f)
		return null;
	let edits = [];
	for (let k, v in data)
		push(edits, { t: 'set', p: [k], v: v });
	let out = (Y.edit(f, edits) == null) ? Y.unescape_astral(fs.readfile(f)) : null;
	fs.unlink(f);
	return out;
}

// 把 text 去掉本机段落后改写成与 want 数据相同的配置：没有变化的段落保持原文，有变化的段落重新编码，
// 多出来的键（本机设置）追加在末尾。原文结构特殊或引用了被删掉的锚点时返回 null
function splice(text, want, header) {
	let body = drop_sections(text);
	let base = (body != null) ? parse(body) : null;
	if (!base)
		return null;
	let changed = {}, added = {};
	for (let k, v in want) {
		if (!(k in base))
			added[k] = v;
		else if (!F.same(base[k], v))
			changed[k] = v;
	}
	let lines = split(body, '\n'), secs = Y.sections(lines), out = [], next = 0;
	for (let s in secs) {
		if (s.key in want && !(s.key in changed))
			continue;
		push(out, ...slice(lines, next, s.start));
		if (s.key in changed) {
			let one = {};
			one[s.key] = changed[s.key];
			let piece = encode(one);
			if (piece == null)
				return null;
			push(out, rtrim(piece, '\n'));
		}
		next = s.end;
	}
	push(out, ...slice(lines, next));
	let res = rtrim(join('\n', out), '\n') + '\n';
	if (length(keys(added))) {
		let tail = encode(added);
		if (tail == null)
			return null;
		res += '\n' + header + tail;
	}
	return res;
}

function rewrite(text, want, header) {
	let out = splice(text, want, header);
	// 拼接结果的数据必须与期望一致，否则整份重新编码
	if (out != null && F.same(parse(out), want))
		return out;
	return encode(want);
}

function normalize(text) {
	text = replace(replace(text ?? '', /\r\n/g, '\n'), /^\xef\xbb\xbf/, '');
	return (index(text, SHARE_HEADER) == 0) ? substr(text, length(SHARE_HEADER)) : text;
}

function replace_mirror(text) {
	return join(CORE.MIRRORS[0], split(text, DEAD_MIRROR));
}

/* ---------- 导出 ---------- */

function each_provider(x, fn) {
	for (let sec, dir in PROVIDER_DIRS)
		for (let name, it in obj(x[sec]))
			if (type(it) == 'object' && type(it.path) == 'string' && it.path != '')
				fn(it, dir);
}

function is_tailscale(p) {
	return obj(p).type == 'tailscale';
}

// 从配置文本导出共用部分。返回 { ok, content } 或 { ok:false, error }
function export_shared(text) {
	text = normalize(text);
	let want = parse(text);
	if (!want)
		return fail('配置文件有语法错误，无法导出');
	for (let k in LOCAL_KEYS)
		delete want[k];
	if (!length(keys(want)))
		return fail('配置里没有可以共用的内容');
	if (type(want.dns) == 'object')
		for (let k in LOCAL_DNS)
			delete want.dns[k];
	for (let p in filter(arr(want.proxies), is_tailscale))
		for (let k in LOCAL_TS)
			delete p[k];
	each_provider(want, (it) => {
		if (index(it.path, P.HOME + '/') == 0)
			it.path = './' + substr(it.path, length(P.HOME) + 1);
	});
	let out = rewrite(text, want, '');
	return (out == null) ? fail('生成共用配置失败') : { ok: true, content: SHARE_HEADER + '\n' + ltrim(replace_mirror(out), '\n') };
}

/* ---------- 合并 ---------- */

function looks_shared(x) {
	for (let k in ['proxies', 'proxy-providers', 'proxy-groups', 'rules'])
		if (length(x[k]) > 0)
			return true;
	return false;
}

// 监听地址与 IPv6 解析跟随本机；远端没有 dns 时整段保留本机的
function merge_dns(want, dev) {
	if (want.dns == null) {
		if (dev.dns != null)
			want.dns = clone(dev.dns);
		return;
	}
	if (type(want.dns) != 'object')
		return;
	for (let k in LOCAL_DNS) {
		if (obj(dev.dns)[k] != null)
			want.dns[k] = dev.dns[k];
		else
			delete want.dns[k];
	}
}

// 每台设备有自己的登录身份：本机已有同名的 tailscale 出站（或两边都只有一个）时沿用本机的，
// 否则去掉远端带来的身份信息，由内核用本机名新登录
function merge_tailscale(want, dev) {
	let own = filter(arr(dev.proxies), is_tailscale);
	let total = length(filter(arr(want.proxies), is_tailscale));
	for (let i, p in arr(want.proxies)) {
		if (!is_tailscale(p))
			continue;
		let mine = filter(own, (o) => o.name == p.name)[0];
		if (!mine && total == 1 && length(own) == 1)
			mine = own[0];
		if (mine) {
			want.proxies[i] = { ...clone(mine), name: p.name };
			continue;
		}
		for (let k in LOCAL_TS)
			delete p[k];
	}
}

// 指向 mihomo 目录以外的路径，内核会拒绝加载
function outside_home(v) {
	return index(split(v, '/'), '..') >= 0 || (substr(v, 0, 1) == '/' && index(v, P.HOME + '/') != 0);
}

function base_name(v) {
	let parts = filter(split(v, '/'), (s) => s != '' && s != '..' && s != '.');
	return length(parts) ? parts[length(parts) - 1] : 'file';
}

function ebpf_listeners(x) {
	return filter(arr(x.listeners), (l) => obj(l).type == 'ebpf');
}

// 本机的 eBPF 入站引用的规则集要在合并后的配置里存在且是 ipcidr 类型，否则内核拒绝启动
function filter_bypass_sets(x) {
	let sets = obj(x['rule-providers']);
	for (let l in ebpf_listeners(x))
		for (let scope in [l, l.local, l.shared]) {
			if (type(scope) != 'object' || type(scope['bypass-rule-set']) != 'array')
				continue;
			let kept = filter(scope['bypass-rule-set'], (n) => obj(sets[n]).behavior == 'ipcidr');
			if (length(kept))
				scope['bypass-rule-set'] = kept;
			else
				delete scope['bypass-rule-set'];
		}
}

function rule_target(rule) {
	let parts = map(split(rule, ','), (s) => trim(s));
	while (length(parts) > 1 && match(lc(parts[length(parts) - 1]), /^(no-resolve|src)$/))
		pop(parts);
	return parts[length(parts) - 1];
}

// eBPF 劫持的 53 端口请求要交给 dns 模块，远端配置来自电脑时可能没有这部分
function ensure_dns_hijack(x) {
	if (type(x.dns) == 'object' && x.dns.enable !== true)
		x.dns.enable = true;
	let taken = {};
	for (let e in [...arr(x.proxies), ...arr(x['proxy-groups'])])
		taken[obj(e).name] = true;
	let name = filter(arr(x.proxies), (p) => obj(p).type == 'dns')[0]?.name;
	if (name == null) {
		name = 'DNS_Hijack';
		for (let n = 2; taken[name]; n++)
			name = 'DNS_Hijack-' + n;
		x.proxies = [...arr(x.proxies), { name: name, type: 'dns' }];
	}
	let ruled = filter(arr(x.rules), (r) => type(r) == 'string' &&
		match(trim(r), /^DST-PORT[ \t]*,[ \t]*53[ \t]*,/) && rule_target(r) == name);
	if (!length(ruled))
		x.rules = ['DST-PORT,53,' + name, ...arr(x.rules)];
}

// 用远端的共用配置替换本机配置的共用部分，本机设置取自 local（没有本机配置时为空字符串）。
// 返回 { ok, content } 或 { ok:false, error }
function merge_shared(shared, local) {
	shared = normalize(shared);
	let want = parse(shared);
	if (!want)
		return fail('远端文件不是 YAML 格式的 mihomo 配置');
	if (!looks_shared(want))
		return fail('远端文件里没有订阅、节点、策略组或规则，不像 mihomo 配置');
	let dev = (trim(local ?? '') == '') ? {} : parse(local);
	if (!dev)
		return fail('本机配置有语法错误，请先在配置文件页修复');
	for (let k in LOCAL_KEYS)
		delete want[k];
	for (let k, v in dev)
		if (is_local(k))
			want[k] = v;
	merge_dns(want, dev);
	merge_tailscale(want, dev);
	each_provider(want, (it, dir) => {
		if (outside_home(it.path))
			it.path = './' + dir + '/' + base_name(it.path);
	});
	filter_bypass_sets(want);
	if (length(ebpf_listeners(want)))
		ensure_dns_hijack(want);
	let out = rewrite(shared, want, LOCAL_HEADER);
	return (out == null) ? fail('生成合并后的配置失败') : { ok: true, content: replace_mirror(out) };
}

export { LOCAL_KEYS, SHARE_HEADER, export_shared, merge_shared };
