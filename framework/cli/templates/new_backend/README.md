# __name__

The backend of an app built with [Mana](https://github.com/lucasrgt/mana): an
Ash backend in `backend/` and Mana itself as a git submodule in `mana/`. The
frontend lives elsewhere and talks to it over HTTP (JSON:API under `/api`,
the session under `/auth`); `contract/api.json` is the OpenAPI contract to
generate its client from.

It starts as a list of notes, enough to show every layer working: the `Note`
resource with a `complete` verb, and a Moment, an empty list, checked in the
database.

## Requirements

Docker (the backend and its database run in containers) and git.
`mana/framework/cli/mana doctor` names whatever is missing.

## Every day

```sh
git submodule update --init            # after cloning

# The backend against a Moments sandbox, kept open in another terminal
mana/framework/moments/moments up notes-empty --backend-only --project backend
mana/framework/moments/moments down --project backend
mana/framework/moments/moments sync --project backend   # after changing Moments

export MANA_MOMENTS_INSTANCE=$PWD/backend/moments/.backend/instance.json
mana/framework/cli/mana lab test       # ExUnit
mana/framework/cli/mana lab mix ash.codegen <name>   # a migration after changing resources

# The OpenAPI contract, after changing the backend's resources or routes
mana/framework/cli/mana mix backend contracts.export __Name__.Notes /api ../contract/api.json __Name__Web.OpenApi

# What Mana already offers, and where each file belongs
mana/framework/cli/mana capabilities <topic>
mana/framework/cli/mana doctor
```

## Where things go

| Path | What it is |
| --- | --- |
| `backend/lib/__name__/notes.ex` | the domain and its resource; replace it with yours |
| `backend/lib/__name__/moments.ex` | the Moments: backend recipes and what each situation must hold |
| `backend/lib/__name___web/` | endpoint, router (health, recipes, JSON:API), CORS, contract |
| `backend/moments/backend.json` | how Moments start the backend (`mana lab`) and its database |
| `contract/api.json` | the OpenAPI contract; never edit by hand |
| `mana/` | the framework, pinned to a commit; update it with `git -C mana checkout <commit>` |
