# Honu

[![Hex.pm](https://img.shields.io/hexpm/v/honu)](https://hex.pm/packages/honu) [![Documentation](https://img.shields.io/badge/documentation-gray)](https://hexdocs.pm/honu/) [![Build Status](https://github.com/elixir-honu/honu/workflows/CI/badge.svg)](https://github.com/elixir-honu/honu/actions)

https://en.wikipedia.org/wiki/Green_sea_turtle#Etymology

**Honu is a file attachment library for Ecto**

## Installation

The package can be installed by adding `:honu` to your list of dependencies in `mix.exs`:

```elixir
def deps do
  [
    {:honu, "~> 0.5.0"}
  ]
end
```

Follow the [installation guide](guides/installation.md) to set up Honu in your application.
If you already use Honu, see [Upgrading to 0.5.0](guides/upgrading_to_0_5.md).

[How Honu works](guides/architecture.md) follows an upload from staging
through attachment and cleanup. Use [named services](guides/installation.md#named-services)
to store files on Disk and multiple S3 providers in the same schema.

## Quick start

To give each user an avatar, add `use Honu.Schema` to your user module
and declare the attachment inside `schema`.

```diff
 defmodule MyApp.Accounts.User do
   use Ecto.Schema
+  use Honu.Schema
+
+  alias MyApp.Attachments.UserAttachment

   schema "users" do
     field :username, :string

+    has_one_attached :avatar, UserAttachment
+
     timestamps(type: :utc_datetime_usec)
   end
 end
```

Cast the file from the form and upload it before saving the user.

```elixir
def create_user(params) do
  %User{}
  |> Ecto.Changeset.cast(params, [:username])
  |> Honu.Changeset.cast_attachment(:avatar, require_detected_type: true)
  |> Honu.upload()
  |> Repo.insert()
end
```

The [user avatar guide](guides/user_avatar.md) shows the migration,
attachment schema, image allowlist and upload form. [LiveView uploads](guides/live_view.md)
use the same changeset. See [Working with attachments](guides/attachments.md)
for collections and transactions, and [Tide](guides/tide.md) for cleanup.

### Signed read links

After [mounting the read routes](guides/installation.md#signed-read-links),
preload the avatar and generate a link for an authorized reader.

```elixir
user = Repo.preload(user, avatar: :blob)

if Honu.attached?(user.avatar) do
  HonuWeb.StorageHelpers.blob_url(conn, user.avatar.blob)
end
```

## Running tests

Honu's test suite requires PostgreSQL on `localhost` and a role that can
create databases. CI uses PostgreSQL 17.

```bash
mix deps.get
mix test
```

`mix test` creates and migrates `honu_test` before running the suite.
Tests use a temporary directory for disk storage and a test client for S3.

To run the CI checks locally, verify `mix.lock`, compile Honu with and
without optional dependencies, check formatting and run the tests.
CI treats compiler and test warnings as errors.

```bash
MIX_ENV=test mix deps.get --only test --check-locked
MIX_ENV=prod mix compile --no-optional-deps --warnings-as-errors
MIX_ENV=test mix compile --warnings-as-errors
MIX_ENV=test mix format --check-formatted
MIX_ENV=test mix test --warnings-as-errors
```
