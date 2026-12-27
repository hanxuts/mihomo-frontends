'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');

const root = path.join(__dirname, '../..');
const script = fs.readFileSync(path.join(root, 'desktop/override.js'), 'utf8');
const yaml = vm.createContext({});
vm.runInContext(fs.readFileSync(path.join(root, 'magisk/webui/bridge/vendor/yaml.min.js'), 'utf8'), yaml);

// 与 Clash Party 的执行方式一致：空沙箱里拼上 main(<JSON>)
function run(config, source = script) {
  return JSON.parse(JSON.stringify(vm.runInContext(`${source}\n;main(${JSON.stringify(config)})`, vm.createContext({})) ?? null));
}

test('内置模板：只去掉 eBPF 与 TUN，分流部分原样保留', () => {
  const text = fs.readFileSync(path.join(root, 'shared/template.yaml'), 'utf8').replace(/\r/g, '')
    .replace('    #@use', '    - A').replace('  #@providers', '  A: {<<: *p, url: "https://sub.example/a"}');
  const before = JSON.parse(JSON.stringify(yaml.YAML.parse(text, { merge: true, maxAliasCount: -1 })));
  assert.equal(before.listeners[0].type, 'ebpf');
  const after = run(before);
  assert.equal(after.listeners, undefined);
  assert.equal(after.tun, undefined);
  assert.equal(after.dns.listen, '127.0.0.1:1053');
  for (const key of ['proxy-providers', 'proxies', 'proxy-groups', 'rule-providers', 'rules', 'sniffer', 'profile']) {
    assert.deepEqual(after[key], before[key], key);
  }
  assert.deepEqual({ ...after.dns, listen: '' }, { ...before.dns, listen: '' });
});

test('保留普通入站，去掉透明代理入站与绑定网卡的设置', () => {
  const after = run({
    listeners: [{ type: 'tproxy', port: 1 }, { type: 'mixed', port: 2 }, { type: 'redir', port: 3 }, { type: 'tun' }],
    'tproxy-port': 7893, 'redir-port': 7892, 'routing-mark': 1, 'interface-name': 'eth1', iptables: { enable: true },
    tun: { enable: true, 'include-interface': ['br-lan'] }, 'mixed-port': 7890,
  });
  assert.deepEqual(after, { listeners: [{ type: 'mixed', port: 2 }], 'mixed-port': 7890 });
});

test('DNS 监听地址只收紧通配地址', () => {
  const listen = (value) => run({ dns: { listen: value } }).dns.listen;
  assert.equal(listen(':53'), '127.0.0.1:53');
  assert.equal(listen('[::]:1053'), '127.0.0.1:1053');
  assert.equal(listen('192.168.1.2:53'), '192.168.1.2:53');
});

const tailscale = () => ({
  proxies: [{ name: 'TS', type: 'tailscale', hostname: 'phone' }, { name: 'n', type: 'ss' }],
  'proxy-groups': [{ name: '内网', type: 'select', proxies: ['TS'] }, { name: 'g', type: 'select', proxies: ['TS', 'n'] }],
  rules: ['IP-CIDR,100.64.0.0/10,TS,no-resolve', 'DOMAIN,TS,g', 'AND,((NETWORK,UDP),(DST-PORT,41641)),TS', 'MATCH,g'],
  'sub-rules': { s: ['DOMAIN-SUFFIX,ts.net,TS'] },
});

test('默认去掉 Tailscale 出站：引用改成直连，Tailnet 绕过 TUN', () => {
  assert.deepEqual(run(tailscale()), {
    proxies: [{ name: 'n', type: 'ss' }],
    'proxy-groups': [{ name: '内网', type: 'select', proxies: ['DIRECT'] }, { name: 'g', type: 'select', proxies: ['n'] }],
    rules: ['IP-CIDR,100.64.0.0/10,DIRECT,no-resolve', 'DOMAIN,TS,g', 'AND,((NETWORK,UDP),(DST-PORT,41641)),DIRECT', 'MATCH,g'],
    'sub-rules': { s: ['DOMAIN-SUFFIX,ts.net,DIRECT'] },
    tun: { 'route-exclude-address': ['100.64.0.0/10', 'fd7a:115c:a1e0::/48'] },
  });
});

test('KEEP_TAILSCALE：保留出站，只去掉别的设备的名字', () => {
  const before = tailscale();
  const after = run(before, script.replace('KEEP_TAILSCALE = false', 'KEEP_TAILSCALE = true'));
  delete before.proxies[0].hostname;
  assert.deepEqual(after, before);
});

test('规则集里失效的 ghfast.top 换成可用镜像，其它地址不动', () => {
  const url = (value) => run({ 'rule-providers': { a: { url: value } } })['rule-providers'].a.url;
  assert.equal(url('https://ghfast.top/https://github.com/a/b.mrs'), 'https://gh-proxy.com/https://github.com/a/b.mrs');
  assert.equal(url('https://m.example/https://github.com/a/b.mrs'), 'https://m.example/https://github.com/a/b.mrs');
});

test('没有这些设置或内容为空时不报错', () => {
  assert.deepEqual(run({}), {});
  assert.deepEqual(run({ listeners: null, dns: null }), { listeners: null, dns: null });
  assert.equal(run(null), null);
});
