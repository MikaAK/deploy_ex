defmodule DeployEx.SharedCertificate do
  @moduledoc """
  The node side of one shared certificate per host name, read from AWS SSM
  Parameter Store. Nothing here writes a certificate to SSM; the only write is
  the rollback task moving the `current` pointer.

  ## Layout

    * `<prefix>/<host>/current` - JSON pointer, see `DeployEx.SharedCertificate.Pointer`
    * `<prefix>/<host>/sets/<set_id>/cert`, `chain`, `privkey` (SecureString) and `not_after`

  `set_id` is the certificate serial in lowercase hex. The pointer is always
  read first and then exactly that set, so a certificate is never joined with
  a chain from another set.

  Options for every function: `:client` (a `DeployEx.SharedCertificate.Ssm`
  module), `:client_opts` (passed to it, with `:region`), `:prefix`, `:now`
  and for `fetch/3` `:trusted_cacerts`. All default from `DeployEx.Config`.
  """

  alias DeployEx.SharedCertificate.{Installation, Pointer, Verification}

  @parts ~w(cert chain privkey not_after)

  @spec status(String.t(), keyword()) :: {:ok, map()} | {:error, ErrorMessage.t()}
  def status(host, opts \\ []) do
    opts = with_defaults(opts)

    with {:ok, pointer} <- read_pointer(host, opts),
         {:ok, not_after} <- read_not_after(host, pointer.set_id, opts) do
      {:ok,
       %{
         host: host,
         set_id: pointer.set_id,
         not_after: not_after,
         days_left: DateTime.diff(not_after, opts[:now], :day)
       }}
    end
  end

  @spec fetch(String.t(), Path.t(), keyword()) :: {:ok, map()} | {:error, ErrorMessage.t()}
  def fetch(host, dir, opts \\ []) do
    opts = with_defaults(opts)

    with {:ok, pointer} <- read_pointer(host, opts),
         {:ok, set} <- read_set(host, pointer.set_id, opts),
         :ok <- Verification.verify(set, pointer, installed_not_after(dir), opts),
         :ok <- Installation.install(dir, set) do
      {:ok, %{host: host, set_id: pointer.set_id, rollback: pointer.rollback}}
    end
  end

  @spec rollback(String.t(), keyword()) :: {:ok, map()} | {:error, ErrorMessage.t()}
  def rollback(host, opts \\ []) do
    opts = with_defaults(opts)

    with {:ok, current} <- read_pointer(host, opts),
         {:ok, previous_set_id} <- find_previous_set_id(host, current.set_id, opts),
         :ok <- check_previous_set_usable(host, previous_set_id, opts),
         :ok <- write_rollback_pointer(host, previous_set_id, opts) do
      {:ok, %{host: host, set_id: previous_set_id, previous_set_id: current.set_id}}
    end
  end

  # POINTER AND SET

  defp read_pointer(host, opts) do
    with {:ok, %{value: value}} <- get_parameter(pointer_name(host, opts), opts) do
      Pointer.decode(value)
    end
  end

  defp read_set(host, set_id, opts) do
    with {:ok, parameters} <- list_parameters(set_path(host, set_id, opts), opts),
         values = Map.new(parameters, &{Path.basename(&1.name), &1.value}),
         :ok <- check_all_parts_present(values, set_id) do
      {:ok, %{cert: values["cert"], chain: values["chain"], privkey: values["privkey"]}}
    end
  end

  defp read_not_after(host, set_id, opts) do
    with {:ok, %{value: value}} <- get_parameter("#{set_path(host, set_id, opts)}/not_after", opts) do
      parse_not_after(value)
    end
  end

  defp parse_not_after(value) do
    case DateTime.from_iso8601(value) do
      {:ok, date_time, _offset} -> {:ok, date_time}
      {:error, _reason} -> {:error, ErrorMessage.unprocessable_entity("invalid not_after", %{value: value})}
    end
  end

  defp check_all_parts_present(values, set_id) do
    case Enum.reject(@parts, &Map.has_key?(values, &1)) do
      [] ->
        :ok

      missing ->
        {:error,
         ErrorMessage.not_found("set #{set_id} is missing #{Enum.join(missing, ", ")}", %{
           set_id: set_id,
           missing: missing
         })}
    end
  end

  defp installed_not_after(dir) do
    with {:ok, pem} <- File.read(Path.join(dir, "cert.pem")),
         {:ok, not_after} <- Verification.not_after_from_pem(pem) do
      not_after
    else
      _ -> nil
    end
  end

  # ROLLBACK

  defp find_previous_set_id(host, current_set_id, opts) do
    with {:ok, parameters} <- list_parameters("#{host_path(host, opts)}/sets", opts, recursive: true) do
      parameters
      |> Enum.group_by(&set_id_of/1)
      |> Map.delete(current_set_id)
      |> pick_latest_set_id(host)
    end
  end

  defp set_id_of(%{name: name}), do: name |> Path.dirname() |> Path.basename()

  defp pick_latest_set_id(sets, host) when map_size(sets) === 0 do
    {:error, ErrorMessage.not_found("no previous set for #{host}", %{host: host})}
  end

  defp pick_latest_set_id(sets, _host) do
    {set_id, _parameters} = Enum.max_by(sets, fn {_set_id, parameters} -> latest_not_after(parameters) end)

    {:ok, set_id}
  end

  defp latest_not_after(parameters) do
    with %{value: value} <- Enum.find(parameters, &(Path.basename(&1.name) === "not_after")),
         {:ok, not_after} <- parse_not_after(value) do
      DateTime.to_unix(not_after)
    else
      _ -> 0
    end
  end

  defp check_previous_set_usable(host, set_id, opts) do
    with {:ok, _set} <- read_set(host, set_id, opts),
         {:ok, not_after} <- read_not_after(host, set_id, opts) do
      check_not_expired(not_after, set_id, opts[:now])
    end
  end

  defp check_not_expired(not_after, set_id, now) do
    if DateTime.compare(not_after, now) === :gt do
      :ok
    else
      {:error,
       ErrorMessage.unprocessable_entity("previous set #{set_id} has expired", %{
         check: :expired,
         set_id: set_id
       })}
    end
  end

  defp write_rollback_pointer(host, set_id, opts) do
    opts[:client].put_parameter(pointer_name(host, opts), Pointer.encode(set_id, true), opts[:client_opts])
  end

  # SSM

  defp get_parameter(name, opts), do: opts[:client].get_parameter(name, opts[:client_opts])

  defp list_parameters(path, opts, extra_client_opts \\ []) do
    opts[:client].get_parameters_by_path(path, extra_client_opts ++ opts[:client_opts])
  end

  defp pointer_name(host, opts), do: "#{host_path(host, opts)}/current"
  defp set_path(host, set_id, opts), do: "#{host_path(host, opts)}/sets/#{set_id}"
  defp host_path(host, opts), do: "#{opts[:prefix]}/#{host}"

  defp with_defaults(opts) do
    opts
    |> Keyword.put_new_lazy(:client, &DeployEx.Config.certificate_ssm_client/0)
    |> Keyword.put_new_lazy(:client_opts, fn -> [region: DeployEx.Config.aws_region()] end)
    |> Keyword.put_new_lazy(:prefix, &DeployEx.Config.certificate_ssm_prefix/0)
    |> Keyword.put_new_lazy(:now, &DateTime.utc_now/0)
  end
end
