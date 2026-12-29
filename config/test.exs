import Config

config :honu,
  ecto_repos: [HonuTest.Repo]

config :honu, HonuTest.Repo,
  hostname: "localhost",
  database: "honu_test#{System.get_env("MIX_TEST_PARTITION")}",
  pool: Ecto.Adapters.SQL.Sandbox,
  pool_size: 10

if System.get_env("CI") do
  config :honu, HonuTest.Repo,
    username: System.get_env("POSTGRES_USERNAME", "postgres"),
    password: System.get_env("POSTGRES_PASSWORD", "postgres")
end

config :honu, Honu.Storage,
  storage: Honu.Storage.Disk,
  repo: HonuTest.Repo,
  s3_bucket: "test-bucket",
  s3_client: HonuTest.S3Client

config :honu, HonuTest.Endpoint,
  server: false,
  pubsub_server: HonuTest.PubSub,
  secret_key_base: String.duplicate("honu-test", 8),
  live_view: [signing_salt: "honu-test"]

config :logger, level: :warning

config :honu, HonuWeb.Storage,
  storage: HonuWeb.Storage.Disk,
  repo: HonuTest.Repo,
  secret_key_base: String.duplicate("honu-test", 8),
  service_urls_expire_in: 300
