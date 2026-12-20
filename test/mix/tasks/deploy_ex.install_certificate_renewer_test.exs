defmodule Mix.Tasks.DeployEx.InstallCertificateRenewerTest do
  # The task renders into a temp directory; the workflow is read as YAML and as text.
  # Not async: Mix.shell is global.
  use ExUnit.Case, async: false

  alias Mix.Tasks.DeployEx.InstallCertificateRenewer

  @workflow ".github/workflows/deploy-ex-renew-certificates.yml"
  @script ".github/deploy-ex-renew-certificates-to-ssm.sh"
  @requirements ".github/deploy-ex-renew-certificates-requirements.txt"

  setup do
    Mix.shell(Mix.Shell.Process)

    dir = Path.join(System.tmp_dir!(), "deploy-ex-renewer-task-#{Base.encode16(:crypto.strong_rand_bytes(6), case: :lower)}")
    File.mkdir_p!(dir)

    on_exit(fn ->
      Mix.shell(Mix.Shell.IO)
      File.rm_rf(dir)
    end)

    InstallCertificateRenewer.run(["--directory", dir, "--force", "--quiet"])

    text = File.read!(Path.join(dir, @workflow))

    %{dir: dir, text: text, yaml: YamlElixir.read_from_string!(text)}
  end

  describe "run/1" do
    test "writes the workflow and the script it calls, the script byte for byte", %{dir: dir, text: text} do
      assert text =~ "bash .github/deploy-ex-renew-certificates-to-ssm.sh"

      assert File.read!(Path.join(dir, @script)) ===
               File.read!(DeployExHelpers.priv_folder("certificates/renew-certificates-to-ssm.sh"))
    end

    test "writes the requirements file the project owns, pinned, and never overwrites it", %{dir: dir} do
      path = Path.join(dir, @requirements)
      content = File.read!(path)

      assert content =~ ~r/^certbot==\d+\.\d+\.\d+$/m
      assert content =~ ~r/^certbot-dns-cloudflare==\d+\.\d+\.\d+$/m
      assert content =~ "--require-hashes"

      File.write!(path, "certbot==9.9.9 --hash=sha256:placeholder\n")
      InstallCertificateRenewer.run(["--directory", dir, "--force", "--quiet"])

      assert File.read!(path) === "certbot==9.9.9 --hash=sha256:placeholder\n"
    end

    test "the script is executable", %{dir: dir} do
      assert %File.Stat{mode: mode} = File.stat!(Path.join(dir, @script))
      assert Bitwise.band(mode, 0o100) === 0o100
    end

    test "takes the hosts and the prefix of the project's config as defaults", %{text: text} do
      assert text =~ "app.example.test"
      assert text =~ "/example/certificates/test"
    end
  end

  describe "the rendered workflow" do
    test "asks GitHub for an OIDC token and nothing more", %{yaml: yaml} do
      assert yaml["permissions"] === %{"id-token" => "write", "contents" => "read"}
    end

    test "has no static AWS key anywhere", %{text: text} do
      refute text =~ ~r/AWS_ACCESS_KEY_ID|AWS_SECRET_ACCESS_KEY|aws-access-key-id|aws-secret-access-key|aws-session-token/i
      refute text =~ ~r/secrets\.AWS/i
    end

    test "assumes a role named by a repository variable, not a secret", %{text: text} do
      assert text =~ "role-to-assume: ${{ vars.DEPLOY_EX_CERTIFICATES_AWS_ROLE_ARN }}"
      assert text =~ "aws-region: ${{ vars.DEPLOY_EX_CERTIFICATES_AWS_REGION }}"
    end

    test "every action is pinned to a full commit SHA", %{text: text} do
      uses = Regex.scan(~r/^\s*(?:-\s*)?uses:\s*(\S+)/m, text, capture: :all_but_first)

      assert length(uses) === 3
      assert Enum.all?(uses, fn [reference] -> reference =~ ~r/^[\w-]+\/[\w-]+@[0-9a-f]{40}$/ end)
    end

    test "staging is the default of the manual run and of the schedule", %{yaml: yaml, text: text} do
      input = yaml |> get_in(["on", "workflow_dispatch", "inputs", "acme_server"])

      assert input["default"] === "staging"
      assert input["options"] === ["staging", "production"]
      assert text =~ "inputs.acme_server || vars.DEPLOY_EX_CERTIFICATES_ACME_SERVER || 'staging'"
    end

    test "runs on a daily schedule", %{yaml: yaml} do
      assert [%{"cron" => cron}] = get_in(yaml, ["on", "schedule"])
      assert cron =~ ~r/^\d+ \d+ \* \* \*$/
    end

    test "two runs never overlap", %{yaml: yaml} do
      assert yaml["concurrency"]["group"] === "deploy-ex-renew-certificates"
      assert yaml["concurrency"]["cancel-in-progress"] === false
    end

    test "the DNS token is a secret referenced by name, passed only to the step that renews", %{yaml: yaml, text: text} do
      assert Regex.scan(~r/secrets\.[A-Za-z0-9_]+/, text) === [["secrets.CERTIFICATES_DNS_API_TOKEN"]]

      steps = get_in(yaml, ["jobs", "renew", "steps"])
      carrying = Enum.filter(steps, &(inspect(&1) =~ "CERTIFICATES_DNS_API_TOKEN"))

      assert [step] = carrying
      assert step["env"]["CERTIFICATES_DNS_API_TOKEN"] === "${{ secrets.CERTIFICATES_DNS_API_TOKEN }}"
      refute inspect(yaml["jobs"]["renew"]["env"]) =~ "TOKEN"
    end

    test "certbot is installed from the project's requirements file, with a time limit", %{yaml: yaml} do
      step = find_step(yaml, "Install certbot")

      assert step["run"] === "pip install -r #{@requirements}"
      assert step["timeout-minutes"] in 1..15
    end

    test "nothing unhashed runs with AWS credentials in reach: installing comes before the credentials step", %{yaml: yaml} do
      names = yaml |> get_in(["jobs", "renew", "steps"]) |> Enum.map(&(&1["name"] || &1["uses"]))

      assert index_of(names, "Install certbot") < index_of(names, "Configure AWS credentials (OIDC)")
      assert index_of(names, "Configure AWS credentials (OIDC)") < index_of(names, "Renew certificates")
    end

    test "checkout does not leave the token in .git/config", %{yaml: yaml} do
      [checkout] = Enum.filter(get_in(yaml, ["jobs", "renew", "steps"]), &String.starts_with?(&1["uses"] || "", "actions/checkout@"))

      assert checkout["with"]["persist-credentials"] === false
    end

    test "only the schedule and a manual run start it, never a pull request", %{yaml: yaml} do
      assert yaml["on"] |> Map.keys() |> Enum.sort() === ["schedule", "workflow_dispatch"]
    end

    test "no expression is expanded inside a run line", %{yaml: yaml} do
      runs = yaml |> get_in(["jobs", "renew", "steps"]) |> Enum.map(& &1["run"]) |> Enum.reject(&is_nil/1)

      assert length(runs) === 2
      refute Enum.any?(runs, &String.contains?(&1, "${{"))
    end

    test "the ACME e-mail is a repository variable with no default", %{text: text} do
      assert text =~ "CERTIFICATES_ACME_EMAIL: ${{ vars.DEPLOY_EX_CERTIFICATES_ACME_EMAIL }}"
      refute text =~ ~r/[\w.+-]+@[\w-]+\.[a-z]+/
    end

    @tag skip: is_nil(System.find_executable("actionlint")) && "actionlint is not installed"
    test "passes actionlint", %{dir: dir} do
      assert {"", 0} = System.cmd("actionlint", [Path.join(dir, @workflow)], stderr_to_stdout: true)
    end
  end

  defp find_step(yaml, name), do: yaml |> get_in(["jobs", "renew", "steps"]) |> Enum.find(&(&1["name"] === name))

  defp index_of(names, name), do: Enum.find_index(names, &(&1 === name))
end
