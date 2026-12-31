defmodule Honu.Schema do
  @moduledoc """
  Declares file attachments as Ecto associations.

  Schemas that use `Honu.Schema` expose the following reflection functions.

    * `__honu__(:attachments)` returns the attachment field names in declaration
      order, or `[]` when no attachments are declared.
    * `__honu__(:attachment, field)` returns the Ecto association metadata for
      a declared attachment, or `nil` for any other field.
    * `__honu__(:service, field)` returns its configured name, a one-argument
      selector called with the validated parent, or nil to use the default.
  """

  defmacro __using__(_) do
    quote do
      Module.register_attribute(__MODULE__, :honu_attachments, accumulate: true)
      Module.register_attribute(__MODULE__, :honu_services, accumulate: true)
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

    services =
      for {name, selector} <- Module.get_attribute(env.module, :honu_services) do
        quote do
          def __honu__(:service, unquote(name)), do: unquote(selector)
        end
      end

    quote do
      def __honu__(:attachments), do: unquote(attachments)

      unquote_splicing(services)
      def __honu__(:service, _field), do: nil

      def __honu__(:attachment, field) do
        if field in __honu__(:attachments), do: __schema__(:association, field)
      end
    end
  end

  defmacro has_one_attached(name, queryable, opts \\ []) do
    {service, opts} = Keyword.pop(opts, :service)
    opts = attached_opts(name, opts)

    quote do
      @honu_attachments unquote(name)
      @honu_services {unquote(name), unquote(Macro.escape(service))}
      Ecto.Schema.has_one(unquote(name), unquote(queryable), unquote(opts))
    end
  end

  defmacro has_many_attached(name, queryable, opts \\ []) do
    {service, opts} = Keyword.pop(opts, :service)
    opts = attached_opts(name, opts)

    quote do
      @honu_attachments unquote(name)
      @honu_services {unquote(name), unquote(Macro.escape(service))}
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
