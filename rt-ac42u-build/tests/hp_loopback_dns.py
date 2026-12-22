#!/usr/bin/env python3
"""Loopback-only DNS behavioral test for Hiddify Core 6.1.1; no router or public DNS."""
import json, os, pathlib, socket, struct, subprocess, tempfile, threading, time
BIN=os.environ['HIDDIFY_CORE']

def udp_port():
    s=socket.socket(socket.AF_INET,socket.SOCK_DGRAM); s.bind(('127.0.0.1',0)); p=s.getsockname()[1]; s.close(); return p

def dns_query(host,qt):
    h=struct.pack('!HHHHHH',0x9234,0x0100,1,0,0,0)
    return h+b''.join(bytes([len(x)])+x.encode() for x in host.split('.'))+b'\0'+struct.pack('!HH',qt,1)

def parse_query(data):
    i=12; labels=[]
    while data[i]:
        n=data[i]; i+=1; labels.append(data[i:i+n].decode()); i+=n
    i+=1; qt,qc=struct.unpack('!HH',data[i:i+4]); return '.'.join(labels),qt,i+4

def serve(sock,stop,requests):
    sock.settimeout(.2)
    while not stop.is_set():
        try: data,addr=sock.recvfrom(4096)
        except socket.timeout: continue
        except OSError: break
        try:
            host,qt,end=parse_query(data); requests.append((host,qt))
            if host == 'www.gstatic.com':
                sock.sendto(data[:2]+struct.pack('!HHHHH',0x8183,1,0,0,0)+data[12:end],addr); continue
            https_rr=(b'\x00\x01\x00'+struct.pack('!HH',4,4)+socket.inet_aton('192.0.2.123')+struct.pack('!HH',6,16)+socket.inet_pton(socket.AF_INET6,'2001:db8::123'))
            payload={1:socket.inet_aton('192.0.2.123'),28:socket.inet_pton(socket.AF_INET6,'2001:db8::123'),65:https_rr}.get(qt)
            ans=(b'\xc0\x0c'+struct.pack('!HHIH',qt,1,60,len(payload))+payload) if payload else b''
            hdr=data[:2]+struct.pack('!HHHHH',0x8180,1,int(bool(ans)),0,0)
            sock.sendto(hdr+data[12:end]+ans,addr)
        except Exception as e: print('stub error',e)

def wait_ready(proc,port):
    """Base wait, then until the core has bound its UDP DNS inbound (slow under qemu-user)."""
    time.sleep(float(os.environ.get('HP_CORE_STARTUP_WAIT', '.6')))
    deadline=time.time()+float(os.environ.get('HP_CORE_READY_TIMEOUT', '30')); want=':%04X' % port
    while time.time()<deadline and proc.poll() is None:
        try:
            if any(want in line.split()[1] for f in ('/proc/net/udp','/proc/net/udp6') for line in open(f).read().splitlines()[1:]): return
        except OSError: return
        time.sleep(.2)

def ask(port,host,qt):
    with socket.socket(socket.AF_INET,socket.SOCK_DGRAM) as s:
        s.settimeout(3);s.sendto(dns_query(host,qt),('127.0.0.1',port));data=s.recv(4096)
    flags,qd,an,ns,ar=struct.unpack('!HHHHH',data[2:12]);return {'rcode':flags&15,'answer_count':an}

