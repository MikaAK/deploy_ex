defmodule Mix.Tasks.DeployEx.InstallCertificateRenewer do
  use Mix.Task

  @workflow_path ".github/workflows/deploy-ex-renew-certificates.yml"
  @script_path ".github/deploy-ex-renew-certificates-to-ssm.sh"
  @requirements_path ".github/deploy-ex-renew-certificates-requirements.txt"

  @shortdoc "Installs the GitHub Actions workflow that renews the shared certificates"
  @moduledoc """
  Installs a scheduled GitHub Actions workflow that issues one Let's Encrypt
  certificate per host name and publishes it into AWS SSM Parameter Store, where
  the `shared_certificate` role of every node reads it. It writes:

    * `.github/workflows/deploy-ex-renew-certificates.yml`
    * `.github/deploy-ex-renew-certificates-to-ssm.sh`, the script the workflow runs
    * `.github/deploy-ex-renew-certificates-requirements.txt`, what the workflow installs with pip.
      It is YOURS: the task writes it only when it is missing and never overwrites it, not even
      with `--force`, so you can replace it with a hashed lock (see the file).

  The workflow runs daily against Let's Encrypt STAGING until the repository variable
  `DEPLOY_EX_CERTIFICATES_ACME_SERVER` is set to `production`, and reaches AWS by OIDC with
  a role named by a repository variable, never with a static key. The hosts and the SSM
  prefix default to `certificate_hosts` and `certificate_ssm_prefix` of the project's
  `config :deploy_ex`; repository variables override them. See
  `guides/how-to/shared_certificate_renewer.md` for every variable, the secret and the IAM
  policies.

  ## Example
  ```bash
  mix deploy_ex.install_certificate_renewer
  ```

  ## Options
  - `directory` - project directory to write into (default: .)
  - `force` - Overwrite existing files
  - `quiet` - Suppress output messages
  """

  def run(args) do
    opts = parse_args(args)
    directory = Keyword.get(opts, :directory, ".")

    case DeployExHelpers.check_valid_project() do
      :ok ->
        DeployExHelpers.write_template(
          DeployExHelpers.priv_folder("github-action-renew-certificates.yml.eex"),
          Path.join(directory, @workflow_path),
          %{
            hosts: configured_hosts(),
            ssm_prefix: DeployEx.Config.certificate_ssm_prefix(),
            script_path: @script_path,
            requirements_path: @requirements_path
          },
          opts
        )

        install_script(Path.join(directory, @script_path), opts)
        install_requirements_once(Path.join(directory, @requirements_path), opts)

      {:error, error} ->
        Mix.raise(to_string(error))
    end
  end

  @doc false
  def parse_args(args) do
    {opts, _extra_args} =
      OptionParser.parse!(args,
        aliases: [f: :force, q: :quiet, d: :directory],
        switches: [force: :boolean, quiet: :boolean, directory: :string]
      )

    opts
  end

  defp install_script(output_path, opts) do
    input_path = DeployExHelpers.priv_folder("certificates/renew-certificates-to-ssm.sh")

    DeployExHelpers.check_file_exists!(input_path)
    DeployExHelpers.write_file(output_path, File.read!(input_path), opts)
    File.chmod!(output_path, 0o755)
  end

  defp install_requirements_once(output_path, opts) do
    if File.exists?(output_path) do
      Mix.shell().info([:yellow, "* skipping ", :reset, output_path, " (yours, never overwritten)"])
    else
      input_path = DeployExHelpers.priv_folder("certificates/requirements.txt")

      DeployExHelpers.check_file_exists!(input_path)
      DeployExHelpers.write_file(output_path, File.read!(input_path), opts)
    end
  end

  defp configured_hosts do
    DeployEx.Config.certificate_hosts()
    |> Enum.map(fn {_app, host} -> host end)
    |> Enum.join(" ")
  end
end
