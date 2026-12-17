# Application DNS order and resource-fetch regression

## Change and compatibility

The installer stages a generator change: explicit ranked domain-list DNS rules remain ahead of application rules; enabled application DNS rules follow UCI iteration order and run before bypass-mode generic geosite/evaluate DNS. Inline custom-domain application rules also participate in DNS. The latter is an intentional behavior change: for example, a custom blocked domain can now be rejected at DNS instead of only at the connection route. Existing route/outbound generation, UCI data, server definitions, network interfaces and the global IPv6 setting are not rewritten. Existing IPv4-only list entries keep their existing behavior.

IP-only rules, earlier special-purpose DNS rules, DNS caches, unmanaged client DNS and destination IP routing cannot in general be made equivalent to domain DNS matching. Application rules with overlapping domain sets still obey their configured order. Test on the intended configuration before deployment.

## Build preflight

`build.sh` runs `test-resource-fetch.py` and `test-app-dns-order.py`. The latter runs the actual shell transform against a minimal isolated fixture using BusyBox, checks idempotence, and rejects missing/duplicate/corrupt anchors. Set `UCODE` to an executable to additionally run the transformed fixture in a real ucode interpreter. The fetch test uses simulated wget failures and, when host wget exists, a truncated loopback HTTP response. This host wget test is not an OpenWrt wget-ssl device test.

## Integration regression on separately prepared stages

`test-installed-generator.py` takes two directories produced by the repository's actual `apply_ui_layer()` function: `HP_STAGE_DIR` from the candidate and `HP_BASELINE_STAGE_DIR` from the pinned baseline. Both stages are built from the same pinned upstream package tree. It also requires a host ucode executable and its library search path, and a test Hiddify core binary. Example:

```sh
HP_STAGE_DIR=/path/to/candidate-stage \
HP_BASELINE_STAGE_DIR=/path/to/baseline-stage \
UCODE=/path/to/ucode UCODE_LIB=/path/to/ucode-libraries \
HIDDIFY_CORE=/path/to/hiddify-core \
python3 rt-ac42u-build/tests/test-installed-generator.py
```

The harness uses fake UCI, ubus, digest and validation, isolates its resource/run paths in a temporary directory, and replaces remote rulesets and DNS servers with deterministic loopback fixtures. It compares generated route, outbounds and DNS server definitions, and runs the full generated DNS rule list against the test core. A QEMU wrapper may be used as `HIDDIFY_CORE`; `HP_CORE_STARTUP_WAIT=3` provides more startup time. These tests do not establish full firmware build success, live UCI/ubus behavior, real remote rule updates, stock versus forked-core equivalence, a real ARM router's networking, or sysupgrade behavior. Do not treat them as production-device validation.
