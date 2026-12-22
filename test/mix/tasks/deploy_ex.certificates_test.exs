defmodule Mix.Tasks.DeployEx.CertificatesTest do
  use ExUnit.Case, async: true

  alias Mix.Tasks.DeployEx.Certificates.Fetch
  alias Mix.Tasks.DeployEx.Certificates.Rollback
  alias Mix.Tasks.DeployEx.Certificates.Status

  defp ok_status(host, days_left) do
    {host,
     {:ok,
      %{
        host: host,
        set_id: "abc123",
        not_after: ~U[2027-03-01 13:00:00Z],
        days_left: days_left
      }}}
  end

  describe "Status.build_report/2" do
    test "prints host, set id, notAfter and days left, and passes above the threshold" do
      assert {[line], true} = Status.build_report([ok_status("a.example.test", 60)], 21)

      assert line =~ "a.example.test"
      assert line =~ "abc123"
      assert line =~ "2027-03-01T13:00:00Z"
      assert line =~ "60 days left"
    end

    test "fails when a host has fewer days left than the threshold" do
      assert {[line], false} = Status.build_report([ok_status("a.example.test", 20)], 21)
      assert line =~ "ALERT"
    end

    test "a host at exactly the threshold passes" do
      assert {[_line], true} = Status.build_report([ok_status("a.example.test", 21)], 21)
    end

    test "an unreadable not_after is reported as unreadable, not as a date or 0 days, and fails" do
      error = ErrorMessage.unprocessable_entity("not_after unreadable", %{check: :unreadable_not_after, set_id: "abc123"})

      assert {[line], false} = Status.build_report([{"a.example.test", {:error, error}}], 21)
      assert line =~ "a.example.test not_after unreadable"
      assert line =~ "abc123"
      assert line =~ "ALERT"
      refute line =~ "not set"
      refute line =~ "0 days"
    end

    test "a missing parameter is reported as not set, never as 0 days, and fails" do
      error = ErrorMessage.not_found("parameter /p/current not found", %{})

      assert {[line], false} = Status.build_report([{"a.example.test", {:error, error}}], 21)
      assert line =~ "not set"
      refute line =~ "0 days"
    end

    test "one failing host fails the whole report but every host is listed" do
      results = [ok_status("a.example.test", 60), ok_status("b.example.test", 3)]

      assert {[first, second], false} = Status.build_report(results, 21)
      assert first =~ "a.example.test"
      assert second =~ "b.example.test"
    end
  end

  describe "argument parsing" do
    test "fetch needs --host and --to" do
      assert {"a.example.test", "/tmp/out"} ===
               Fetch.parse_args!(["--host", "a.example.test", "--to", "/tmp/out"])

      assert_raise Mix.Error, ~r/--host/, fn -> Fetch.parse_args!(["--to", "/tmp/out"]) end
      assert_raise Mix.Error, ~r/--to/, fn -> Fetch.parse_args!(["--host", "a.example.test"]) end
    end

    test "rollback needs --host" do
      assert {"a.example.test", false} === Rollback.parse_args!(["--host", "a.example.test"])
      assert {"a.example.test", true} === Rollback.parse_args!(["--host", "a.example.test", "--force"])
      assert_raise Mix.Error, ~r/--host/, fn -> Rollback.parse_args!([]) end
    end
  end
end
