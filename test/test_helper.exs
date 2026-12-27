ExUnit.start()

root = Path.join(System.tmp_dir!(), "honu-test-#{Ecto.UUID.generate()}")
File.mkdir!(root)
config = Application.fetch_env!(:honu, Honu.Storage)
Application.put_env(:honu, Honu.Storage, Keyword.put(config, :root_dir, root))
ExUnit.after_suite(fn _ -> File.rm_rf!(root) end)

{:ok, _} = Supervisor.start_link([HonuTest.Repo], strategy: :one_for_one)
Ecto.Adapters.SQL.Sandbox.mode(HonuTest.Repo, :manual)
