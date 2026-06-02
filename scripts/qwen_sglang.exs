# Serve Alibaba's Qwen3.5-4B on Modal with SGLang, deployed and
# verified entirely from Elixir.
#
# The "Elixir orchestrator, Python service" shape, applied to LLM
# inference. The heavy lifting — CUDA, the SGLang runtime, the model
# weights — lives in a Python container. Elixir's job is the control
# plane: bake the image, deploy the server, and prove it answers.
#
# SGLang already speaks the OpenAI HTTP protocol, so we don't write a
# web framework at all. We bake a one-function `entry.py` whose
# `serve()` launches `sglang.launch_server` bound to a port, then hand
# that port to `Modal.Function.deploy_web_server/2` — the Elixir
# equivalent of Python's `@modal.web_server(port)`. Modal proxies HTTP
# to it and hands back a persistent `*.modal.run` URL.
#
# This is adapted from Modal's "Low latency Qwen 3.5 with SGLang"
# guide, deliberately scaled DOWN: the 4B dense model fits on one L4,
# so we drop the guide's H100-only machinery (FP8/DeepGEMM kernel
# pre-compile, 2-way tensor parallelism, EAGLE speculative decoding).
# What's left is the part you actually need to serve a small model.
#
# Weights are cached in a Modal.Volume mounted at the HF cache path, so
# the first deploy downloads ~8GB from the Hub and every container
# after reads from the Volume at GB/s. Re-running this script updates
# the deployment in place.
#
# Run:
#
#     elixir scripts/qwen_sglang.exs
#     elixir scripts/qwen_sglang.exs "Write a haiku about Elixir."

Mix.install([
  {:modal, path: Path.expand("..", __DIR__)},
  {:req, "~> 0.5"}
])

