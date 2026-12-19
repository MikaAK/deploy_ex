defmodule DeployEx.EbsSecondaryEncryptionTest do
  use ExUnit.Case, async: true

  # The module files are plain HCL, so these are raw-text assertions, as in
  # aws_instance_module_test.exs. Plan behaviour (absent/false/true) is not
  # testable here without a terraform binary.

  @module_dir Path.expand("../../priv/terraform/modules/aws-instance", __DIR__)
  @priv_terraform Path.expand("../../priv/terraform", __DIR__)

  defp ebs_volume_body do
    content = File.read!(Path.join(@module_dir, "main.tf"))
    {start, _} = :binary.match(content, ~s(resource "aws_ebs_volume" "ec2_ebs"))
    {stop, _} = :binary.match(content, ~s(resource "aws_volume_attachment" "ec2_ebs_association"))

    binary_part(content, start, stop - start)
  end

  defp module_variable(name) do
    content = File.read!(Path.join(@module_dir, "variables.tf"))
    [_, body] = String.split(content, ~s(variable "#{name}" {), parts: 2)
    body |> String.split("\n}\n", parts: 2) |> hd()
  end

  test "the data volume is encrypted only when asked; false leaves the attribute unset like before" do
    assert ebs_volume_body() =~ "encrypted = var.instance_ebs_secondary_encrypted ? true : null"
  end

  test "the module variable defaults to false, never null" do
    body = module_variable("instance_ebs_secondary_encrypted")

    assert body =~ "type        = bool"
    assert body =~ "default     = false"
    assert body =~ "nullable    = false"
  end

  test "the module variable warns that turning it on replaces an existing volume" do
    assert module_variable("instance_ebs_secondary_encrypted") =~ "REPLACES"
  end

  test "the per-app ebs object has an optional secondary_encrypted" do
    variables = File.read!(Path.join(@priv_terraform, "variables.tf.eex"))

    assert variables =~ "secondary_encrypted = optional(bool)"
  end

  test "ec2.tf passes the app's setting to the module, unset when absent" do
    ec2 = File.read!(Path.join(@priv_terraform, "ec2.tf.eex"))

    assert ec2 =~ "instance_ebs_secondary_encrypted   = try(each.value.ebs.secondary_encrypted, null)"
  end

  test "the rendered project carries the option" do
    {:ok, dir} = DeployEx.PrivRenderer.render_to_temp()
    on_exit(fn -> File.rm_rf!(dir) end)

    assert File.read!(Path.join(dir, "terraform/ec2.tf")) =~
             "instance_ebs_secondary_encrypted   = try(each.value.ebs.secondary_encrypted, null)"

    assert File.read!(Path.join(dir, "terraform/variables.tf")) =~ "secondary_encrypted = optional(bool)"
  end
end
