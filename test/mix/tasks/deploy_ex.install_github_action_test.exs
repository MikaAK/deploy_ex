defmodule Mix.Tasks.DeployEx.InstallGithubActionTest do
  use ExUnit.Case, async: true

  alias Mix.Tasks.DeployEx.InstallGithubAction

  describe "setup-new-nodes workflow template" do
    test "renders with the assigns the task passes, one setup step per app" do
      rendered =
        "github-action-setup-nodes.yml.eex"
        |> DeployExHelpers.priv_folder()
        |> EEx.eval_file(assigns: %{app_names: ["web_app", "worker_app"]})

      assert rendered =~ "mix ansible.setup --only web_app"
      assert rendered =~ "mix ansible.setup --only worker_app"
    end
  end

  describe "parse_args/1" do
    test "takes a path for --pem-directory and -d" do
      assert InstallGithubAction.parse_args(["--pem-directory", "/keys"]) === [pem_directory: "/keys"]
      assert InstallGithubAction.parse_args(["-d", "/keys"]) === [pem_directory: "/keys"]
    end

    test "-q means --quiet" do
      assert InstallGithubAction.parse_args(["-q"]) === [quiet: true]
    end
  end
end
