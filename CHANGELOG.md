# Changelog

## 1.2.0 - Unreleased

- Add Stage 7A standards-based HTML5/custom elements, reactive attributes and form
  properties, safe inline SVG namespaces, and build-time external `.html` templates.
- Add Stage 7B reactive and advanced forms with field/form metadata, bounded built-in
  and async validation, nested records and stable arrays, accessible errors, typed
  submission, safe 422 mapping, reset, cancellation, and dynamic cleanup.
- Add Stage 7C advanced SPA routing with nested layouts, typed path/query values,
  compiler-checked navigation, history and link interception, scroll/focus handling,
  synchronous and asynchronous guards, redirects, lazy routes, and loading/error UI.
- Remediate QB-SEC-2026-001: server-controlled HTTP reason phrases and untrusted
  interceptor diagnostics no longer reach form-visible failures or rendered DOM.
  Trusted `HttpError` response details and validated 422 field messages remain available.
- Preserve existing public compiler/runtime/Vite APIs, component identity, and prior
  `.qb` syntax. New syntax is additive except that legacy `:name` route parameters are
  rejected in favor of `<name>` or `<name:number>`.
- Canonicalize Windows cold-install fixture paths before starting Vite, preventing DOS
  8.3 aliases from being rejected by Vite's filesystem allow-list on first render.

## 1.1.0 - 2026-11-16

- Add opt-in browser code highlighting through `qbits/highlight`, backed by the
  shipped `source.qbits` TextMate grammar, with escaped/DOM-safe output, bounded
  input, lazy engine loading, and CSS-variable light/dark themes.
- Store configured HTTP auth/interceptor functions in a null-prototype registry so
  inherited names such as `constructor` cannot be mistaken for host-provided
  capabilities.
- Extend grammar, highlighting, external-package, security, npm and pnpm regression
  coverage without changing approved `.qb` syntax.

## 1.0.1 - 2026-11-08

- Add guarded Hello World setup for direct npm installs in new empty applications,
  reusing project templates and exclusively creating files without overwrites.
- Skip existing applications, transitive/linked/global contexts and ambiguous dependency
  trees. No nested package-manager commands or approval changes run from the hook.
- Supply Vite as an optional dependency so permitted hooks can create a usable dev script
  in one install, while retaining the existing compiler/runtime APIs and Vite peer range.
- Document that npm install-script approval policies, disabled hooks and omitted optional
  dependencies prevent the four-command flow; existing applications remain library installs.

## 1.0.0 - 2026-11-08

- Promote the verified `0.1.0-beta.2` baseline without new features, runtime changes
  or dependency updates; retain its three security/correctness fixes and stricter
  expression and `count` work-budget accounting.
- Freeze the documented supported public APIs under Semantic Versioning. Keep routing,
  compiler internals, generated-code ABI and mount-handle extensions explicitly experimental.
- Document Node.js 22+, ES modules, Vite `^6.4.5`, matching compiler/runtime versions,
  Firefox verification and the existing synchronous-transaction and platform limitations.
- Document and verify the default `npm create qb myapp` path and matching framework
  dependency version using locally installed candidate packages. Registry availability
  still requires separately authorized publication of both packages.
- Preserve Apache-2.0 notices and signed beta tags; preparation creates no tag or npm stage.

## 0.1.0-beta.2 - Unreleased

- Cancel staged list commits after their owning range is disposed, safely releasing
  prepared records, components, effects and DOM reservations without disabling the app.
- Reject mutations of computed lists in compiler validation and the runtime, preserving
  read-only derived values and consistent cached state after failed transactions.
- Charge recursive expression evaluation and every `count` input item against the shared
  `maxWorkPerOperation` budget, including nested components and synchronous transactions.
  Custom low ceilings may now reject workloads that previously escaped accounting;
  review those limits without relying on the former undercounting.
- Add focused compiler and Firefox regressions for disposal, cleanup, keyed identity,
  rollback, recovery and work ceilings; require exact expected rows in the seeded security test.
- Retain the frozen beta APIs, `.qb` syntax, default limit values and Apache-2.0 notices.

## 0.1.0-beta.1 - 2026-11-06

- Added typed components, props, state, computed values, keyed lists, lifecycle hooks,
  one default slot, shared reactive state, child events, and experimental routing.
- Added compiler graph limits, shared runtime budgets, transactional rollback, and
  identity-preserving keyed reconciliation.
- Added the `qb` CLI, Vite plugin, local onboarding, and npm/pnpm scaffolding flows.
- Froze the supported beta API, documented experimental surfaces and compatibility,
  and narrowed published files to public documentation and built library artifacts.
- Added deterministic compiler, runtime, Firefox, packaging, rename, and external-package coverage.
- Raised the minimum supported Vite version to `^6.4.5`, resolving
  `GHSA-8g5g-mxqh-grgj`; the updated lockfile audits with zero known vulnerabilities.
