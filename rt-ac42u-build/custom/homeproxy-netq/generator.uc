/* HP_NETQ_PATH_V1: loopback-only measurement inbounds, forced before all split rules.
 * Does not edit UCI, existing nodes, subscriptions, or the user's rule list. */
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
 }
}
