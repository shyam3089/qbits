# Qbits 1.2.0 release readiness

<!-- qbits-release:start -->
Version: `1.2.0`; tag: `v1.2.0`; release date: pending.
<!-- qbits-release:end -->

Release decisions use evidence produced locally from the exact source and packed
artifacts. This checklist does not authorize commits, tags, pushes, publication, CI,
or deployment.

## Candidate scope

- Stage 7A standards-based HTML/SVG and build-time external HTML templates.
- Stage 7B reactive/advanced forms, including async validation and typed submission.
- Stage 7C nested SPA routing, guards, redirects, lazy routes, and navigation UI.
- QB-SEC-2026-001 remediation for form-visible HTTP reason-phrase/interceptor disclosure.
- Existing public package entry points, component identity, and supported syntax remain
  compatible. Legacy `:name` routes migrate to `<name>` or `<name:number>`.

See [release notes](../RELEASE_NOTES.md), [syntax](syntax.md), [security](security.md),
and [limitations](limitations.md) for detailed behavior and migration boundaries.

## Required preparation gate

- [ ] Start from a clean `main` worktree at the approved source revision.
- [ ] Confirm `qbits` and `create-qb` both prepare as 1.2.0 and `v1.2.0` does not exist.
- [ ] Confirm npm authentication and publish permission for both packages.
- [ ] Confirm SSH signing configuration and the signing key before any tag operation.
- [ ] Run sync, build, docs, package-content and source/artifact-identity checks.
- [ ] Run the packed direct-install workflow and unchanged Firefox first-render assertion.
- [ ] Run relevant framework regressions and the external security lab against the exact
  candidate tarball; record any skips and limitations.
- [ ] Record source revision, source state, package manifests, archive SHA-256 values,
  installed runtime SHA-256, and the security-lab report in one candidate manifest.
- [ ] Require every preflight/gate result to pass before publication can be enabled.

## Security review status

QB-SEC-2026-001 preserves trusted `HttpError` details while preventing server reason
phrases and untrusted interceptor diagnostics from reaching form-visible errors or DOM.
Automated Firefox and security-lab checks are regression evidence only. The owner waived
the project's independent-human-review requirement for this release. The waiver does not
constitute independent review, an audit, or security certification, and should remain
visible in release approval records.

## Publication safety decision pending

The historical script pushed `main` and `v1.2.0` before publishing two mutable package
directories. A failure could leave a pushed release with neither package, or publish only
`qbits` while `create-qb` failed. Re-running could also repack bytes different from those
tested during preparation.

Preparation is therefore isolated and non-publishing. The live publication path remains
disabled pending explicit approval to publish the two exact verified tarballs recorded in
the candidate manifest. After approval, the one-click release entry point should recheck
clean source identity, tag absence, npm authorization/permissions and signing, verify both
tarball hashes, publish in the approved order, verify registry bytes/metadata after each
step, and only then push/create release references according to the approved rollback plan.
No automatic rollback can make an npm version reusable after publication.

## Current machine blockers (2026-11-30)

- npm authentication is absent (`npm whoami` returns `ENEEDAUTH`), so current ownership,
  2FA and publish permission for both package names are unverified.
- SSH signing is not configured in the local Git configuration.
- Package versions remain 1.1.0 in the active worktree by design; preparation changes
  versions only inside its isolated candidate worktree.
- Publication sequencing and exact-tarball publication require owner approval before the
  live path is changed or enabled.

## Post-publication verification (not authorized by preparation)

- Verify registry versions, dist-tags, manifests, tarball hashes and provenance/signatures.
- Run the documented clean registry workflow: `mkdir myapp`, `cd myapp`,
  `npm install qbits`, `npm run dev`, then the Firefox first-render assertion.
- Verify `npm create qb myapp` resolves matching `create-qb@1.2.0` and `qbits@1.2.0`.
- Publish the release notes and retain the candidate manifest/security evidence.
