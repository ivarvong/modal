defmodule Modal.EnvironmentTest do
  use ExUnit.Case, async: false

  import Mox

  setup :verify_on_exit!

  @client :mock

  # These tests exercise the server-resolution path, so clear the
  # test-config builder version (config/test.exs pins it to short-circuit
  # the RPC elsewhere) and the env-var override for the duration.
  setup do
    prev_cfg = Application.get_env(:modal, :image_builder_version)
    prev_env = System.get_env("MODAL_IMAGE_BUILDER_VERSION")
    Application.delete_env(:modal, :image_builder_version)
    System.delete_env("MODAL_IMAGE_BUILDER_VERSION")

    on_exit(fn ->
      if prev_cfg, do: Application.put_env(:modal, :image_builder_version, prev_cfg)
      if prev_env, do: System.put_env("MODAL_IMAGE_BUILDER_VERSION", prev_env)
    end)

    :ok
  end

  defp env_response(version) do
    {:ok,
     %Modal.Client.EnvironmentGetOrCreateResponse{
       environment_id: "en-1",
       metadata: %Modal.Client.EnvironmentMetadata{
         settings: %Modal.Client.EnvironmentSettings{image_builder_version: version}
       }
     }}
  end

  describe "image_builder_version/2 resolution order" do
    test "explicit :builder_version opt wins without any RPC" do
      # No :rpc expectation — verify_on_exit! ensures the env lookup is skipped.
      assert {:ok, "2025.06"} =
               Modal.Environment.image_builder_version(@client, builder_version: "2025.06")
    end

    test "MODAL_IMAGE_BUILDER_VERSION env var wins without any RPC" do
      System.put_env("MODAL_IMAGE_BUILDER_VERSION", "2024.10")
      assert {:ok, "2024.10"} = Modal.Environment.image_builder_version(@client)
    end

    test "app config wins without any RPC" do
      Application.put_env(:modal, :image_builder_version, "2024.04")
      assert {:ok, "2024.04"} = Modal.Environment.image_builder_version(@client)
    end

    test "falls back to the environment's server-configured version" do
      Modal.Client.Mock
      |> expect(:rpc, fn @client, :environment_get_or_create, req, _timeout ->
        assert req.deployment_name == ""
        env_response("2025.06")
      end)

      assert {:ok, "2025.06"} = Modal.Environment.image_builder_version(@client)
    end

    test "passes :environment_name through to the lookup" do
      Modal.Client.Mock
      |> expect(:rpc, fn @client, :environment_get_or_create, req, _timeout ->
        assert req.deployment_name == "staging"
        env_response("2024.10")
      end)

      assert {:ok, "2024.10"} =
               Modal.Environment.image_builder_version(@client, environment_name: "staging")
    end

    test "returns \"\" when the environment reports no version" do
      Modal.Client.Mock
      |> expect(:rpc, fn @client, :environment_get_or_create, _req, _timeout -> env_response("") end)

      assert {:ok, ""} = Modal.Environment.image_builder_version(@client)
    end

    test "propagates RPC errors from the environment lookup" do
      Modal.Client.Mock
      |> stub(:rpc, fn @client, :environment_get_or_create, _req, _timeout ->
        {:error, Modal.Error.grpc(7, "permission denied")}
      end)

      assert {:error, %Modal.Error{kind: :grpc, code: 7}} =
               Modal.Environment.image_builder_version(@client)
    end
  end

  describe "mounts_client_dependencies?/1" do
    test "true only for builders newer than 2024.10" do
      assert Modal.Environment.mounts_client_dependencies?("2025.06")
      assert Modal.Environment.mounts_client_dependencies?("PREVIEW")
      refute Modal.Environment.mounts_client_dependencies?("2024.10")
      refute Modal.Environment.mounts_client_dependencies?("2024.04")
      refute Modal.Environment.mounts_client_dependencies?("2023.12")
      refute Modal.Environment.mounts_client_dependencies?("")
      refute Modal.Environment.mounts_client_dependencies?(nil)
    end
  end
end
