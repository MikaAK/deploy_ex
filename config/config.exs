import Config

config :ex_aws,
  access_key_id: [System.get_env("AWS_ACCESS_KEY_ID"), {:system, "AWS_ACCESS_KEY_ID"}, {:awscli, System.get_env("AWS_PROFILE", "default"), 30}, :instance_role],
  secret_access_key: [System.get_env("AWS_SECRET_ACCESS_KEY"), {:system, "AWS_SECRET_ACCESS_KEY"}, {:awscli, System.get_env("AWS_PROFILE", "default"), 30}, :instance_role]

config :ex_aws, :hackney_opts,
  follow_redirect: true,
  recv_timeout: 30_000

config :deploy_ex,
  tui_enabled: System.get_env("DEPLOY_EX_TUI_ENABLED", "true") !== "false"

if System.get_env("CI") in ["true", true] do
  config :erlexec,
    root: true,
    user: "root",
    limit_users: ["root"]
end

# The certificate Mix tasks are run through ExUnit against an in-memory
# stand-in for Parameter Store (test/support/shared_certificate/fake_ssm.exs).
if config_env() === :test do
  config :deploy_ex,
    certificate_ssm_client: DeployEx.Test.FakeSsm,
    certificate_ssm_prefix: "/example/certificates/test",
    certificate_hosts: %{my_app: "app.example.test"}
end
