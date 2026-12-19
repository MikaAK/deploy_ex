defmodule DeployEx.LetsencryptRoleTest do
  use ExUnit.Case, async: true

  # priv/ansible/roles/letsencrypt is Ansible/Jinja content, so this checks the
  # raw template and the parsed defaults, like ipv6_role_test.exs.
  #
  # The DNS-challenge renewal used to restart three fixed unit names after a
  # renewal, so any other app kept serving the old certificate.

  @role_dir Path.expand("../../priv/ansible/roles/letsencrypt", __DIR__)

  defp renew_script, do: File.read!(Path.join(@role_dir, "templates/renew-certificates.sh.j2"))

  defp defaults, do: YamlElixir.read_from_file!(Path.join(@role_dir, "defaults/main.yml"))

  test "the renewal deploy hook restarts the units from letsencrypt_restart_units" do
    assert renew_script() =~
             "--deploy-hook \"systemctl restart {{ letsencrypt_restart_units | join(' ') }}\""
  end

  test "letsencrypt_restart_units defaults to the app's own unit" do
    assert defaults()["letsencrypt_restart_units"] === ["{{ app_name }}"]
  end

  test "no app-specific unit names are hardcoded in the role's templates" do
    templates = Path.wildcard(Path.join(@role_dir, "templates/*"))

    assert length(templates) > 1
    assert Enum.reject(templates, &(File.read!(&1) =~ ~r/systemctl restart [a-z]+-[a-z]+ [a-z]+-/)) === templates
  end
end
