defmodule Honu.Attachments.BlobPurge do
  @moduledoc false

  import Ecto.Query
  import Honu.Attachments.BlobQuery, only: [database_now: 0, deadline: 1]

  alias Honu.Attachments
  alias Honu.Attachments.Blob
  alias Honu.Storage
  alias Honu.Storage.Service
  alias Honu.Telemetry

  def new!(opts) do
    opts = Keyword.validate!(opts, [:repo, storage_opts: [], purge_lease_seconds: 300])
    repo = Storage.config!(:repo, opts)
    registry = Service.registry()
    runtime = Service.runtime_opts!(opts[:storage_opts])
    lease = opts[:purge_lease_seconds]

    if repo.in_transaction?() do
      raise ArgumentError,
            "run purge or Tide outside a transaction. Use Honu.detach/1 inside a transaction"
    end

    unless is_integer(lease) and lease > 0 do
      raise ArgumentError, "purge_lease_seconds must be a positive integer"
    end

    %{repo: repo, registry: registry, runtime: runtime, lease: lease}
  end

  def resolve(context, blob) do
    case Service.fetch(context.registry, blob.service_name) do
      {:ok, service} ->
        opts = Keyword.merge(service.opts, context.runtime)

        Map.merge(context, %{
          storage: service.adapter,
          storage_opts: Keyword.delete(opts, :timeout),
          timeout: min(Storage.timeout!(opts), context.lease * 1000)
        })

      {:error, reason} ->
        Map.merge(context, %{storage: :unavailable, service_error: reason})
    end
  end

  def purge(attachment, opts) do
    context = new!(opts)

    Honu.Migration.ensure_current!(context.repo, Ecto.get_meta(attachment, :prefix))

    with {:ok, {removed, blob}} <-
           context.repo.transact(fn -> detach_and_claim(context, attachment) end),
         :ok <- finish(context, blob) do
      {:ok, removed}
    end
  end

  defp detach_and_claim(context, attachment) do
    with {:ok, removed} <- Attachments.detach(attachment, repo: context.repo) do
      query =
        from b in Blob,
          prefix: ^Ecto.get_meta(removed, :prefix),
          where: b.id == ^removed.blob_id and b.status == :deleted

      case claim(context, query) do
        {:ok, blob} -> {:ok, {removed, blob}}
        :stale -> {:error, :stale}
      end
    end
  end

  def purge_blob(%Blob{id: id, key: key} = blob, opts) when is_binary(id) and is_binary(key) do
    {prefix, opts} = Keyword.pop(opts, :prefix, Ecto.get_meta(blob, :prefix))
    context = new!(opts)
    Honu.Migration.ensure_current!(context.repo, prefix)

    query =
      from b in Blob,
        prefix: ^prefix,
        where: b.id == ^id and b.key == ^key,
        where:
          b.status in [:staged, :deleted] or
            (b.status == :purging and b.expires_at <= database_now())

    case claim(context, query) do
      {:ok, claimed} -> finish(context, claimed)
      :stale -> {:error, :not_available}
    end
  end

  def purge_blob(_, _), do: raise(ArgumentError, "expected a persisted Honu blob")

  defp finish(context, blob) do
    case delete(resolve(context, blob), blob) do
      :ok -> :ok
      {:error, reason} -> {:error, {:purge_pending, blob.id, reason}}
    end
  end

  def purge_candidate(context, blob) do
    query =
      case blob.status do
        :deleted ->
          from b in matching(blob), where: b.deleted_at == ^blob.deleted_at

        :purging ->
          from b in matching(blob),
            where: b.operation_id == ^blob.operation_id and b.expires_at <= database_now()
      end

    case claim(context, query) do
      {:ok, claimed} -> delete(context, claimed)
      :stale -> :skipped
    end
  end

  defp matching(blob) do
    from b in Blob,
      prefix: ^Ecto.get_meta(blob, :prefix),
      where:
        b.id == ^blob.id and b.key == ^blob.key and b.status == ^blob.status and
          b.service_name == ^blob.service_name
  end

  defp claim(context, query) do
    query =
      from b in query,
        update: [
          set: [
            status: :purging,
            operation_id: ^Ecto.UUID.generate(),
            expires_at: deadline(context.lease),
            deleted_at: coalesce(b.deleted_at, database_now()),
            updated_at: database_now()
          ]
        ],
        select: b

    case context.repo.update_all(query, []) do
      {1, [blob]} -> {:ok, blob}
      {0, _} -> :stale
    end
  end

  defp delete(context, blob) do
    Telemetry.blob_span(:purge, blob, context.storage, fn ->
      result =
        call(context, :delete, fn -> context.storage.delete(blob, context.storage_opts) end)

      finalize(context.repo, blob, result)
    end)
  end

  defp finalize(_repo, _blob, {:error, {:storage, :delete, reason}} = error)
       when reason in [:timeout, :interrupted], do: error

  defp finalize(repo, blob, result) do
    current =
      from b in matching(blob),
        where: b.operation_id == ^blob.operation_id and b.expires_at > database_now()

    case record_result(repo, current, result) do
      {1, _} -> result
      {0, _} -> {:error, :lease_lost}
    end
  rescue
    _ -> {:error, :finalization_failed}
  catch
    :exit, _ -> {:error, :finalization_failed}
  end

  defp record_result(repo, current, :ok), do: repo.delete_all(current)

  defp record_result(repo, current, {:error, _}) do
    query =
      from b in current,
        update: [
          set: [status: :deleted, operation_id: nil, expires_at: nil, updated_at: database_now()]
        ]

    repo.update_all(query, [])
  end

  def upload_status(%{service_error: reason}, _), do: {:error, reason}

  def upload_status(context, blob) do
    if function_exported?(context.storage, :upload_status, 3) do
      call(context, :upload_status, fn ->
        context.storage.upload_status(blob, blob.operation_id, context.storage_opts)
      end)
    else
      {:error, {:storage, :upload_status, :unsupported}}
    end
  end

  defp call(%{service_error: reason}, _, _), do: {:error, reason}

  defp call(context, action, fun) do
    case Storage.run([timeout: context.timeout], fn -> Storage.call(action, fun) end) do
      {:error, reason} when is_atom(reason) -> {:error, {:storage, action, reason}}
      result -> result
    end
  end
end
