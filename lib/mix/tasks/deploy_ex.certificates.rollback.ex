defmodule Mix.Tasks.DeployEx.Certificates.Rollback do
  use Mix.Task

  @shortdoc "Points a shared certificate back at its previous set"
  @moduledoc """
  Writes the `current` pointer of a host with the PREVIOUS set id and
  `"rollback": true`. Nodes install a certificate that ends earlier than the
  installed one only when the pointer carries that marker. Refuses when the
  previous set is missing, incomplete or expired, and writes nothing then.

  This is the only task that writes to SSM; it needs `ssm:PutParameter` on the
  pointer.

  ## Example
  ```bash
  mix deploy_ex.certificates.rollback --host app.example.com
  ```

  ## Options
  - `--host` - the certificate's host name (required)
  """

  def run(args) do
    Application.ensure_all_started(:hackney)
    Application.ensure_all_started(:ex_aws)

    with :ok <- DeployExHelpers.check_valid_project() do
      host = parse_args!(args)

      case DeployEx.SharedCertificate.rollback(host) do
        {:ok, result} ->
          Mix.shell().info("#{host}: current moved from #{result.previous_set_id} back to #{result.set_id} (rollback)")

        {:error, error} ->
          Mix.raise(error.message)
      end
    end
  end

  @doc false
  def parse_args!(args) do
    {opts, _rest} = OptionParser.parse!(args, strict: [host: :string])

    opts[:host] || Mix.raise("--host is required")
  end
end
