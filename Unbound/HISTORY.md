# Unbound deployment history

## December 22 Apprise proxy DNS

Accepted apprise-dns-20261222-v1. At 10:27–10:29 CST the approved runner verified the pair, applied .54 before .53 and passed both subsequent gates. Both hosts validated their expanded inputs and restarted Unbound then Pi-hole DNS. The gates observed all linked VIPs on .53. The new A and AAAA point to the proxy VIPs. Canonical reverse answers and public and local controls passed. Nautobot resolved both addresses and verified TLS as the service user. No recovery, Caddy change or sender activation.

Keep each original in /var/backups/apprise-dns-20261222-v1. DNS retains the private apprise-dns.iCnrjbZw package and five phase receipts through publication and authorized archival. The attempt is consumed. Use the accepted local-zone file for rebuilds.

## December 7 Nautobot proxy DNS publication

Both resolvers accepted the Nautobot A and AAAA records for the proxy VIPs.
The approved transaction updated .54 before .53 and passed all five phases.
The final paired gate verified the new answers, canonical proxy PTRs,
control records, services and linked VIP ownership. Both original fragments
remain in /var/backups/nautobot-dns-publication-20261207-v1 on their respective nodes.
The accepted fragment SHA-256 is `451d8494f03cb00d06652771ce4047f155f7448b8008a050178327daeb2c2ddc`.

## 2026-12-01 — Primary NTP IPv6 DNS correction completed

The [approved operation](/home/aaron/code/.local-evidence/homelab-dns/current/phase4-ntp-aaaa-20261201-v1/outcome.md) published the exact AAAA/PTR addition
on .54 then .53 with native validation and full Unbound/Pi-hole restarts. Paired
service, resolver, linked-VIP and ordinary workstation dual-stack DNS checks passed.
An intermediate generic dig failure converged within the approved bounded gate;
its query/cause remain unestablished and retained. Original zone bytes/metadata
remain in protected per-node backups; rollback was not needed or exercised.
Operation consumed. P4-W-023 is resolved; fresh Webmin/foundation continuation
and its acceptance remain separate. No Webmin startup or Kuma change occurred.

## 2026-12-01 — Primary NTP IPv6 DNS execution review sealed

Completed effective-configuration, per-node publication/recovery and resolver bindings
for [the DNS-owner review](/home/aaron/code/.local-evidence/homelab-dns/current/phase4-ntp-aaaa-20261201-v1/review.md). Thirteen archive members and four
tracked owner executables verify; 42 existing tests pass. Both installed parsers
accepted the full expanded candidate; six reverse node/VIP observations agree on
the absent PTR. Source retrieval succeeded and no longer blocks preparation.
The 90-minute proposal retains both full DNS restarts, paired linked-VIP health,
exact rollback and a separate downstream-cache hold. Sealed/unexecuted; execution
approval and live/consumer acceptance remain pending. No DNS writes/restarts,
Webmin startup or foundation replay occurred.

## 2026-12-01 — DNS effective configuration binding

Both DNS-node include graphs, protected metadata and installed binary identities were captured with the unchanged DNS-owner collector. Full expanded AAAA/PTR candidates passed both native Unbound parsers without target writes or restarts. Evidence: `phase4-ntp-aaaa-preparation-20261201-v1/effective-binding.json` in private DNS evidence. Review remains unsealed: exact remaining owner-command inspection was interrupted by tool-output compression markers; transaction/query/recovery assembly and provenance/integrity checks remain. No DNS execution authority was inferred.

## December 1, 2026 — NTP primary IPv6 record preparation

Read-only inspection confirmed both local-zone authorities lack the primary
NTP AAAA and ULA PTR. Both Pi-hole nodes and the dual-stack DNS VIP agree on
forward answers; service health and coherent linked VIP ownership passed.
A candidate adds only that AAAA/PTR pair against identical captured node bytes.
Both installed Unbound parsers accept the candidate and exact rollback fragment;
no file publication or restart occurred. The repository mirror also regained
the already-deployed ntpviz A/AAAA records that it had omitted. Effective include
binding, expanded validation and the owner execution seal remain preparation
work. Phase 4 P4-W-023 owns the acceptance follow-up.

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
