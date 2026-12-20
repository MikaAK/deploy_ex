defmodule DeployEx.AnsibleRoles do
  @moduledoc """
  Syncs `deploy_ex`-managed Ansible roles from the library's `priv/ansible/roles/`
  into the user project's `deploys/ansible/roles/` at the start of ansible
  operations, so role fixes in new deploy_ex versions propagate without the
  user having to re-run `mix ansible.build`.

  Roles under `priv/ansible/roles/` are owned by deploy_ex — any user
  modifications there get overwritten on sync. Projects that need custom
  behavior should add their own separately-named roles alongside.
  """

  @type plan :: %{replaced: [String.t()], new: [String.t()]}

  @doc """
  Copies every role directory from deploy_ex's priv tree into the target
  ansible directory and reports, through `Mix.shell().info/1`, every file it
  replaces (target file exists with different content) and every file it adds.
  Files identical to the source are not reported. No-op when either side is
  missing. Returns `:ok` in all non-exceptional cases.
  """
  @spec sync(String.t(), String.t()) :: :ok
  def sync(ansible_dir, priv_roles \\ DeployExHelpers.priv_folder("ansible/roles"))
      when is_binary(ansible_dir) do
    target_roles = Path.join(ansible_dir, "roles")

    if File.dir?(priv_roles) and File.dir?(target_roles) do
      plan = plan_sync(priv_roles, target_roles)

      report_plan(plan)
      File.cp_r!(priv_roles, target_roles)
    end

    :ok
  end

  @doc """
  Lists, relative to `target_roles`, the files a copy of `priv_roles` onto it
  would replace (exist and differ) and the files it would add.
  """
  @spec plan_sync(String.t(), String.t()) :: plan()
  def plan_sync(priv_roles, target_roles) do
    relative_paths = list_relative_files(priv_roles)

    {existing, new} = Enum.split_with(relative_paths, &File.regular?(Path.join(target_roles, &1)))

    %{
      replaced: Enum.reject(existing, &same_content?(priv_roles, target_roles, &1)),
      new: new
    }
  end

  defp list_relative_files(directory) do
    directory
    |> Path.join("**/*")
    |> Path.wildcard(match_dot: true)
    |> Enum.filter(&File.regular?/1)
    |> Enum.map(&Path.relative_to(&1, directory))
    |> Enum.sort()
  end

  defp same_content?(priv_roles, target_roles, relative_path) do
    File.read!(Path.join(priv_roles, relative_path)) ===
      File.read!(Path.join(target_roles, relative_path))
  end

  defp report_plan(%{replaced: replaced, new: new}) do
    Enum.each(replaced, &Mix.shell().info([:yellow, "* replaced ", :reset, "roles/#{&1}"]))
    Enum.each(new, &Mix.shell().info([:green, "* new ", :reset, "roles/#{&1}"]))
  end
end
