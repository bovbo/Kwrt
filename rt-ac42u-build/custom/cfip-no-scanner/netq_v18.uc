/* Public connectivity checks: no account credentials, custom Worker or KV.
 * 204 providers are tested individually; never relabel one provider as another.
 * Explicit proxy transport is disabled; scoped marking must succeed first. */
const NETQ = TMP + '/netq.json';
const NETQ_PID = TMP + '/netq.pid';
const NETQ_CN = [['baidu', '百度', 'https://www.baidu.com/', 200], ['tencent', '腾讯 QQ', 'https://www.qq.com/', 200],
	['taobao', '淘宝', 'https://www.taobao.com/', 200], ['jd', '京东', 'https://www.jd.com/', 200]];
const NETQ_FG = [['youtube', 'YouTube', 'https://www.youtube.com/generate_204', 204],
	['googlevideo', 'Googlevideo', 'https://www.googlevideo.com/generate_204', 204],
	['cloudflare', 'Cloudflare', 'https://cp.cloudflare.com/generate_204', 204],
	['google', 'Google（Gstatic）', 'https://www.gstatic.com/generate_204', 204]];
function netq_median(a) {
	if (!length(a)) return null;
	let s = sort(a, (x, y) => x - y), n = length(s);
	return n % 2 ? s[(n - 1) / 2] : int((s[n / 2 - 1] + s[n / 2]) / 2);
}
function netq_rows(dir, list, via) {
	let out = [];
	for (let t in list) {
		let ms = [], n = 0, ok = 0, lastcode = 0, lastrc = -1, body = 0;
		for (let ln in split(readfile(dir + '/' + t[0]) || '', '\n')) {
			let m = match(trim(ln), /^(-?[0-9]+) ([0-9]{3}) ([0-9.]+) ([0-9.]+)$/);
			if (!m) continue;
			n++; lastrc = int(m[1]); lastcode = int(m[2]); body = fnum(m[4], -1);
			let duration = fnum(m[3], -1);
			if (lastrc == 0 && lastcode == t[3] && duration >= 0 && (t[3] != 204 || body == 0)) {
				ok++; push(ms, int(duration * 1000 + 0.5));
			}
		}
		let state = ok > 0 ? 'pass' : !n ? 'unknown' : lastrc == 28 ? 'timeout' : lastrc == 0 ? 'http' : 'failed';
		push(out, { id: t[0], name: t[1], url: t[2], expected: t[3], via: via, n: n, ok: ok,
			loss: n ? int((n - ok) * 100 / n) : null, ms: netq_median(ms), state: state, status: lastcode, rc: lastrc,
			checked: n ? time() : null, reason: state == 'pass' ? (t[3] == 204 ? 'GET 204 无正文；完整请求耗时，含 DNS/TCP/TLS' : '国内站点 GET 200；完整请求耗时，非 204 探针') :
				state == 'http' ? '实际 HTTP ' + lastcode + '，预期 ' + t[3] + (t[3] == 204 && body != 0 ? ' 且应无正文' : '') :
				state == 'timeout' ? '请求超过 2 秒' : state == 'unknown' ? '未取得完整样本，不判定在线或离线' : 'curl 失败，退出码 ' + lastrc });
	}
	return out;
}
function netq_trace(txt) {
	let o = {};
	for (let ln in split(txt || '', '\n')) { let kv = split(trim(ln), '='); if (length(kv) == 2 && match(kv[0], /^(ip|loc|colo)$/)) o[kv[0]] = trim(kv[1]); }
	return o;
}
function cmd_netqrun() {
    mkdirs();
    if(pidalive(readpid())){print('优选运行中，出口参考暂停\n');return 0;}
    let last=stat(NETQ);if(last && time()-last.mtime<60){print('60 秒内不重复检测\n');return 0;}
    let C=loadcfg(),load=sysload(200);
    if(mem_tight(load,min2(85,bnum(C.load_limit,50,99,93))) || load.cpu>90)return 0;
    let previous={};try{previous=json(readfile(NETQ)||'{}');}catch(e){}
    if(previous.schema!=3)previous={};
    writefile(NETQ_PID,readlink('/proc/self'));
    let dir=TMP+'/netq.d',cursor=int(previous.cursor||0)%4,chosen=[],cn=[],fg=[];
    for(let list in [NETQ_CN,NETQ_FG])for(let i=0;i<2;i++)push(chosen,list[(cursor+i)%4]);
    let mark=C.mark||'';
    /* No outbound requests unless scoped marking and existing bypass succeed.
     * Never honor legacy 'proxy' arguments. The fixed source-port range belongs
     * to this bounded helper, not every process or the whole destination IP. */
    let script=[
        'D='+sq(dir), 'mkdir -p "$D"', 'PIDS=""', 'T=cfip_public_$$',
        'cleanup() { trap - EXIT INT TERM; [ -z "$PIDS" ] || kill $PIDS 2>/dev/null || :; wait 2>/dev/null || :; nft delete table inet "$T" >/dev/null 2>&1 || :; }',
        'trap cleanup EXIT', "trap 'exit 130' INT", "trap 'exit 143' TERM",
        'command -v nft >/dev/null 2>&1 || exit 21',
        '/usr/bin/cfip-bypass '+sq(mark)+' >/dev/null 2>&1 || exit 22',
        'base=$((40000 + ($$ % 200) * 32)); last=$((base + 31))',
        'nft -f - <<EOF || exit 23',
        'add table inet $T',
        'add chain inet $T output { type route hook output priority -301; policy accept; }',
        'add rule inet $T output tcp dport 443 tcp sport $base-$last meta mark set '+mark,
        'EOF',
        'probe() { id=$1; url=$2; i=0; : > "$D/$id"; while [ $i -lt 2 ]; do',
        'r=$(curl -q --silent --proto "=https" --request GET --output /dev/null --max-filesize 1048576 --connect-timeout 1 --max-time 2 --retry 0 --proxy "" --noproxy "*" --local-port "$base-$last" --write-out \'%{http_code} %{time_total} %{size_download}\' "$url" 2>/dev/null); rc=$?',
        'printf "%s %s\\n" "$rc" "$r" >> "$D/$id"; i=$((i+1)); done; }'
    ];
    let valid=match(mark,/^(0x[0-9a-fA-F]+|[0-9]+)$/) && !match(mark,/^(0x0+|0+)$/);
    for(let t in chosen){unlink(dir+'/'+t[0]);push(script,'probe '+sq(t[0])+' '+sq(t[2])+' & PIDS="$PIDS $!"');}
    push(script,'wait; PIDS=""');
    let sf=TMP+'/netq.sh';writefile(sf,join('\n',script)+'\n');
    let rc=valid?system('exec sh '+sq(sf)+' >/dev/null 2>&1',10000):24;
    for(let list in [NETQ_CN,NETQ_FG])for(let t in list){
        let isnew=length(filter(chosen,(x)=>x[0]==t[0]))>0,old=null;
        for(let group in [previous.direct||[],previous.proxy||[]])for(let r in group)if(r.id==t[0])old=r;
        let r=isnew?netq_rows(dir,[t],'marked-system')[0]:old||{id:t[0],name:t[1],url:t[2],expected:t[3],state:'unknown',ms:null,n:0,ok:0,checked:null,reason:'等待轮询'};
        let history=old?old.history||[]:[];
        if(isnew && r.n>0){
            for(let ln in split(readfile(dir+'/'+t[0])||'','\n')){
                let m=match(trim(ln),/^(-?[0-9]+) ([0-9]{3}) ([0-9.]+) ([0-9.]+)$/);
                if(m){let pass=int(m[1])==0 && int(m[2])==t[3] && fnum(m[3],-1)>=0 && (t[3]!=204 || fnum(m[4],-1)==0);
                    push(history,{state:pass?'pass':'failed',ms:pass?int(fnum(m[3],0)*1000):null,checked:time()});}
            }
        }
        r.history=slice(history,-8);
        if(isnew && rc!=0 && !r.n)r.reason='安全放行不可用或检测中断，本批未取得样本';
        push(list==NETQ_CN?cn:fg,r);unlink(dir+'/'+t[0]);
    }
    writefile(NETQ+'.tmp',sprintf('%J',{schema:3,ts:time(),now:time(),ver:VERSION,cursor:(cursor+2)%4,
        via_proxy:false,direct:cn,proxy:fg,exit:{},proxy_ok:false,route:'scoped-mark',rc:rc,
        notice:rc?'放行失败或检测中断；不自动退回代理':'出口参考：与优选域名/IP 检测独立，不代表节点业务'}));
    rename(NETQ+'.tmp',NETQ);unlink(sf);unlink(NETQ_PID);system('rmdir '+sq(dir)+' 2>/dev/null');return rc;
}
function cmd_netqbg() {
    mkdirs();if(pidalive(readpid())){print('优选运行中，稍后再检测\n');return 0;}
    system(sq(SELF)+' netqrun >/dev/null 2>&1 &');print('已请求分批公共网站出口参考；禁用显式代理，60 秒限频\n');return 0;
}
function cmd_netq() {
    let j={};try{j=json(readfile(NETQ)||'{}');}catch(e){}
    if(type(j)!='object' || j.schema!=3)j={};
    let pid=trim(readfile(NETQ_PID)||''),st=stat(NETQ_PID);
    j.running=!!(pid && pidalive(pid) && st && time()-st.mtime<20);j.now=time();print(sprintf('%J',j)+'\n');return 0;
}
