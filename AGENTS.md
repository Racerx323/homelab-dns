# homelab-dns instructions

Preserve the fleet procedure, restart order and continuity rules below.
Read [Nebula-Sync instructions](nebula-sync/AGENTS.md) for installer changes.

## Validation and scope

Use the [repository hooks](.pre-commit-config.yaml) and
[validation workflow](.github/workflows/validation.yml) for required checks.
Add focused checks for changed behavior, regressions and safety boundaries.
Cover relevant error paths. Report pre-existing failures separately and
keep unrelated fixes out of scope. Preserve supported compatibility unless
a change is approved. Update affected documentation.

Keep workflow permissions minimal and secrets outside tracked files.
Review dependency changes and workflow failures. Local validation grants
no deployment or external review authority.

## PR instructions

- **Title format**: [&lt;project_name&gt;] &lt;Title&gt;
- **Description**: Provide a clear and concise description of the changes made in the PR.
- **Related Issues**: Link any related issues or pull requests.
- **Checklist**:
  - [ ] Code is well-tested
  - [ ] Documentation has been updated
  - [ ] Changes have been reviewed by at least one other person


## CodeRabbit reviews

Obtain explicit authorization for the review scope before sending content
to CodeRabbit. Network permission alone does not authorize disclosure.
CodeRabbit requires external network access. Run all `coderabbit review` commands with network escalation (`sandbox_permissions: "require_escalated"`). Request the reusable approval prefix `["coderabbit", "review"]`.

Do not wait for a sandboxed review to time out. If it stalls while connecting, rerun it immediately with network escalation.

## vexp - Context-Aware AI Coding <!-- vexp v3.3.0 -->

### Context strategy: call run_pipeline ONCE at task start
If the task already names the files/symbols to touch, SKIP vexp. Otherwise one
`run_pipeline({ "task": "..." })` returns ranked pivot files with line ranges and
blast radius. Do NOT open files one by one to find your way around - every extra
tool call costs a turn. Call it again ONLY when the task moves to a new area.
`get_skeleton` for files to understand, not edit. `verify_done` before calling a
multi-file task complete, then RUN the tests it names.

### Query shape (do this)
Anchor the task on real identifiers (ClassName, functionName) or file paths:
`run_pipeline({ "task": "fix JWT expiry in AuthService.validateToken" })`

vexp runs entirely on this machine, index in `.vexp/`;
`run_pipeline` transmits nothing to any external service.
On `status: "degraded"` or 0 pivots the index is still building - use your own tools.
For literal string sweeps use your native search - do NOT route text sweeps through vexp.
Repo SOURCE only: logs, dist/, node_modules/ and files outside the repo are NOT indexed.
<!-- /vexp -->

## Fleet DNS change entry point

- Route every fleet DNS addition, edit, deletion or other DNS change through
  [the fleet DNS change procedure](Unbound/docs/host-record-deployment.md).
- Application onboarding must link to that procedure and use the DNS owner's
  existing execution path. Do not create application-specific DNS orchestration.
- Select the appropriate owner implementation for non-record changes or unsupported
  record types. The entry point does not expand executable coverage or live authority.

## Unbound local-zone changes

- Unbound local-zone synchronization is not implemented. Deploy the reviewed
  file independently to each node with an atomic replacement; Caddy replication
  is a separate concern and is not a DNS-zone deployment prerequisite.
- After **any deployed change to Unbound local-zone configuration**, validate
  the effective configuration, fully restart Unbound, then fully restart Pi-hole
  DNS on the same node. This includes additions, edits, deletions and rollback
  restoration. Include both restarts in the reviewed scope; reloads alone or
  correct direct Unbound answers do not satisfy this requirement.
- Use `sudo systemctl restart unbound.service`, require healthy Unbound, then
  `sudo pihole restartdns` on the installed Pi-hole v5 nodes. For other versions,
  verify the supported full DNS-service restart command before use; cache-only
  or list-only reloads are insufficient.
- For HA, operate one node at a time, current non-VIP owner first, with the peer
  healthy and serving. Permit cluster-driven failover during the update under
  the reviewed convergence window. Before progressing require a healthy pair,
  coherent ownership of all four linked DNS/Proxy VIPs by one healthy node, healthy
  Caddy and exact IPv4/IPv6 DNS answers. PIHOLE_DUALSTACK moves DNS .55/::55
  and Proxy .56/::56 together; do not model independent DNS-only failover.
  Persistent split/duplicate/missing linked VIP ownership or loss of baseline DNS service
  stops progression. Do not force failover or modify Keepalived/Caddy as part of
  a record-only update. Finish with both node and VIP checks.
- Repository edits do not authorize live changes. Frozen historical bundles
  remain immutable; future bundles must include this atomic-write, two-restart
  and HA acceptance policy. See
  [host-record deployment](Unbound/docs/host-record-deployment.md).

- For this DNS rollout, do not build additional fixtures, stand-ins or simulated
  failover tests. Retain prior qualification and use brief live service/DNS/HTTPS
  checks in the separately approved execution scope. Caddy can move with the
  linked Keepalived group; its configuration and synchronization remain unchanged.

## DNS boot continuity

- Follow the workspace host-identity/operation-continuity rule: fresh admission
  captures each DNS node's current boot ID after host authentication, independently
  of historical expected IDs. Keep exact configuration and health checks.
- Bind admitted IDs into the existing paired-gate/dispatch evidence for all later
  phases. A reboot before admission is ordinary; an unexpected reboot after
  admission stops progression and requires reconciliation, including recovery safety.
- Qualify this behavior in the existing host-record test suite, without new platform
  fixtures or simulated failover. Do not implement the policy by dropping all boot
  checks, repinning a consumed bundle, or silently resetting continuity on resume.
