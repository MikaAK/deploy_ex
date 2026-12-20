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

  test "the renewal deploy hook try-restarts the units from letsencrypt_restart_units" do
    assert renew_script() =~
             "--deploy-hook \"systemctl try-restart {{ letsencrypt_restart_units | join(' ') }}\""
  end

  test "the deploy hook never uses a plain restart, which would start a stopped unit" do
    refute renew_script() =~ ~r/systemctl restart/
  end

  test "the deploy hook is rendered only when letsencrypt_restart_units is not empty" do
    guarded_hook =
      ~r/\{% if letsencrypt_restart_units \| length > 0 %\}\n[^\n]*\\\n\s+--deploy-hook [^\n]*\n\{% else %\}\ncertbot renew --non-interactive "\$@"\n\{% endif %\}/

    assert renew_script() =~ guarded_hook
  end

  test "the README says the hook uses try-restart and an empty list disables it" do
    readme = File.read!(Path.join(@role_dir, "README.md"))

    assert readme =~ "try-restart"
    assert readme =~ "empty list"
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
