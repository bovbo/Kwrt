/* Local DNS answers intersect verified snapshots; probe each actual IP/SNI pair.
 * No pool fallback and no Cloudflare API reads. Socket-marked mcis is reused. */
const DOMAIN_MON = TMP + '/domain-monitor-sni-v1.json';
function domain_valid(name) {
	if (type(name) != 'string' || length(name) > 253 || index(name,'.') < 0) return false;
	for (let label in split(name,'.')) if (!match(label,/^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$/i)) return false;
	return true;
}
function domain_answers(text) {
	let out=[], answer=false;
	for (let line in split(text || '', '\n')) {
		if (match(line,/^\s*(Name:|Non-authoritative answer:)/i)) answer=true;
		if (!answer) continue;
		let m=match(line,/^[[:space:]]*Address([[:space:]]+[0-9]+)?:[[:space:]]*([^[:space:]#]+)/i);
		if (m && latency_ip_valid(m[2]) && index(out,m[2])<0) push(out,m[2]);
	}
	return out;
}
function domain_read() {
	let j={};try{j=json(readfile(DOMAIN_MON)||'{}');}catch(e){}
	return type(j)=='object' && j.policy=='sni-trace-v1' ? j : {policy:'sni-trace-v1',mode:'dns',hosts:[],domains:[],rows:[]};
}
function domain_write(j) {
	j.policy='sni-trace-v1';
	if(writefile(DOMAIN_MON+'.new',sprintf('%J',j)))rename(DOMAIN_MON+'.new',DOMAIN_MON);
}
function domain_notice(text,rc) {
	let j=domain_read();j.notice=text;j.notice_time=time();domain_write(j);print(text+'\n');return rc;
}
function domain_targets(domains,C) {
	let out=[],seen={};
	for(let d in domains) {
		if(!d.checked || time()-d.checked>180)continue;
		for(let ip in d.verified||[]) {
			if(!latency_ip_valid(ip) || (index(ip,':')>=0?C.use_v6:C.use_v4)!='1')continue;
			if(!seen[ip]){seen[ip]=true;push(out,ip);}
		}
	}
	return out;
}
function domain_config_key(C) {
    let names=[],sets=[],last={};
    for(let A in loadaccts(C))for(let name in acct_names(A))if(domain_valid(name) && index(names,name)<0)push(names,name);
    try{last=json(readfile(DIR+'/last.json')||'{}');}catch(e){}
    for(let d in last.dns||[])if(index(names,d.name)>=0)push(sets,{name:d.name,ok:d.ok,vts:d.vts,v4:d.v4,v6:d.v6});
    return sprintf('%J',{names:names,hosts:C.probe_all||[],host:C.probe_host,v4:C.use_v4,v6:C.use_v6,sets:sets});
}
function cmd_domainrun() {
	mkdirs();
	if(pidalive(readpid()))return domain_notice('优选运行中，域名监测暂停；不复用扫描样本冒充在用状态',0);
	let C=loadcfg(),old=domain_read(),started=time(),hosts=[],config_key=domain_config_key(C);
    if(old.config_key!=config_key)old={};
	for(let host in C.probe_all||[])if(domain_valid(host) && index(hosts,host)<0)push(hosts,host);
	if(!length(hosts) && domain_valid(C.probe_host))push(hosts,C.probe_host);
	if(!length(hosts))return domain_notice('未填写实际节点 SNI/Host；不偷偷改用官方域名，请先保存参数',1);
	if(old.requested && time()-old.requested<60)return domain_notice('域名监测每 60 秒至多一批',0);
	let load=sysload(200);
	if(mem_tight(load,min2(85,bnum(C.load_limit,50,99,93))) || load.cpu>90)return domain_notice('资源紧张，本批监测跳过；保留样本原时间',0);
	let names=[],snapshot={},saved={};
	for(let A in loadaccts(C))for(let name in acct_names(A))if(domain_valid(name) && index(names,name)<0)push(names,name);
	let last={};try{last=json(readfile(DIR+'/last.json')||'{}');}catch(e){}
	/* Last successfully read back DNS sets; ok=false/legacy unknown never qualify. */
	for(let d in last.dns||[])if(domain_valid(d.name))snapshot[d.name]=d;
	for(let d in old.domains||[])if(index(names,d.name)>=0)saved[d.name]=d;
	let j={config_key:config_key,policy:'sni-trace-v1',mode:'dns',hosts:hosts,started:started,requested:started,running:true,
		updated:started,domains:[],rows:[],cursor:old.cursor||0,dns_cursor:old.dns_cursor||0,stage:'读取本机解析器的 DNS 答案'};
	j.domains=filter(old.domains||[],(d)=>index(names,d.name)>=0);
	j.rows=filter(old.rows||[],(r)=>index(hosts,r.host)>=0);
	domain_write(j);
	let cursor=length(names)?int(old.dns_cursor||0)%length(names):0;
	for(let i=0;i<min2(4,length(names));i++) {
		let name=names[(cursor+i)%length(names)],f=TMP+'/domain-lookup.txt';unlink(f);
		let rc=system('nslookup '+sq(name)+' >'+sq(f)+' 2>/dev/null',2000);
		let answers=rc==0?domain_answers(readfile(f)):[],d=snapshot[name],known=d && d.ok===true;
		let written=[];if(known)for(let fam in ['v4','v6'])for(let ip in d[fam]||[])if(latency_ip_valid(ip) && index(written,ip)<0)push(written,ip);
		/* No stale DNS or previous passing latency on failed resolution. */
		saved[name]={name:name,checked:time(),dns_ok:rc==0 && length(answers)>0,addresses:answers,
			written:written,verified:filter(answers,(ip)=>index(written,ip)>=0),snapshot_ok:!!known,snapshot_ts:known?d.vts:null,
			reason:rc!=0?'DNS 查询失败/超时':!length(answers)?'无可解析的 A/AAAA 答案':!known?'没有成功校验的 DNS 写入快照，不探测候选池':'实时解析 ∩ 成功写入快照；随后逐 IP/SNI 严格 trace，不验证 WS 业务'};
		unlink(f);
	}
	j.dns_cursor=length(names)?(cursor+min2(4,length(names)))%length(names):0;
	j.domain_total=length(names);
	j.domains=[];
	for(let name in names){
        let d=saved[name]||{name:name,addresses:[],reason:'等待轮到 DNS 查询'},snap=snapshot[name];
        d.snapshot_ok=!!(snap && snap.ok===true);d.written=[];
        if(d.snapshot_ok)for(let fam in ['v4','v6'])for(let ip in snap[fam]||[])if(latency_ip_valid(ip) && index(d.written,ip)<0)push(d.written,ip);
        d.verified=filter(d.addresses||[],(ip)=>index(d.written,ip)>=0);push(j.domains,d);
    }
	let ips=domain_targets(j.domains,C),pairs=[],batch=[];
    for(let ip in ips)for(let host in hosts)push(pairs,{ip:ip,host:host});
    let cur=length(pairs)?int(old.cursor||0)%length(pairs):0;
    for(let i=0;i<min2(8,length(pairs));i++)push(batch,pairs[(cur+i)%length(pairs)]);
    j.cursor=length(pairs)?(cur+length(batch))%length(pairs):0;j.target_total=length(ips);j.pair_total=length(pairs);
    j.rows=filter(old.rows||[],(r)=>index(ips,r.ip)>=0 && index(hosts,r.host)>=0);
	let rc=0,ready=length(batch)>0;
	if(ready && (!mcis_info().neo || !match(C.mark||'',/^(0x[0-9a-fA-F]+|[0-9]+)$/) || match(C.mark||'',/^(0x0+|0+)$/))) {j.notice='mcis 或非零标记不可用，未发起 HTTPS';ready=false;}
	if(ready && (!stat('/usr/bin/cfip-bypass') || system(sq('/usr/bin/cfip-bypass')+' '+sq(C.mark)+' >/dev/null 2>&1',2000)!=0)){j.notice='标记放行失败，拒绝可能经过代理的 HTTPS';ready=false;}
	let check=TMP+'/domain-mark.txt';
	if(ready){
		let mc=system('CFIP_MARK='+sq(C.mark)+' '+sq(BIN)+' -check-mark-socket >'+sq(check)+' 2>&1',2000),text=readfile(check)||'';
		if(mc!=0 || index(text,'失败')>=0 || !length(trim(text))){j.notice='SO_MARK 自检失败，未发起 HTTPS';ready=false;}unlink(check);
	}
    if(ready){
        let deadline=time()+12,results={};
        j.stage='固定 DNS 在用 IP × 实际 SNI/Host：TLS + /cdn-cgi/trace';domain_write(j);
        for(let host in hosts){
            let targets=filter(batch,(p)=>p.host==host);
            if(!length(targets) || time()>=deadline)continue;
            let file=TMP+'/domain.cidr',out=TMP+'/domain.csv',err=TMP+'/domain.err';unlink(out);
            writefile(file,join('\n',map(targets,(p)=>p.ip+(index(p.ip,':')>=0?'/128':'/32')))+'\n');
            let status=system('CFIP_MARK='+sq(C.mark)+' GOMAXPROCS=1 GOGC=50 exec '+sq(BIN)+' -cidr-file '+sq(file)+
                ' -concurrency 2 -budget '+length(targets)+' -rounds 1 -timeout 2s -top 16 -download-top 0 -strict -host '+sq(host)+' -out csv -out-file '+sq(out)+' >/dev/null 2>'+sq(err),int(min2(12000,(deadline-time())*1000)));
            if(status!=0)rc=status;
            for(let r in readcsv(out))if(length(filter(targets,(p)=>p.ip==r.ip)))results[r.ip+'|'+host]=r;
            unlink(file);unlink(out);unlink(err);
        }
        j.rows=filter(j.rows,(r)=>!length(filter(batch,(p)=>p.ip==r.ip && p.host==r.host)));
        for(let p in batch){
            let r=results[p.ip+'|'+p.host],pass=r && r.ok=='true',ms=r?fnum(r.score_ms,-1):-1;
            push(j.rows,{ip:p.ip,fam:index(p.ip,':')>=0?'v6':'v4',host:p.host,checked:time(),
                state:pass?'pass':r?'failed':'unknown',ms:pass && ms>=0?ms:null,colo:r?r.colo:null,
                tcp_ms:r?fnum(r.connect_ms,-1):null,tls_ms:r?fnum(r.tls_ms,-1):null,
                reason:pass?'此 IP/SNI 的 TLS + trace 通过；不代表 WS/代理业务通过':r?'此 IP/SNI 的严格 trace 未通过':'未返回完整样本/时间预算结束，不推断离线'});
        }
    }
	j.running=false;j.finished=time();j.updated=time();j.stage='本批结束；逐 IP/SNI 样本，不将部分域名通过冒充全部通过';
	if(!length(names))j.notice='尚未配置优选域名';
	else if(!length(ips))j.notice='暂无近期 DNS 答案与成功写入快照的交集；不回退候选池';
	domain_write(j);print('域名监测结束；真实节点 SNI 的 TLS + trace，不发 WS、不写 DNS、不主动读写 KV\n');return rc;
}
function cmd_domainlive() {
	let j=domain_read();
    if(j.config_key!=domain_config_key(loadcfg()))j={policy:'sni-trace-v1',domains:[],rows:[],hosts:[],notice:'配置或 DNS 写入快照已改变，请重新监测；旧结果不冒充当前状态'};
    j.now=time();
	if(j.running && time()-(j.requested||0)>45){j.running=false;j.notice='上批监测中断，保留原样本时间，不推断在线';}
	print(sprintf('%J',j)+'\n');return 0;
}
