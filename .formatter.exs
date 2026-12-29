attachments = [
  has_one_attached: 2,
  has_one_attached: 3,
  has_many_attached: 2,
  has_many_attached: 3
]

[
  # Ecto SQL is optional. Keep migration calls consistent without it.
  locals_without_parens: attachments ++ [add: 2, add: 3, alter: 2, create: 1, create: 2],
  export: [locals_without_parens: attachments],
  import_deps: [:ecto, :plug],
  inputs: [
    "{mix,.formatter}.exs",
    "{config,lib,scripts,test}/**/*.{ex,exs}",
    "priv/repo/migrations/*.exs"
  ]
]