defmodule QwenSGLang do
  @app_name "modal-elixir-qwen-sglang"
  @fn_name "sglang"
  @port 8000

  # Alibaba's dense 4B instruct model — fits comfortably on one L4.
  @model "Qwen/Qwen3.5-4B"

  # The SGLang team's published runtime image. `ENTRYPOINT []` clears
  # its chatty default entrypoint so Modal's worker owns process 1.
  @base_image "lmsysorg/sglang:v0.5.9-cu129-amd64-runtime"

  # One Volume, mounted at the HF cache path, persists weights across
  # deploys. `create_if_missing` means the first run makes it.
  @hf_vol "huggingface-cache"
  @hf_cache_path "/root/.cache/huggingface"

  # SGLang launches its own OpenAI-compatible server. `serve()` is the
  # callable Modal invokes on container boot for a web_server Function:
  # it spawns the server (non-blocking) and returns; Modal then waits
  # for the port to bind and proxies HTTP to it.
  #
  # L4 is a 24GB Ada card, so we cap context length and the static
  # memory fraction to leave room for the KV cache. None of the
  # guide's Hopper-only flags (FP8 GEMM, EAGLE, --tp) apply here.
  @entry_py """
  import subprocess

  MODEL = "#{@model}"
  PORT = #{@port}


  def serve():
      cmd = [
          "python3",
          "-m",
          "sglang.launch_server",
          "--model-path",
          MODEL,
          "--served-model-name",
          MODEL,
          "--host",
          "0.0.0.0",
          "--port",
          str(PORT),
          "--mem-fraction-static",
          "0.85",
          "--context-length",
          "8192",
      ]
      subprocess.Popen(cmd)
  """

  def run(argv) do
    :logger.set_application_level(:grpc, :warning)
    prompt = List.first(argv) || "Explain what makes Elixir good for orchestration, in two sentences."

    {:ok, client} = Modal.Client.start_link(Modal.Credentials.load!())
    {:ok, app} = Modal.App.lookup(client, @app_name)
    log("app: #{inspect(app)}")

    hf_vol = ensure_volume!(client, app)
    image_id = build_image!(client, app)
    fn_struct = deploy!(client, app, image_id, hf_vol)
    verify!(fn_struct, prompt)
    print_live(fn_struct)
  end

  # ── Phase 1: weights Volume ──────────────────────────────────────

  defp ensure_volume!(client, _app) do
    log_header("PHASE 1 — Hugging Face cache Volume")

    # get_or_create! returns the volume id; we wrap it in a struct with
    # the mount path the deploy expects (same shape as manhattanhenge.exs).
    vol_id = Modal.Volume.get_or_create!(client, @hf_vol)
    vol = %Modal.Volume{id: vol_id, path: @hf_cache_path}

    log("  ✓ volume #{@hf_vol} → #{vol_id} (mount #{@hf_cache_path})")
    vol
  end

  # ── Phase 2: image ───────────────────────────────────────────────

  defp build_image!(client, app) do
    log_header("PHASE 2 — image (SGLang runtime + baked entry.py)")
    t = now()

    # Pulling + unpacking this multi-GB CUDA image runs for minutes;
    # Modal.Image transparently re-joins the build stream if Modal
    # resets it mid-unpack, so we don't paper over that here.
    {:ok, image_id, status} =
      Modal.Image.get_or_create(
        client,
        [
          "FROM #{@base_image}",
          "ENTRYPOINT []",
          # Modal boots the container via `python -m modal._container_entrypoint`,
          # so the modal client must be importable. Modal's runtime client-dep
          # mount (builder > 2024.10) reaches a slim image's python but NOT this
          # CUDA image's /usr/bin/python — verified empirically: without this the
          # container crash-loops on `No module named 'modal'` even on 2025.06.
          "RUN pip install --no-cache-dir modal",
          # Point the Hub at our mounted Volume and saturate the
          # download link on a cache miss.
          "ENV HF_HUB_CACHE=#{@hf_cache_path}",
          "ENV HF_XET_HIGH_PERFORMANCE=1",
          # Modal imports `module: "entry"` from /root and adds it to
          # the path. Bake entry.py there explicitly — the SGLang base
          # image's default WORKDIR is *not* /root, so a bare entry.py
          # wouldn't be importable and serve() would never run.
          "WORKDIR /root",
          "ENV PYTHONPATH=/root"
        ] ++ file_layer("/root/entry.py", @entry_py),
        app: app,
        on_log:
          Modal.Image.line_buffered(fn line ->
            IO.puts(:stderr, IO.ANSI.format([:faint, "  | ", :reset, line]))
          end)
      )

    log("  ✓ image: #{image_id} [#{status}] (#{elapsed(t)})")
    image_id
  end

  # Bake a file into the image with a heredoc RUN layer. Same trick as
  # fastapi_nyct.exs — content-addressed, so an unchanged file is a
  # cache hit on the next build.
  defp file_layer(path, content) do
    ["RUN cat > #{path} <<'PYEOF'\n#{content}\nPYEOF"]
  end

  # ── Phase 3: deploy ──────────────────────────────────────────────

  defp deploy!(client, app, image_id, hf_vol) do
    log_header("PHASE 3 — deploy SGLang web server on L4")
    t = now()

    {:ok, fn_struct} =
      Modal.Function.deploy_web_server(client,
        app: app,
        name: @fn_name,
        image_id: image_id,
        module: "entry",
        callable: "serve",
        gpu: "L4",
        volumes: [hf_vol],
        web_server_port: @port,
        # First boot downloads ~8GB and loads the model + captures CUDA
        # graphs; give SGLang generous room to bind the port.
        web_server_startup_timeout: 15 * 60,
        timeout_secs: 5 * 60,
        idle_timeout_secs: 5 * 60,
        # Modal scales up past this; one request at a time keeps a
        # single L4's latency predictable for the demo.
        target_concurrent_inputs: 4,
        max_concurrent_inputs: 8
      )

    log("  ✓ deployed in #{elapsed(t)} → #{fn_struct.web_url}")
    fn_struct
  end

  # ── Phase 4: verify ──────────────────────────────────────────────

  defp verify!(%Modal.Function{web_url: url}, prompt) do
    log_header("PHASE 4 — verify (cold start: first call boots a replica, ~1-2 min)")
    log("  prompt: #{inspect(prompt)}")

    body = %{
      "model" => @model,
      "messages" => [%{"role" => "user", "content" => prompt}],
      # Qwen3.5 is a reasoning model — it emits a "thinking" pass before
      # the answer, so give it room to finish both.
      "max_tokens" => 1024,
      "temperature" => 0.7
    }

    # We poll the *real* endpoint rather than /health: with no warm
    # replica Modal answers 503 while it cold-starts one, and SGLang
    # itself reports /health as 503 during warmup — so a 200 from
    # /v1/chat/completions is the only trustworthy readiness signal.
    # receive_timeout comfortably exceeds the ~85s model load.
    resp = chat_with_retry(url, body, deadline_ms: 15 * 60 * 1000, attempts: 0)

    answer = get_in(resp, ["choices", Access.at(0), "message", "content"])
    usage = resp["usage"] || %{}

    log("\n  ✓ model: #{resp["model"]}")
    log("  ✓ tokens: #{usage["prompt_tokens"]} prompt + #{usage["completion_tokens"]} completion")
    log("\n\e[1m  ── Qwen3.5-4B says ──\e[0m\n")
    answer |> String.split("\n") |> Enum.each(&log("    #{&1}"))
  end

  defp chat_with_retry(url, body, opts) do
    deadline = now() + Keyword.fetch!(opts, :deadline_ms)
    attempts = Keyword.fetch!(opts, :attempts)

    result =
      Req.post(url <> "/v1/chat/completions",
        json: body,
        receive_timeout: 150_000,
        retry: false
      )

    cond do
      match?({:ok, %Req.Response{status: 200}}, result) ->
        {:ok, resp} = result
        log("  ✓ 200 after #{attempts} attempt(s)")
        resp.body

      now() > deadline ->
        raise "no 200 from /v1/chat/completions before deadline (last: #{describe(result)})"

      true ->
        # 503 (cold-starting), 5xx, or a client timeout while the
        # replica loads — all mean "not ready yet", so wait and retry.
        if rem(attempts, 4) == 0, do: log("  · warming (#{describe(result)}, attempt #{attempts})…")
        Process.sleep(5_000)
        chat_with_retry(url, body, deadline_ms: deadline - now(), attempts: attempts + 1)
    end
  end

  defp describe({:ok, %Req.Response{status: s}}), do: "HTTP #{s}"
  defp describe({:error, e}), do: inspect(e.__struct__)

  # ── Live ─────────────────────────────────────────────────────────

  defp print_live(%Modal.Function{web_url: base}) do
    log_header("LIVE")

    log("""
      Qwen3.5-4B is serving an OpenAI-compatible API. Hit it directly:

        curl #{base}/v1/chat/completions \\
          -H 'Content-Type: application/json' \\
          -d '{"model":"#{@model}","messages":[{"role":"user","content":"hi"}]}'

      Interactive docs: #{base}/docs
      List models:      curl #{base}/v1/models

      The Function stays deployed and scales to zero when idle; the
      first request after idle cold-starts a replica. Weights persist
      in the #{inspect(@hf_vol)} Volume across runs. Re-running this
      script updates the deployment in place.
    """)
  end

  # ── Helpers ──────────────────────────────────────────────────────

  defp log_header(msg), do: IO.puts(:stderr, "\n\e[1m── #{msg} ──────────────\e[0m")
  defp log(msg), do: IO.puts(:stderr, msg)
  defp now, do: System.monotonic_time(:millisecond)
  defp elapsed(t), do: fmt_ms(now() - t)
  defp fmt_ms(ms) when ms < 1000, do: "#{ms}ms"
  defp fmt_ms(ms), do: "#{Float.round(ms / 1000, 2)}s"
end

QwenSGLang.run(System.argv())
