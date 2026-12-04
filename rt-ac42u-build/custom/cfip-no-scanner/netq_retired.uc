/* v11.18.5: current-node website/egress measurements belong to HomeProxy.
 * Keep inert CLI aliases for old browser tabs; no API reads, probes or writes. */
const NETQ_PID = TMP + '/netq.pid';
function cmd_netq(){print('{"retired":true,"notice":"当前节点网络检测已移至 HomeProxy 页面"}\n');return 0;}
function cmd_netqrun(){print('当前节点网络检测已移至 HomeProxy；CF 优选只负责优选与 DNS/SNI 校验\n');return 0;}
function cmd_netqbg(){return cmd_netqrun();}
