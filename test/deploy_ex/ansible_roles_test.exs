defmodule DeployEx.AnsibleRolesTest do
  # Mix.shell/1 is global, so this file cannot run async
  use ExUnit.Case, async: false

  alias DeployEx.AnsibleRoles

  setup do
    base =
      Path.join(System.tmp_dir!(), "ansible_roles_test_#{System.unique_integer([:positive])}")

    source = Path.join(base, "priv_roles")
    ansible_dir = Path.join(base, "ansible")
    target = Path.join(ansible_dir, "roles")

    File.mkdir_p!(Path.join(source, "web/tasks"))
    File.mkdir_p!(Path.join(target, "web/tasks"))

    File.write!(Path.join(source, "web/tasks/main.yaml"), "new content\n")
    File.write!(Path.join(source, "web/tasks/same.yaml"), "same\n")
    File.write!(Path.join(source, "web/tasks/added.yaml"), "added\n")

    File.write!(Path.join(target, "web/tasks/main.yaml"), "locally edited\n")
    File.write!(Path.join(target, "web/tasks/same.yaml"), "same\n")
    File.write!(Path.join(target, "web/tasks/extra.yaml"), "consumer file\n")

    Mix.shell(Mix.Shell.Process)

    on_exit(fn ->
      Mix.shell(Mix.Shell.IO)
      File.rm_rf!(base)
    end)

    %{source: source, target: target, ansible_dir: ansible_dir}
  end

  defp flush_shell_lines(acc \\ []) do
    receive do
      {:mix_shell, :info, [message]} -> flush_shell_lines([IO.iodata_to_binary(message) | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  describe "plan_sync/2" do
    test "lists a target file whose content differs as replaced", %{
      source: source,
      target: target
    } do
      assert %{replaced: ["web/tasks/main.yaml"]} = AnsibleRoles.plan_sync(source, target)
    end

    test "does not list an identical file", %{source: source, target: target} do
      plan = AnsibleRoles.plan_sync(source, target)

      refute "web/tasks/same.yaml" in plan.replaced
      refute "web/tasks/same.yaml" in plan.new
    end

    test "lists files missing from the target separately", %{source: source, target: target} do
      assert %{new: ["web/tasks/added.yaml"]} = AnsibleRoles.plan_sync(source, target)
    end

    test "never lists a target-only file", %{source: source, target: target} do
      plan = AnsibleRoles.plan_sync(source, target)

      refute "web/tasks/extra.yaml" in (plan.replaced ++ plan.new)
    end
  end

  describe "sync/2" do
    test "still copies every source file", %{
      source: source,
      target: target,
      ansible_dir: ansible_dir
    } do
      assert :ok === AnsibleRoles.sync(ansible_dir, source)

      assert File.read!(Path.join(target, "web/tasks/main.yaml")) === "new content\n"
      assert File.read!(Path.join(target, "web/tasks/added.yaml")) === "added\n"
      assert File.read!(Path.join(target, "web/tasks/extra.yaml")) === "consumer file\n"
    end

    test "reports one line per replaced file and per new file", %{
      source: source,
      ansible_dir: ansible_dir
    } do
      AnsibleRoles.sync(ansible_dir, source)

      lines = flush_shell_lines()

      assert [replaced_line] = Enum.filter(lines, &(&1 =~ "replaced"))
      assert replaced_line =~ "web/tasks/main.yaml"
      assert [new_line] = Enum.filter(lines, &(&1 =~ "new"))
      assert new_line =~ "web/tasks/added.yaml"
      refute Enum.any?(lines, &(&1 =~ "same.yaml"))
    end

    test "prints nothing when every file is identical", %{
      source: source,
      target: target,
      ansible_dir: ansible_dir
    } do
      File.cp_r!(source, target)
      File.rm!(Path.join(target, "web/tasks/extra.yaml"))

      AnsibleRoles.sync(ansible_dir, source)

      assert [] === flush_shell_lines()
    end
  end
end
