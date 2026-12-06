/* HP_NETQ_PATH_V1: loopback-only measurement inbounds, forced before all split rules.
 * Also forces hp-netq-direct DNS resolution onto china-dns / default-dns so domestic
 * checks never resolve overseas CDN IPs via proxy DNS. */
if (config.route && config.route.final && config.route.final != 'direct-out') {
 let used={},tags={};
 for (let i in config.inbounds || []) { used[i.listen_port]=true; tags[i.tag]=true; }
 if (!tags['hp-netq-direct'] && !tags['hp-netq-proxy']) {
  let port=5341;
  while (used[port] || used[port+1]) port+=2;
  config.inbounds=config.inbounds || [];
  push(config.inbounds,{type:'mixed',tag:'hp-netq-direct',listen:'127.0.0.1',listen_port:port});
  push(config.inbounds,{type:'mixed',tag:'hp-netq-proxy',listen:'127.0.0.1',listen_port:port+1});
  config.route.rules=[
   {inbound:'hp-netq-direct',action:'route',outbound:'direct-out'},
   {inbound:'hp-netq-proxy',action:'route',outbound:config.route.final},
   ...(config.route.rules || [])
  ];
  if (config.dns) {
   let has_cn=false;
   for (let s in config.dns.servers || []) if (s.tag == 'china-dns') has_cn=true;
   config.dns.rules=[
    {inbound:'hp-netq-direct',action:'route',server:has_cn?'china-dns':'default-dns'},
    ...(config.dns.rules || [])
   ];
  }
 }
}
