# PR Chain Reconciliation

Objective: fix the known PR #17 quality gate and publish only reviewable, authorized changes while preserving the Ensambria infrastructure boundary.
Branch: `feature/pr-chain-reconciliation`; delivery: feature branch chain with a draft tracker and dependent child PRs, without merging or closing PR #16.
Checks: repository CI, including `cargo fmt --all -- --check`, `cargo clippy --locked --workspace --all-targets -- -D warnings`, and `cargo test --locked --workspace`.

## Specs

### S1 — Reconcile the authorized PR work

The user replied “hazlo” to the previously agreed scope: address PR #17's known CI failure, reconcile its 23 overlapping paths with `infra/reuse-shared-step-ca`, and prepare a reviewable feature-branch chain. Do not merge or close PR #16. Acceptance: preserve both existing PRs, keep unrelated work out of each slice, and verify every published commit.

### S2 — Respect the Ensambria infrastructure boundary

User instruction: “no me crees archivos yml ni docker lo que necesitamo es tener en cuenta que tenemos redis desplegado en una vm y estamos usando step-ca mas aws, la infraestructura esta desplegada gracias a Ensambria”.
Acceptance: do not add or publish Compose/deployment definitions for Ensambria-operated services. Exclude the conflicting infrastructure-consolidation commit and any other out-of-scope deployment assets from new PR slices.

### S3 — Use a reviewable chain

The user selected the feature-branch-chain strategy. Acceptance: a draft tracker and focused child PRs with explicit dependencies; do not fragment cohesive behavior to satisfy the 400-line review budget. The user authorized five Draft child PRs with explicit size-exception requests, pending acceptance.

### S4 — Keep tenant provider credentials out of AWS

User clarification (verbatim): “en aws sobre wompi es solo para lo de la plataforma para cobrarle a los tenant. pero las credenciales de los tenant de cada proveddro no ca dentro de aws”
Acceptance: AWS may hold Wompi credentials used by Payvia/platform to charge tenants; it must not hold payment-provider credentials owned by individual tenants. Exclude tenant Wompi account records and their provider credentials from AWS Secrets Manager.

## Tasks

- T1 — Fix PR #17 source-file limits and CI acceptance prerequisites; route: inline; status: done; risk: item 5 (CI environment configuration); commits: `1d524f5`, `52d98bf`, `410a0d8`, `5d7d207`, `2d34a45`, `1a10153`.
- T2 — Map PR #17 and infra-branch changes, resolve S2/S4 scope, and define slices; route: inline; status: done; risk: none; commit: none (read-only mapping).
- T3 — Create the feature tracker branch and Draft tracker PR; route: inline; status: done; risk: item 5 (branch/PR delivery); commit: `d7ef82a`; PR: #18.
- T4 — Slice shared NATS acceptance fixtures, restricted-identity recovery diagnostics, and CI provisioning; route: inline; status: done; risk: items 2, 4, and 5; size: 400 changed lines; commits: `5ca951d`, `d71334a`, `6c4a5e9`, `c470889`; PR: #19. Includes T11 and T14 because the shared fixture and recovery context signatures compile together; their status follows T4. Defer API-key/Phase 3 context changes to T15.
- T5 — Slice Pasarela startup/environment configuration; route: inline; status: done; risk: items 2 (secret handling) and 3 (configuration contract); size: 223; commit: `8d2eee2`; PR: #20.
- T6 — Slice platform URL validation with tests; route: inline; status: done; risk: items 2 (mTLS authentication) and 3 (configuration contract); size: 621; size-exception request authorized; commit: `52b90a4`; local-only, not published.
- T7 — Slice platform migration URL validation; route: inline; status: pending; risk: item 3 (configuration contract); size: 72.
- T8 — Slice BFF identity error contract and route call sites; route: inline; status: pending; risk: item 3 (public API contract); size: 398.
- T9 — Slice entitlements gRPC diagnostics and mapping; route: inline; status: pending; risk: item 3 (gRPC contract); size: 511; size-exception request authorized.
- T10 — Slice tenant-registry gRPC handlers; route: inline; status: pending; risk: item 3 (gRPC contract); size: 293.
- T11 — Slice tenant outbox delivery/recovery acceptance; route: inline; status: done, folded into T4 due to shared NATS recovery fixture; risk: item 4 (async delivery/concurrency); included in T4.
- T12 — Slice identity rate limits and Phase 2 acceptance; route: inline; status: pending; risk: item 2 (authentication/security); size: 340; includes the Redis ACL fixture helper and workflow/environment changes moved from T4.
- T13 — Slice platform event runtime changes; route: inline; status: pending; risk: item 4 (async ordering); size: 202.
- T14 — Slice identity outbox recovery acceptance; route: inline; status: done, folded into T4 due to shared NATS recovery fixture; risk: item 4 (async delivery/concurrency); included in T4.
- T15 — Slice catalog acceptance and Phase 3 documentation; route: inline; status: pending; risk: none; size: 364.
- T16 — Slice payment dependency acceptance helpers and tests; route: inline; status: pending; risk: none; size: 480; size-exception request authorized.
- T17 — Slice PostgreSQL payment dependency acceptance; route: inline; status: pending; risk: none (acceptance tests only); size: 256.
- T18 — Slice billing acceptance scenarios; route: inline; status: pending; risk: none; size: 206.
- T19 — Slice payment lifecycle/HTTP acceptance and Phase 4 matrix; route: inline; status: pending; risk: none (acceptance tests/documentation only); size: 255 excluding PR #16's 15 matrix lines.
- T20 — Slice gateway PostgreSQL/NATS Secrets Manager startup; route: inline; status: pending; risk: items 2, 3, and 5 (credentials, config, environment); size: 1,112 including generated lockfile; size-exception request authorized.
- T21 — Slice platform PostgreSQL/NATS Secrets Manager startup; route: inline; status: pending; risk: items 2, 3, and 5 (credentials, config, environment); size: 464; size-exception request authorized.
- T22 — Slice gateway Redis secret support and TLS paths; route: inline; status: pending; risk: items 2, 3, and 5; size: 122.
- T23 — Slice platform Redis secret support and TLS paths; route: inline; status: pending; risk: items 2, 3, and 5; size: 146.
- T24 — Slice platform PostgreSQL read/write pool routing; route: inline; status: pending; risk: item 3 (configuration contract); size: 281.
- T25 — Slice platform service-HMAC and migration-secret loading; route: inline; status: pending; risk: items 2 and 3 (credentials and config); size: 387.
- T26 — Reconcile credential ownership/status documentation with included code; route: inline; status: pending; risk: none; size: 67 before required edits.

