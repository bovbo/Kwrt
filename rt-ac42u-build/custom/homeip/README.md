# HomeIP Router

VPNGate-only router-side integration for Kwrt + XiaoHaiSly HomeProxy.

- VPS pairing, panel tokens, server exit switching and Windows-only desktop logic are excluded.
- VPNGate candidates are fetched from six public upstream/mirror sources.
- The 1.3 MiB embedded Windows seed.csv is omitted. Only the last successful CSV is cached under /etc/homeip.
- Imported nodes are native Hiddify Core OpenVPN client endpoints inside HomeProxy.
- Optional WARP fronting uses a native Hiddify Core MASQUE endpoint; no separate usque, OpenVPN or Mihomo executable is bundled.
- The helper is a one-shot Go CLI invoked by HomeProxy rpcd. It is not a resident daemon or HTTP server.
- Existing HomeProxy subscriptions remain unchanged.
