defmodule DeployEx.SaveAmiCertificatesTest do
  use ExUnit.Case, async: false

  alias DeployEx.Test.Container

  # Runs the REAL save_ami role (ansible-playbook on this machine, the
  # community.docker connection into one throwaway real-systemd container,
  # no real inventory) with stand-ins for `aws`, `cloud-init` and the instance
  # metadata service, and checks what is on disk at the moment `aws ec2
  # create-image` runs. Excluded by default:
  #
  #     mix test test/deploy_ex/save_ami_certificates_test.exs --include real_systemd

  @moduletag :real_systemd
  @moduletag timeout: 600_000

  @roles_path Path.expand("../../priv/ansible/roles", __DIR__)

  @aws_stub """
  #!/usr/bin/env bash
  case "$1 $2" in
    "ec2 create-image")
      {
        echo "create-image sees:"
        find /etc/letsencrypt /var/lib/deploy_ex -type f 2>/dev/null | sort
        echo "end"
      } >> /tmp/create-image.log
      if [ -e /tmp/create_image_fails ]; then echo "create-image failed" >&2; exit 1; fi
      echo '{"ImageId": "ami-test0001"}' ;;
    *) exit 0 ;;
  esac
  """

  @imds_proxy """
  import http.server

  class Handler(http.server.BaseHTTPRequestHandler):
      def do_GET(self):
          body = b"eu-west-1" if self.path.endswith("region") else b"i-test"
          self.send_response(200)
          self.send_header("Content-Length", str(len(body)))
          self.end_headers()
          self.wfile.write(body)

  http.server.HTTPServer(("127.0.0.1", 8169), Handler).serve_forever()
  """

  @playbook """
  - hosts: all
    gather_facts: true
    environment:
      http_proxy: "http://127.0.0.1:8169"
    vars:
      app_name: my_app
      env: test
    roles:
      - save_ami
  """

  @seed """
  set -e
  live=/etc/letsencrypt/live
  mkdir -p $live/app.example.test $live/renewed.example.test /etc/letsencrypt/renewal /var/lib/deploy_ex/shared-certificate
  for name in cert chain fullchain privkey; do echo "$name of the shared set" > $live/app.example.test/$name.pem; done
  chmod 0600 $live/app.example.test/privkey.pem
  echo "key certbot renews" > $live/renewed.example.test/privkey.pem
  touch /etc/letsencrypt/renewal/renewed.example.test.conf
  echo 7 > /var/lib/deploy_ex/shared-certificate/app.example.test.version
  rm -f /tmp/create-image.log /tmp/create_image_fails
  """

  setup_all do
    workdir = Path.join(System.tmp_dir!(), "deploy-ex-ami-#{Base.encode16(:crypto.strong_rand_bytes(4), case: :lower)}")
    File.mkdir_p!(workdir)

    container = Container.start!()
    on_exit(fn -> Container.stop(container) end)

    stage_stand_ins!(container, workdir)
    File.write!(Path.join(workdir, "playbook.yml"), @playbook)

    %{container: container, workdir: workdir}
  end

  setup %{container: container} do
    assert {_output, 0} = Container.exec(container, ["bash", "-c", @seed])
    :ok
  end

  test "keys that certbot does not renew are absent during create-image and back after", ctx do
    assert {output, 0} = play(ctx)

    during = create_image_log(ctx.container)
    refute during =~ "app.example.test/privkey.pem", during
    refute during =~ "app.example.test/fullchain.pem", during
    refute during =~ "app.example.test.version", during
    assert during =~ "renewed.example.test/privkey.pem", "certbot-managed lineage must be left alone: #{during}"

    assert read(ctx, "/etc/letsencrypt/live/app.example.test/privkey.pem") === "privkey of the shared set\n"
    assert read(ctx, "/etc/letsencrypt/live/app.example.test/fullchain.pem") === "fullchain of the shared set\n"
    assert read(ctx, "/var/lib/deploy_ex/shared-certificate/app.example.test.version") === "7\n"
    assert mode(ctx, "/etc/letsencrypt/live/app.example.test/privkey.pem") === "600"
    assert read(ctx, "/etc/letsencrypt/live/renewed.example.test/privkey.pem") === "key certbot renews\n"
    refute exists?(ctx, "/run/save-ami-certificate-stash"), output
  end

  test "the files are back and the play fails when create-image fails", ctx do
    Container.exec(ctx.container, ["touch", "/tmp/create_image_fails"])

    assert {_output, status} = play(ctx)
    refute status === 0

    refute create_image_log(ctx.container) =~ "app.example.test/privkey.pem"
    assert read(ctx, "/etc/letsencrypt/live/app.example.test/privkey.pem") === "privkey of the shared set\n"
    assert read(ctx, "/var/lib/deploy_ex/shared-certificate/app.example.test.version") === "7\n"
    refute exists?(ctx, "/run/save-ami-certificate-stash")
  end

  test "the fetch timer runs again after the image", ctx do
    assert {_output, 0} = play(ctx)

    assert {"active\n", 0} = Container.exec(ctx.container, ["systemctl", "is-active", "shared-certificate-fetch.timer"])
  end

  defp stage_stand_ins!(container, workdir) do
    File.write!(Path.join(workdir, "aws"), @aws_stub)
    File.write!(Path.join(workdir, "cloud-init"), "#!/bin/sh\nexit 0\n")
    File.write!(Path.join(workdir, "imds.py"), @imds_proxy)
    File.write!(Path.join(workdir, "my_app.service"), "[Service]\nExecStart=/bin/sleep infinity\n[Install]\nWantedBy=multi-user.target\n")
    File.write!(Path.join(workdir, "shared-certificate-fetch.timer"), "[Timer]\nOnCalendar=daily\nPersistent=false\nUnit=shared-certificate-fetch.service\n")
    File.write!(Path.join(workdir, "shared-certificate-fetch.service"), "[Service]\nType=oneshot\nExecStart=/bin/true\n")

    Container.exec(container, ["mkdir", "-p", "/opt/sc-test"])

    for {file, destination} <- [
          {"aws", "/usr/local/bin/aws"},
          {"cloud-init", "/usr/local/bin/cloud-init"},
          {"imds.py", "/opt/sc-test/imds.py"},
          {"my_app.service", "/etc/systemd/system/my_app.service"},
          {"shared-certificate-fetch.timer", "/etc/systemd/system/shared-certificate-fetch.timer"},
          {"shared-certificate-fetch.service", "/etc/systemd/system/shared-certificate-fetch.service"}
        ] do
      Container.copy_in!(container, Path.join(workdir, file), destination)
    end

    Container.exec(container, ["chmod", "0755", "/usr/local/bin/aws", "/usr/local/bin/cloud-init"])
    Container.exec(container, ["systemctl", "daemon-reload"])
    Container.exec(container, ["systemctl", "enable", "my_app.service"])
    Container.exec(container, ["systemctl", "start", "shared-certificate-fetch.timer"])
    Container.docker!(["exec", "-d", container, "python3", "/opt/sc-test/imds.py"])
    Process.sleep(1000)
  end

  defp play(%{container: container, workdir: workdir}) do
    System.cmd(
      "ansible-playbook",
      [
        "-i", "#{container},",
        "-c", "community.docker.docker",
        "-e", "ansible_become=false",
        "-e", "ansible_python_interpreter=/usr/bin/python3",
        Path.join(workdir, "playbook.yml")
      ],
      stderr_to_stdout: true,
      env: [
        {"ANSIBLE_ROLES_PATH", @roles_path},
        {"ANSIBLE_HOME", Path.join(workdir, "ansible-home")},
        {"ANSIBLE_LOCAL_TEMP", Path.join(workdir, "ansible-tmp")},
        {"ANSIBLE_NOCOLOR", "1"}
      ]
    )
  end

  defp create_image_log(container) do
    {log, 0} = Container.exec(container, ["cat", "/tmp/create-image.log"])
    log
  end

  defp read(%{container: container}, path) do
    {content, 0} = Container.exec(container, ["cat", path])
    content
  end

  defp mode(%{container: container}, path) do
    {mode, 0} = Container.exec(container, ["stat", "-c", "%a", path])
    String.trim(mode)
  end

  defp exists?(%{container: container}, path) do
    match?({_output, 0}, Container.exec(container, ["test", "-e", path]))
  end
end
