---
name: mana-gate
description: Write backend and frontend code that passes `mana gate` and `ManaLint` on the first run. Use before adding routes, raw SQL, Ash resources, sensitive fields or frontend HTTP calls in any Mana project.
---

# Mana Gate — verification rules for agents

`mana gate` is the project's pre-push compiler-judge. Never bypass it or disable checks; fix the code until all judges pass.

## 1. Explicit Route & Action Authorization
- Every Phoenix Router route outside `/healthz`, `/livez`, `/readyz` must either sit inside a mapped pipeline (`pipeline_auth:` in `config :app, :mana_gate`, e.g. `pipeline :public do end` + `pipe_through :public`) or carry explicit per-route `metadata:`:
  ```elixir
  get "/c/:slug", PublicCatalogController, :show, metadata: %{mana_auth: :public}
  get "/api/analytics/bi", AdminBiController, :show, metadata: %{mana_auth: :operator}

  pipeline :public do
  end

  scope "/" do
    pipe_through :public
    get "/f/:token", PublicFiadoController, :show
  end
  ```
  (Note: Phoenix 1.8 exposes `metadata:` and `pipe_through` to route introspection, while `private:` is runtime-only and `scope` does not propagate `metadata:` to child routes — use a mapped pipeline for scopes and `metadata: %{mana_auth: ...}` for individual routes.)
- Allowed `mana_auth` values: `:public`, `:authenticated`, `:operator`, `:webhook_signed`, `:dev_only`.
- Every Ash resource must include `authorizers: [Ash.Policy.Authorizer]` and declare explicit policies. Public Ash actions must declare `access do public :action, rate_limit: "..." end` (`Mana.Resource`).

## 2. Raw SQL Safety (`PREPARE` + Zero Interpolation)
- Prefer Ash queries, aggregates and atomic actions over raw SQL (`ManaLint.Check.DirectRepoOnResource`).
- Where raw SQL is required (analytics/BI), **never** use `#{...}` or `<>` inside SQL strings (`ManaLint.Check.RawSqlInterpolation`). Always use literal SQL with `$1, $2` bind parameters.
- `mix mana.gate` runs PostgreSQL `PREPARE` on every static SQL string against the migrated database so column/table renames fail immediately.

## 3. PII & Secrets Barrier
- Attributes matching credential/secret names (`password`, `hashed_password`, `secret`, `token`, `access_token`, `refresh_token`, `provider_token`, `api_key`, `private_key`, `webhook_secret`, `credit_card`, `cvv`) must be `sensitive?: true`, `public?: false`, and never listed in `privacy.export`.
- Never pass sensitive variables or fields to `Logger.*` or `PubSub`/`Endpoint` broadcasts (`ManaLint.Check.SensitiveDataExposure`). Log stable IDs or `byte_size/1` instead.

## 4. Cross-Repo Backend <-> Frontend Routes & Features
- Run `mana gate` before pushing. It exports `contract_manifest.json` from the compiled backend, checks every Flutter `dio.*` and Web `fetch(...)` API call against real backend routes/methods, and runs `mana features check`.
- When adding any new file under `features.toml` roots, register it in `features.toml`.
- When changing Ash resource attributes/identities/indexes, run `mix ash_postgres.generate_migrations` and verify with `mana gate --check-migrations`.
