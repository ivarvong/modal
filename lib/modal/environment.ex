defmodule Modal.Environment do
  @moduledoc false
  # Internal helper for resolving an environment's server-side settings —
  # principally the **image builder version**, which governs how images are
  # built and whether the worker mounts the modal client into containers at
  # runtime.
  #
  # Mirrors the Python SDK's resolution (`modal/image.py:_get_image_builder_version`):
  #
  #   explicit `:builder_version` opt
  #     → `MODAL_IMAGE_BUILDER_VERSION` env var
  #     → `config :modal, :image_builder_version`
  #     → the environment's server-configured version (`EnvironmentGetOrCreate`)
  #     → `""` (server falls back to its default; the deprecated legacy builder
  #        on un-upgraded workspaces)
  #
  # Sending the resolved version on `ImageGetOrCreate` keeps Elixir builds on
  # the same builder the workspace uses for Python — so `WORKDIR` is honored,
  # builds resume rather than restart on a stream reset, and the worker mounts
  # client deps for builder > 2024.10 (see `mounts_client_dependencies?/1`).

  alias Modal.RPC

  @doc """
  Fetch an environment's metadata (settings include `image_builder_version`).
  `name` is the environment name; `""` resolves the workspace default.
  """
  @spec get_or_create(GenServer.server(), String.t()) ::
          {:ok, Modal.Client.EnvironmentMetadata.t()} | {:error, Modal.Error.t()}
  def get_or_create(client, name \\ "") do
    request = %Modal.Client.EnvironmentGetOrCreateRequest{
      deployment_name: name,
      object_creation_type: :OBJECT_CREATION_TYPE_UNSPECIFIED
    }

    with {:ok, resp} <- RPC.call(client, :EnvironmentGetOrCreate, request) do
      {:ok, resp.metadata}
    end
  end

  @doc """
  Resolve the image builder version to use, honoring (in order) an explicit
  `:builder_version` opt, the `MODAL_IMAGE_BUILDER_VERSION` env var, the
  `:modal, :image_builder_version` app config, then the environment's
  server-configured version. Returns `{:ok, version_string}` (possibly `""`).

  Only hits the network for the last case — an explicit/local override
  short-circuits the `EnvironmentGetOrCreate` round-trip.
  """
  @spec image_builder_version(GenServer.server(), keyword()) ::
          {:ok, String.t()} | {:error, Modal.Error.t()}
  def image_builder_version(client, opts \\ []) do
    case Keyword.get(opts, :builder_version) || local_override() do
      version when is_binary(version) ->
        {:ok, version}

      nil ->
        with {:ok, metadata} <- get_or_create(client, Keyword.get(opts, :environment_name, "")) do
          {:ok, settings_version(metadata)}
        end
    end
  end

  @doc """
  Whether the worker mounts the modal client into containers at runtime for a
  given builder version (Modal does this for builder > `2024.10`). Below that,
  the image itself must `pip install modal` or deployed containers crash-loop
  on `ModuleNotFoundError: No module named 'modal'`. String comparison is valid
  for the `YYYY.MM` version format.
  """
  @spec mounts_client_dependencies?(String.t() | nil) :: boolean()
  def mounts_client_dependencies?(version) when is_binary(version), do: version > "2024.10"
  def mounts_client_dependencies?(_), do: false

  defp local_override do
    System.get_env("MODAL_IMAGE_BUILDER_VERSION") ||
      Application.get_env(:modal, :image_builder_version)
  end

  defp settings_version(%Modal.Client.EnvironmentMetadata{settings: %{image_builder_version: v}})
       when is_binary(v),
       do: v

  defp settings_version(_), do: ""
end
