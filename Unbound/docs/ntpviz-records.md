# ntpviz DNS candidate

Approved design: `ntpviz.local.theama.co` names J1-SVMF directly at
`10.1.3.83` and `fd36:5aa8:6971:1::83`. The [candidate delta](../configs/candidates/ntpviz-local-zone.conf)
has two records, TTL 300. It is not an effective include or a live-state claim.
Canonical reverse records remain `svmf.local.theama.co`; no PTR change is proposed.

Use the [fleet DNS change procedure](host-record-deployment.md) and its existing
apply/verify/dispatch implementations. Reconcile current paired baselines before
assembling the exact candidate; preserve unrelated records. An existing identical
answer is an adoption decision, not permission to duplicate it. Conflicting
answers or ownership stop progression. Do not copy an old NTP bundle.

The coordinated execution review must include both nodes, atomic publication,
effective native validation, full Unbound then Pi-hole restart on each node,
current non-VIP owner first, and linked DNS/Proxy VIP continuity. Recovery restores
each exact pre-change file and repeats both full restarts and paired checks.
No Caddy/Keepalived configuration, listener or forced-failover change is included.

Require direct Unbound, both Pi-hole nodes, VIPs and the operator's normal resolver
to return the exact two answer sets. Then verify ordinary-name trusted HTTPS,
HTML/PNG and browser use over both families. Explicit address resolution or a
hosts-file override cannot close ordinary-name acceptance. Publishing the name
follows successful private site admission; DNS acceptance alone does not qualify
rendering, monitoring or the dashboard's 24-hour scheduled window.

The Kuma Pi Webmin installation was retracted and purged, as confirmed by Aaron.
Do not publish or restore `webmin-j2-svpi3bmf.local.theama.co`. The November 23
accepted transaction predates that correction. Verify the expected post-retraction
zone on both nodes and require NXDOMAIN for that alias before applying the
ntpviz delta. A mismatch is an admission stop, not permission to reinstall the
retired record. Preserve all other admitted records during update and recovery.
