defmodule Mix.Tasks.DeployEx.Certificates.Rollback do
  use Mix.Task

  @shortdoc "Points a shared certificate back at its previous set"
  @moduledoc """
  Writes the `current` pointer of a host with the PREVIOUS set id and
  `"rollback": true`. Nodes install a certificate that ends earlier than the
  installed one only when the pointer carries that marker. Refuses when the
  previous set is missing, incomplete or expired, and writes nothing then.

  A set that lacks any of its four parts is the leftover of a killed renewer run and
  can never be installed by a node: it is ignored, with one line naming its id and the
  missing parts. A complete set whose `not_after` cannot be read still refuses.

  This is the only task that writes to SSM; it needs `ssm:PutParameter` on the
  pointer.

  ## Example
  ```bash
  mix deploy_ex.certificates.rollback --host app.example.com
  ```

  Run twice, the second rollback would undo the first, so it refuses when
  `current` already says `rollback: true`.

  ## Options
  - `--host` - the certificate's host name (required)
  - `--force` - roll back even though `current` already is a rollback
  """

  def run(args) do
    Application.ensure_all_started(:hackney)
    Application.ensure_all_started(:ex_aws)

    with :ok <- DeployExHelpers.check_valid_project() do
      {host, force?} = parse_args!(args)

      case DeployEx.SharedCertificate.rollback(host, force: force?) do
        {:ok, result} ->
          Enum.each(result.ignored, &print_ignored_set(host, &1))

          Mix.shell().info("#{host}: current moved from #{result.previous_set_id} back to #{result.set_id} (rollback)")

        {:error, error} ->
          Mix.raise(error.message)
      end
    end
  end

  defp print_ignored_set(host, %{set_id: set_id, missing: missing}) do
    Mix.shell().info("#{host}: ignored incomplete set #{set_id} (missing: #{Enum.join(missing, ", ")})")
  end

  @doc false
  def parse_args!(args) do
    {opts, _rest} = OptionParser.parse!(args, strict: [host: :string, force: :boolean])

    {opts[:host] || Mix.raise("--host is required"), opts[:force] === true}
  end
end
