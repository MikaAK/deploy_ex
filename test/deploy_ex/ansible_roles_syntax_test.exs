defmodule DeployEx.AnsibleRolesSyntaxTest do
  use ExUnit.Case, async: true

  # Parses the shared_certificate, save_ami and prometheus_exporter roles with
  # `ansible-playbook --syntax-check`. Needs no host: nothing is connected to.

  @roles_path Path.expand("../../priv/ansible/roles", __DIR__)

  @ansible System.find_executable("ansible-playbook")

  if is_nil(@ansible) do
    @moduletag skip: "ansible-playbook is not installed"
  end

  for role <- ~w(shared_certificate save_ami prometheus_exporter) do
    test "#{role} passes --syntax-check" do
      tmp_dir = Path.join(System.tmp_dir!(), "deploy-ex-syntax-#{Base.encode16(:crypto.strong_rand_bytes(6), case: :lower)}")
      File.mkdir_p!(tmp_dir)
      on_exit(fn -> File.rm_rf(tmp_dir) end)

      playbook = Path.join(tmp_dir, "#{unquote(role)}.yml")

      File.write!(playbook, """
      - hosts: all
        vars:
          app_name: my_app
          env: test
          shared_certificate_host: app.example.test
        roles:
          - #{unquote(role)}
      """)

      assert {output, 0} =
               System.cmd(@ansible, ["--syntax-check", "-i", "localhost,", playbook],
                 stderr_to_stdout: true,
                 env: [
                   {"ANSIBLE_ROLES_PATH", @roles_path},
                   {"ANSIBLE_HOME", Path.join(tmp_dir, "home")},
                   {"ANSIBLE_LOCAL_TEMP", Path.join(tmp_dir, "tmp")},
                   {"ANSIBLE_NOCOLOR", "1"}
                 ]
               )

      assert output =~ "playbook:"
    end
  end
end
