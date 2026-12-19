defmodule DeployEx.NetworkDns64Test do
  use ExUnit.Case, async: true

  # DNS64 answers IPv4-only names with synthesized 64:ff9b::/96 AAAA records.
  # Those only work with a NAT gateway routing 64:ff9b::/96 (NAT64). The VPC
  # template creates no NAT gateway, and terraform-aws-modules/vpc 5.21.0 adds
  # the 64:ff9b::/96 route only to private route tables and only with
  # enable_nat_gateway. With DNS64 on, IPv6-preferring clients on the
  # instances try unreachable addresses for IPv4-only hosts first.

  @network_tf Path.expand("../../priv/terraform/network.tf", __DIR__)

  defp network, do: File.read!(@network_tf)

  test "the template creates no NAT gateway" do
    refute network() =~ ~r/enable_nat_gateway\s*=\s*true/
  end

  test "DNS64 is off for public and private subnets" do
    assert network() =~ ~r/public_subnet_enable_dns64\s+= false\n/
    assert network() =~ ~r/private_subnet_enable_dns64\s+= false\n/
    refute network() =~ ~r/_enable_dns64\s*=\s*!var.disable_ipv6/
  end
end