## Log

- L1 — User instruction available in the resumed conversation: “hazlo”. The detailed authorization and selected chain strategy are retained in the session handoff.
- L2 — Existing evidence: PR #17's workflow fails the 400-line source-file gate for three Rust files; the infrastructure branch's `804c039` introduces Compose YAML and removes infrastructure trees, conflicting with S2. No PRs were modified or merged during discovery.
- L3 — T1 started: inspect the PR branch's source and quality workflow, then observe the file-limit failure before editing.
- L4 — After the line-limit fix, GitHub run `47080962864` passed the line-limit, formatting, and Clippy steps but failed in `identity_access_acceptance` because `PLATFORM_TEST_REDIS_ACL_ADMIN_URL` was absent. The workflow starts authenticated Redis but never sets that already-documented test variable.
- L5 — Added the test-only Redis ACL administrator URL to the existing CI job environment via `GITHUB_ENV`, derived from the run-scoped Redis password and masked before tests; no Compose or deployment files were changed.
- L6 — Independent review of commit `5d7d207` found no significant issues and parsed the workflow YAML. It did not run `cargo test --locked --workspace`; keep T1 in progress until GitHub CI verifies this exact commit.
- L7 — T2 started: map code-level dependencies among the overlapping application changes and select only changes compatible with S2; do not use or inspect remote credentials.
- L8 — GitHub Actions run `47083161571` verified YAML, formatting, Clippy, and the 400-line gate, but failed in `identity_access_acceptance` because the workflow did not configure the dedicated NATS E2E and recovery users required by the existing acceptance tests.
- L9 — User clarified: “en aws sobre wompi es solo para lo de la plataforma para cobrarle a los tenant. pero las credenciales de los tenant de cada proveddro no ca dentro de aws”. Update S4 and exclude tenant-owned provider credentials from AWS secret payloads.
- L10 — Independent review found the ephemeral CI JetStream also lacks the pre-provisioned `PAYVIA_PLATFORM_EVENTS_ACCEPTANCE` stream required by `event_fixture.rs`; provision it in CI without changing the shared staging stream or its authorization.
- L11 — GitHub Actions run `47085402372` passed on `1a101536aa075957aa843204bc45739b9ab8a79a`: Rust line limit, formatting, Clippy, workspace tests, billing usage/recovery measurements, tenant and platform frontend tests, both browser E2E suites, multi-replica realtime recovery, workflow YAML, and documentation checks. T1 is complete; no repository merge or deployment occurred.
- L12 — Normative-document review confirms `4bc4a2a` must not be included as-is: its gateway AWS payload requires tenant-associated `wompi_accounts`. Keep service-to-service HMAC keys separate from platform-owned Wompi billing credentials and tenant provider secrets; leave the current env-backed registry unchanged until an approved replacement exists. The intended `gateway_credentials` flow remains unimplemented and outside this task.
- L13 — Exhaustive PR #17 mapping confirms 133 paths, +7,241/−798; excluding infra, purge script, `.gitignore`, and production environment templates leaves 75 app/documentation paths, +3,715/−672, with PR #16's 15 matrix lines kept separate. Three cohesive units remain over 400 lines (URL validation 504, entitlements diagnostics 511, payment dependency support 480). The 23 branch overlaps include 11 excluded infra delete/modify paths; the allowed infra-branch changes still need exact mapping.
- L14 — Infra-branch mapping found app-owned units in commits `381da4a`, `e67eafc`, `59c7d48`, platform-only `4bc4a2a`, and `4fb4bfb`; exclude gateway `wompi_accounts`, deployment, observability-infrastructure, and Compose changes. Several allowed files overlap PR #17 but the branches meet only at `main`; reconcile rather than treating those changes as already applied. Platform AWS startup is 464 lines; gateway startup is 1,112 visible lines including generated lockfile (397 authored lines); documentation needs adjustment before inclusion.
- L15 — 2026-12-03: User authorized creating five Draft child PRs with explicit size-exception requests, pending acceptance, and no merge; PR #16 and PR #17 remain unchanged.
- L16 — 2026-12-03: User selected `all_application_work`: re-slice all application/documentation changes from PR #17 and add compatible application changes from `infra/reuse-shared-step-ca`, while preserving PR #16 and PR #17.
- L17 — Created draft tracker PR #18 from `feature/pr-chain-reconciliation` to `main`, commit `d7ef82a` (+73/−0). It is OPEN/Draft; it documents the scope and planned slices, with no source-code changes.
- L18 — Dependency inspection found T4's NATS fixture changes also change the tenant/identity recovery APIs and their scenario call sites. Fold T11 and T14 into T4 to keep the shared acceptance fixture compiling and behaviorally coherent; reserve the separate API-key/Phase 3 context edits for T15. The selected combined diff is estimated at 292 changed lines; async recovery raises T4's risk to item 4 plus CI item 5.
- L19 — Follow-up call-site inspection found the restricted E2E publisher identity also crosses `second_tenant_flow` and `second_tenant_isolation`; include both adapter call sites in T4. The revised estimate is 304 changed lines.
- L20 — A compile-only check exposed a missing `operator_redis_fixture` signature dependency: `environment_fixture` supplies a dedicated ACL administrator URL. Include the isolated restricted-user cleanup fixture in T4; T12 retains its rate-limit behavior. The revised estimate is 372 changed lines and the security risk includes item 2.
- L21 — T4's first CI run found relay-diagnostic and namespaced NATS ACL mismatches; follow-up runs found and fixed tenant retry-batch contamination and restoration of pending event schedules. Commit `c470889` passes CI run `47098284728` across Rust tests, frontends, browser/realtime acceptance, YAML and documentation checks; independent review and local formatting/compile/diff checks passed. T4, T11, and T14 are complete; PR #19 remains Draft and unmerged.
- L22 — T5 starts with a read-only review of the Pasarela roadmap, architecture and quality/observability rules, then the exact startup/configuration code. Preserve the S4 boundary: tenant-owned provider credentials must not be loaded from AWS; no source changes have been made for T5.
- L23 — 2026-12-03: Implemented T5 environment precedence/validation, staging/production mTLS enforcement, and NATS URL scheme normalization while preserving explicitly configured TLS. Added startup tests and updated the Pasarela README and `.env.example`; tenant-owned provider credentials remain outside AWS. Commit `8d2eee2` is PR #20, Draft, based on PR #19. Local format, Pasarela crate tests, and Clippy passed; the independent staging/mTLS probe passed; GitHub run `47110248378` passed its required checks (YAML validation skipped by change scope). T5 is complete; no merge performed.
- L24 — T6 started: platform URL validation with tests. The change remains scoped to platform configuration and its documented/tested contract; T7 migration URL validation remains separate.
- L25 — 2026-12-03: Independent review found that staging accepted certificate-only NATS mTLS configuration while the runtime selected certificate-only auth only for production. Updated the runtime to select certificate auth when mTLS is required and both credentials are absent, while preserving production certificate auth and configured username/password auth. Added one focused regression test (initial RED: unresolved helper; GREEN: passed). Platform config tests: 22 passed; platform-runtime tests: 18 passed; formatting, Clippy for both crates, and diff checks passed. Independent recheck pending; no commit or publication yet.
- L26 — 2026-12-03: Independent recheck resolved the staging NATS certificate-only finding. Final verification passed: `cargo fmt --all -- --check`; `cargo test --locked -p payvia-platform-core` (22 passed); `cargo test --locked --manifest-path bacekend-plataform/modules/platform_runtime/Cargo.toml --lib` (18 passed); Clippy for both affected crates with `-D warnings`; and `git diff --check`. Committed locally as `52b90a4`; no PR was created and no changes were published.
