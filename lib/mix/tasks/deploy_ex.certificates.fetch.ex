defmodule Mix.Tasks.DeployEx.Certificates.Fetch do
  use Mix.Task

  @shortdoc "Fetches a shared certificate from SSM into a directory"
  @moduledoc """
  Reads the `current` pointer for a host, then exactly that set, verifies it
  and writes `cert.pem`, `chain.pem`, `fullchain.pem` (0644) and `privkey.pem`
  (0600) into the directory. For tests and by-hand use; nodes run
  `fetch-shared-certificate.sh`, installed by the `shared_certificate` role.

  Before any file is replaced the set must pass: the serial equals the set id,
  the key matches the certificate, notAfter is in the future and not earlier
  than the installed certificate's (unless the pointer carries the rollback
  marker), and the chain validates the certificate against the system trust
  store. On any failure the old files are kept. Unlike the node script, this
  task does not track the pointer's Version.

  ## Example
  ```bash
  mix deploy_ex.certificates.fetch --host app.example.com --to /etc/letsencrypt/live/app.example.com
  ```

  ## Options
  - `--host` - the certificate's host name (required)
  - `--to` - the directory to write into (required)
  """

  def run(args) do
    Application.ensure_all_started(:hackney)
    Application.ensure_all_started(:ex_aws)

    with :ok <- DeployExHelpers.check_valid_project() do
      {host, dir} = parse_args!(args)

      case DeployEx.SharedCertificate.fetch(host, dir) do
        {:ok, %{set_id: set_id}} -> Mix.shell().info("Installed set #{set_id} for #{host} into #{dir}")
        {:error, error} -> Mix.raise(error.message)
      end
    end
  end

  @doc false
  def parse_args!(args) do
    {opts, _rest} = OptionParser.parse!(args, strict: [host: :string, to: :string])

    {require_option!(opts, :host), require_option!(opts, :to)}
  end

  defp require_option!(opts, key) do
    opts[key] || Mix.raise("--#{key} is required")
  end
end