def trial(label,rules,queries,env_extra=None,expect_start_error=None,rule_sets=None):
    upstream=socket.socket(socket.AF_INET,socket.SOCK_DGRAM);upstream.bind(('127.0.0.1',0)); up=upstream.getsockname()[1]
    stop=threading.Event(); reqs=[]; t=threading.Thread(target=serve,args=(upstream,stop,reqs),daemon=True);t.start(); port=udp_port()
    config={'log':{'level':'debug'},'dns':{'servers':[{'type':'udp','tag':'test-dns','server':'127.0.0.1','server_port':up}],'rules':rules,'final':'test-dns','disable_cache':True},'inbounds':[{'type':'direct','tag':'dns-in','listen':'127.0.0.1','listen_port':port}], 'outbounds':[{'type':'direct','tag':'direct-out'}], 'route':{'rules':[{'inbound':'dns-in','action':'hijack-dns'}],'final':'direct-out','rule_set':rule_sets or []}}
    with tempfile.TemporaryDirectory() as d:
        p=pathlib.Path(d);(p/'config.json').write_text(json.dumps(config)); log=open(p/'log','w+')
        env=dict(os.environ);env.update(env_extra or {})
        proc=subprocess.Popen([BIN,'srun','-c',str(p/'config.json')],stdout=log,stderr=log,env=env)
        try:
            wait_ready(proc,port)
            if proc.poll() is not None:
                log.flush(); msg=(p/'log').read_text()
                if expect_start_error and expect_start_error in msg:
                    print(label,'expected startup rejection:',expect_start_error);return None,reqs
                raise RuntimeError(msg)
            if expect_start_error: raise RuntimeError('expected startup rejection did not happen')
            results=[(h,q,ask(port,h,q)) for h,q in queries]
            print(label,json.dumps({'answers':results,'upstream':reqs},ensure_ascii=False))
            return results,reqs
        finally:
            proc.terminate()
            try:proc.wait(timeout=4)
            except subprocess.TimeoutExpired:proc.kill();proc.wait()
            log.close();stop.set();upstream.close();t.join(timeout=.5)

queries=[('www.google.test',1),('www.google.test',28),('www.google.test',65),('other.test',28)]
route=lambda **kw: dict(action='route',server='test-dns',**kw)
if __name__=='__main__':
    a,_=trial('base',[route()],queries);assert [x[2]['answer_count'] for x in a]==[1,1,1,1]
    trial('strategy_ipv4_only_default',[route(domain_suffix=['google.test'],strategy='ipv4_only'),route()],queries,expect_start_error='ENABLE_DEPRECATED_LEGACY_DNS_RULE_STRATEGY')
    a,_=trial('strategy_ipv4_only_compat',[route(domain_suffix=['google.test'],strategy='ipv4_only'),route()],queries,env_extra={'ENABLE_DEPRECATED_LEGACY_DNS_RULE_STRATEGY':'true'});print('explicit AAAA under ipv4_only with compat:',a[1][2])
    a,_=trial('reject_aaaa',[{'domain_suffix':['google.test'],'query_type':[28],'action':'reject'},route()],queries);assert a[1][2]['rcode']==5 and a[3][2]['answer_count']==1
    a,_=trial('predefined_aaaa',[{'domain_suffix':['google.test'],'query_type':[28],'action':'predefined','rcode':'NOERROR'},route()],queries);assert a[1][2]=={'rcode':0,'answer_count':0} and a[0][2]['answer_count']==1 and a[2][2]['answer_count']==1 and a[3][2]['answer_count']==1
    a,_=trial('predefined_aaaa_https',[{'domain_suffix':['google.test'],'query_type':[28,65],'action':'predefined','rcode':'NOERROR'},route()],queries);assert a[1][2]['answer_count']==0 and a[2][2]['answer_count']==0 and a[3][2]['answer_count']==1
    a,_=trial('early_route_shadows_predefined',[route(domain_suffix=['google.test']),{'domain_suffix':['google.test'],'query_type':[28],'action':'predefined','rcode':'NOERROR'},route()],queries);assert a[1][2]['answer_count']==1
    logical={'type':'logical','mode':'and','rules':[{'domain_suffix':['google.test']},{'domain_suffix':['ads.google.test'],'invert':True},{'query_type':[28]}],'action':'predefined','rcode':'NOERROR'}
    qs=[('video.google.test',28),('ads.google.test',28),('other.test',28)]
    a,_=trial('logical_prior_rule_exclusion',[logical,route()],qs);assert [x[2]['answer_count'] for x in a]==[0,1,1]
    a,_=trial('explicit_list_precedes_logical',[route(domain_suffix=['video.google.test']),logical,route()],qs);assert [x[2]['answer_count'] for x in a]==[1,1,1]
    print('PASS: actual Core loopback DNS behavior, no router/device involved')
