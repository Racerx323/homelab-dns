# Unbound deployment history

| Operation | Result | Annotated terminal tag | Definition commit |
| --- | --- | --- | --- |
| Nautobot host DNS, September 21, 2026 | Accepted; exact forward/reverse answers, per-node Pi-hole restarts verified | `nautobot-host-dns-20260921-accepted` | `7ce19330bd1949589c1584514c7795c3ae0d6c22` |

The tag preserves `manifests/terminal-bundle.tar.gz` and
`manifests/terminal-evidence.json`. The frozen bundle remains historical and is
not reusable authorization. Original remote backups remain retained.

## November 23, 2026 service alias withdrawal

W-348 removed one A/AAAA service alias through the fleet DNS procedure. Both
nodes accepted installed zone SHA-256
`2df1be44a9ea39a35df1e75db16d72a4138b4ab3048fdc7bcf58bd7ff1a959dc`.
The workstation resolver returned NXDOMAIN for the withdrawn name and retained
the monitoring dashboard's A and AAAA records.
