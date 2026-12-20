defmodule DeployEx.Test.FakeSsm do
  @moduledoc false
  # In-memory stand-in for the Parameter Store. State lives in an Agent passed
  # as `store:` in the client opts, so each test owns its own store. Every call
  # is logged so tests can assert which parameters were read, and in which order.

  @behaviour DeployEx.SharedCertificate.Ssm

  @global_store __MODULE__.Store

  def start_store, do: Agent.start_link(fn -> %{params: %{}, calls: []} end)

  # The store the Mix tasks reach through config :deploy_ex, certificate_ssm_client,
  # which cannot carry a pid: one registered name, used by non-async tests only.
  def start_global_store do
    Agent.start_link(fn -> %{params: %{}, calls: []} end, name: @global_store)
  end

  def global_store, do: @global_store

  def put(store, name, value) do
    Agent.update(store, fn state ->
      version = case state.params[name] do
        {_value, version} -> version + 1
        nil -> 1
      end

      %{state | params: Map.put(state.params, name, {value, version})}
    end)
  end

  def delete(store, name) do
    Agent.update(store, &%{&1 | params: Map.delete(&1.params, name)})
  end

  def version(store, name) do
    Agent.get(store, fn state ->
      case state.params[name] do
        {_value, version} -> version
        nil -> nil
      end
    end)
  end

  def calls(store), do: Agent.get(store, &Enum.reverse(&1.calls))

  @impl true
  def get_parameter(name, opts) do
    log(opts, {:get_parameter, name})

    case Agent.get(store(opts), & &1.params[name]) do
      {value, version} -> {:ok, %{value: value, version: version}}
      nil -> {:error, ErrorMessage.not_found("parameter #{name} not found", %{name: name})}
    end
  end

  @impl true
  def get_parameters_by_path(path, opts) do
    log(opts, {:get_parameters_by_path, path})

    parameters =
      opts
      |> store()
      |> Agent.get(& &1.params)
      |> Enum.filter(fn {name, _} -> below_path?(name, path, opts[:recursive] === true) end)
      |> Enum.map(fn {name, {value, version}} ->
        %{name: name, value: value, version: version}
      end)

    {:ok, parameters}
  end

  @impl true
  def put_parameter(name, value, opts) do
    log(opts, {:put_parameter, name})
    put(store(opts), name, value)
  end

  defp below_path?(name, path, true), do: String.starts_with?(name, path <> "/")
  defp below_path?(name, path, false), do: Path.dirname(name) === path

  defp store(opts), do: opts[:store] || @global_store

  defp log(opts, call), do: Agent.update(store(opts), &%{&1 | calls: [call | &1.calls]})
end
