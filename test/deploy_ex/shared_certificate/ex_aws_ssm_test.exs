defmodule DeployEx.SharedCertificate.ExAwsSsmTest do
  use ExUnit.Case, async: true

  alias DeployEx.SharedCertificate.ExAwsSsm

  defp capture_request_fn(response) do
    test_pid = self()

    fn operation, request_opts ->
      send(test_pid, {:request, operation, request_opts})
      response
    end
  end

  describe "get_parameter/2" do
    test "builds a GetParameter request with decryption and the region" do
      request_fn = capture_request_fn({:ok, %{"Parameter" => %{"Value" => "v", "Version" => 3}}})

      assert {:ok, %{value: "v", version: 3}} =
               ExAwsSsm.get_parameter("/p/example.com/current",
                 request_fn: request_fn,
                 region: "eu-west-1"
               )

      assert_received {:request, operation, [region: "eu-west-1"]}
      assert operation.service === :ssm
      assert operation.http_method === :post
      assert operation.data === %{"Name" => "/p/example.com/current", "WithDecryption" => true}
      assert {"x-amz-target", "AmazonSSM.GetParameter"} in operation.headers
      assert {"content-type", "application/x-amz-json-1.1"} in operation.headers
    end

    test "a missing parameter is a not_found error, never a value" do
      request_fn = capture_request_fn({:error, {"ParameterNotFound", "no such parameter"}})

      assert {:error, %ErrorMessage{code: :not_found, details: %{name: "/p/x"}}} =
               ExAwsSsm.get_parameter("/p/x", request_fn: request_fn, region: "eu-west-1")
    end

    test "any other failure is a failed_dependency error" do
      request_fn = capture_request_fn({:error, {:http_error, 500, %{}}})

      assert {:error, %ErrorMessage{code: :failed_dependency}} =
               ExAwsSsm.get_parameter("/p/x", request_fn: request_fn, region: "eu-west-1")
    end
  end

  describe "get_parameters_by_path/2" do
    test "builds a non-recursive GetParametersByPath request with decryption" do
      request_fn =
        capture_request_fn(
          {:ok, %{"Parameters" => [%{"Name" => "/p/set/cert", "Value" => "c", "Version" => 1}]}}
        )

      assert {:ok, [%{name: "/p/set/cert", value: "c", version: 1}]} =
               ExAwsSsm.get_parameters_by_path("/p/set", request_fn: request_fn, region: "r")

      assert_received {:request, operation, _}

      assert operation.data === %{
               "Path" => "/p/set",
               "WithDecryption" => true,
               "Recursive" => false
             }

      assert {"x-amz-target", "AmazonSSM.GetParametersByPath"} in operation.headers
    end

    test "recursive: true lists every parameter below the path" do
      request_fn = capture_request_fn({:ok, %{"Parameters" => []}})

      assert {:ok, []} =
               ExAwsSsm.get_parameters_by_path("/p/sets",
                 request_fn: request_fn,
                 region: "r",
                 recursive: true
               )

      assert_received {:request, operation, _}
      assert operation.data["Recursive"] === true
    end

    test "follows NextToken until the listing is complete" do
      pages = [
        {:ok,
         %{
           "Parameters" => [%{"Name" => "a", "Value" => "1", "Version" => 1}],
           "NextToken" => "t"
         }},
        {:ok, %{"Parameters" => [%{"Name" => "b", "Value" => "2", "Version" => 1}]}}
      ]

      {:ok, agent} = Agent.start_link(fn -> pages end)
      test_pid = self()

      request_fn = fn operation, _opts ->
        send(test_pid, {:data, operation.data})
        Agent.get_and_update(agent, fn [page | rest] -> {page, rest} end)
      end

      assert {:ok, [%{name: "a"}, %{name: "b"}]} =
               ExAwsSsm.get_parameters_by_path("/p", request_fn: request_fn, region: "r")

      assert_received {:data, %{"NextToken" => "t"}}
    end
  end

  describe "put_parameter/3" do
    test "overwrites a String parameter" do
      request_fn = capture_request_fn({:ok, %{"Version" => 4}})

      assert :ok = ExAwsSsm.put_parameter("/p/current", "{}", request_fn: request_fn, region: "r")

      assert_received {:request, operation, _}

      assert operation.data === %{
               "Name" => "/p/current",
               "Value" => "{}",
               "Type" => "String",
               "Overwrite" => true
             }

      assert {"x-amz-target", "AmazonSSM.PutParameter"} in operation.headers
    end
  end
end
