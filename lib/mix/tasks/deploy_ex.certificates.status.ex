defmodule Mix.Tasks.DeployEx.Certificates.Status do
  use Mix.Task

  @shortdoc "Shows set id, notAfter and days left of each shared certificate"
  @moduledoc """
  For every host in `config :deploy_ex, certificate_hosts`, reads the `current`
  pointer from SSM Parameter Store, then that set's `not_after`, and prints the
  host, set id, notAfter and the days left.

  Exits non-zero when any host has fewer than `certificate_alert_days` days
  left (default 21), when a parameter is missing or when a set's `not_after`
  cannot be read. A missing parameter is printed as "not set" and an unreadable
  date as "not_after unreadable", never as "0 days".

  ## Example
  ```bash
  mix deploy_ex.certificates.status
  ```
  """

  def run(_args) do
    Application.ensure_all_started(:hackney)
    Application.ensure_all_started(:ex_aws)

    with :ok <- DeployExHelpers.check_valid_project() do
      hosts = DeployEx.Config.certificate_hosts() |> Map.values() |> Enum.uniq() |> Enum.sort()

      if Enum.empty?(hosts) do
        Mix.shell().info("No certificate_hosts configured, nothing to check")
      else
        report_hosts(hosts)
      end
    end
  end

  @doc false
  def build_report(results, alert_days) do
    lines = Enum.map(results, &build_line(&1, alert_days))

    {lines, Enum.all?(results, &host_ok?(&1, alert_days))}
  end

  defp report_hosts(hosts) do
    results = Enum.map(hosts, &{&1, DeployEx.SharedCertificate.status(&1)})
    {lines, all_ok?} = build_report(results, DeployEx.Config.certificate_alert_days())

    Enum.each(lines, &Mix.shell().info/1)

    unless all_ok?, do: Mix.raise("shared certificate check failed")
  end

  defp build_line({_host, {:ok, status}}, alert_days) do
    alert = if status.days_left < alert_days, do: " ALERT", else: ""

    "#{status.host} set #{status.set_id} notAfter #{DateTime.to_iso8601(status.not_after)} " <>
      "#{status.days_left} days left#{alert}"
  end

  defp build_line({host, {:error, %ErrorMessage{details: %{check: :unreadable_not_after, set_id: set_id}}}}, _alert_days) do
    "#{host} not_after unreadable (set #{set_id}) ALERT"
  end

  defp build_line({host, {:error, error}}, _alert_days) do
    "#{host} not set (#{error.message}) ALERT"
  end

  defp host_ok?({_host, {:ok, status}}, alert_days), do: status.days_left >= alert_days
  defp host_ok?({_host, {:error, _error}}, _alert_days), do: false
end
