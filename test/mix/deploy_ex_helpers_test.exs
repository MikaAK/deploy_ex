defmodule DeployExHelpersTest do
  use ExUnit.Case, async: true

  describe "check_valid_project/0" do
    # Passes trivially on a warm VM; the cold-build consumer proof is the real test.
    test "returns :ok with :xmerl_scan on the code path" do
      assert DeployExHelpers.check_valid_project() === :ok
      refute :code.which(:xmerl_scan) === :non_existing
    end
  end
end
