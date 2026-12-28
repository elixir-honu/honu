defmodule Honu.Schema do
  @moduledoc """
  Declares file attachments as Ecto associations.

  Schemas that use `Honu.Schema` expose two reflection functions.

    * `__honu__(:attachments)` returns the attachment field names in declaration
      order, or `[]` when no attachments are declared.
    * `__honu__(:attachment, field)` returns the Ecto association metadata for
      a declared attachment, or `nil` for any other field.
  """

  defmacro __using__(_) do
    quote do
      Module.register_attribute(__MODULE__, :honu_attachments, accumulate: true)
      @before_compile Honu.Schema

      import Honu.Schema,
        only: [
          has_one_attached: 2,
          has_one_attached: 3,
          has_many_attached: 2,
          has_many_attached: 3
        ]
    end
  end

  @doc false
  defmacro __before_compile__(env) do
    attachments = env.module |> Module.get_attribute(:honu_attachments) |> Enum.reverse()

    quote do
      def __honu__(:attachments), do: unquote(attachments)

      def __honu__(:attachment, field) do
        if field in __honu__(:attachments), do: __schema__(:association, field)
      end
    end
  end

  defmacro has_one_attached(name, queryable, opts \\ []) do
    opts = attached_opts(name, opts)

    quote do
      @honu_attachments unquote(name)
      Ecto.Schema.has_one(unquote(name), unquote(queryable), unquote(opts))
    end
  end

  defmacro has_many_attached(name, queryable, opts \\ []) do
    opts = attached_opts(name, opts)

    quote do
      @honu_attachments unquote(name)
      Ecto.Schema.has_many(unquote(name), unquote(queryable), unquote(opts))
    end
  end

  defp attached_opts(name, opts) do
    {where_opts, opts} = Keyword.pop(opts, :where, [])

    opts
    |> Keyword.put(:foreign_key, :record_id)
    |> Keyword.put(:on_replace, :delete_if_exists)
    |> Keyword.put(:where, Keyword.put(where_opts, :name, to_string(name)))
  end
end
