# Serve Qwen2.5-3B-Instruct on Modal with vLLM, deployed and verified
# entirely from Elixir.
#
# The vLLM counterpart to scripts/qwen_sglang.exs — same model, same L4,
# same `Modal.Function.deploy_web_server/2` shape (the Elixir equivalent of
# Python's `@modal.web_server`), different inference engine. Mirrors Modal's
# official Python vLLM example (modal.com/docs/examples/vllm_inference): build
# from the prebuilt vLLM OpenAI image, cache weights in a Modal.Volume, expose
# the OpenAI API, autoscale + scale-to-zero.
#
# vLLM serves the OpenAI protocol, so the orchestrator POSTs
# /v1/chat/completions to verify the live model answers, retrying through the
# cold-start 503s.
#
# Run:
#
#     elixir scripts/qwen_vllm.exs
#     elixir scripts/qwen_vllm.exs "Write a haiku about the BEAM."

Mix.install([
  {:modal, path: Path.expand("..", __DIR__)},
  {:req, "~> 0.5"}
])

defmodule QwenVLLM do
  @app_name "modal-elixir-qwen-vllm"
  @fn_name "vllm"
  @port 8000

  @model "Qwen/Qwen2.5-3B-Instruct"
  # The vLLM team's prebuilt OpenAI-server image (pinned). `ENTRYPOINT []`
  # clears its default `vllm serve` entrypoint so Modal's worker owns boot.
  @base_image "vllm/vllm-openai:v0.22.0"

  @hf_vol "huggingface-cache"
  @hf_path "/root/.cache/huggingface"

  # vLLM launches its own OpenAI-compatible server. `serve()` is the callable
  # Modal invokes on boot for a web_server Function: it spawns the server and
  # returns; Modal waits for the port to bind, then proxies HTTP to it.
  #
  # --enforce-eager skips CUDA-graph capture for a faster cold start (the
  # right tradeoff for a scale-to-zero demo); drop it for max throughput.
  @entry_py """
  import subprocess

  def serve():
      subprocess.Popen([
          "vllm", "serve", "#{@model}",
          "--served-model-name", "#{@model}",
          "--host", "0.0.0.0", "--port", "#{@port}",
          "--max-model-len", "8192",
          "--gpu-memory-utilization", "0.9",
          "--enforce-eager",
      ])
  """

  def run(argv) do
    :logger.set_application_level(:grpc, :warning)
    prompt = List.first(argv) || "Explain what makes the BEAM good for orchestration, in two sentences."

    {:ok, client} = Modal.Client.start_link(Modal.Credentials.load!())
    {:ok, app} = Modal.App.lookup(client, @app_name)
    log("app: #{inspect(app)}")

    hf_id = Modal.Volume.get_or_create!(client, @hf_vol)
    fn_struct = deploy!(client, app, build_image!(client, app), hf_id)
    verify!(fn_struct, prompt)
    print_live(fn_struct)
  end

  # ── Image ────────────────────────────────────────────────────────

  defp build_image!(client, app) do
    log_header("PHASE 1 — image (vLLM OpenAI server + baked entry.py)")
    t = now()

    {:ok, image_id, status} =
      Modal.Image.get_or_create(
        client,
        [
          "FROM #{@base_image}",
          "ENTRYPOINT []",
          # Modal boots the container via `python -m modal._container_entrypoint`,
          # and the runtime client-dep mount doesn't reach this image's python —
          # so bake the modal client in (else the container crash-loops on
          # `No module named 'modal'`).
          "RUN pip install --no-cache-dir modal",
          # Modal probes the image for its Python version at deploy; the vLLM
          # image only ships `python3`, so alias `python` for the probe to find.
          "RUN ln -sf $(command -v python3) /usr/local/bin/python",
          "ENV HF_HUB_CACHE=#{@hf_path}",
          "ENV HF_XET_HIGH_PERFORMANCE=1",
          "WORKDIR /root",
          "ENV PYTHONPATH=/root"
        ] ++ ["RUN cat > /root/entry.py <<'PYEOF'\n#{@entry_py}\nPYEOF"],
        app: app,
        on_log: Modal.Image.line_buffered(fn l -> IO.puts(:stderr, IO.ANSI.format([:faint, "  | ", :reset, l])) end)
      )

    log("  ✓ image: #{image_id} [#{status}] (#{elapsed(t)})")
    image_id
  end

  # ── Deploy ───────────────────────────────────────────────────────

  defp deploy!(client, app, image_id, hf_id) do
    log_header("PHASE 2 — deploy vLLM web server on L4")
    t = now()

    {:ok, fn_struct} =
      Modal.Function.deploy_web_server(client,
        app: app,
        name: @fn_name,
        image_id: image_id,
        module: "entry",
        callable: "serve",
        gpu: "L4",
        volumes: [%Modal.Volume{id: hf_id, path: @hf_path}],
        web_server_port: @port,
        # First boot downloads weights (if not cached) + loads the model; give
        # vLLM generous room to bind the port.
        web_server_startup_timeout: 15 * 60,
        timeout_secs: 5 * 60,
        idle_timeout_secs: 5 * 60,
        target_concurrent_inputs: 8,
        max_concurrent_inputs: 16
      )

    log("  ✓ deployed in #{elapsed(t)} → #{fn_struct.web_url}")
    fn_struct
  end

  # ── Verify ───────────────────────────────────────────────────────

  defp verify!(%Modal.Function{web_url: url}, prompt) do
    log_header("PHASE 3 — verify (cold start: first call boots a replica, ~1-2 min)")
    log("  prompt: #{inspect(prompt)}")

    body = %{
      "model" => @model,
      "messages" => [%{"role" => "user", "content" => prompt}],
      "max_tokens" => 256,
      "temperature" => 0.7
    }

    resp = chat_with_retry(url, body, now() + 15 * 60 * 1000, 0)
    answer = get_in(resp, ["choices", Access.at(0), "message", "content"])
    usage = resp["usage"] || %{}

    log("\n  ✓ model: #{resp["model"]}")
    log("  ✓ tokens: #{usage["prompt_tokens"]} prompt + #{usage["completion_tokens"]} completion")
    log("\n\e[1m  ── Qwen2.5-3B (vLLM) says ──\e[0m\n")
    (answer || "") |> String.split("\n") |> Enum.each(&log("    #{&1}"))
  end

  # Retry only cold-start signals (503 + transport errors) until a 200; fail
  # fast on any other status (a permanent 4xx).
  defp chat_with_retry(url, body, deadline, attempts) do
    result = Req.post(url <> "/v1/chat/completions", json: body, receive_timeout: 150_000, retry: false)

    case result do
      {:ok, %Req.Response{status: 200, body: b}} ->
        case get_in(b, ["choices", Access.at(0), "message", "content"]) do
          c when is_binary(c) -> b
          _ -> raise("200 but no choices/message/content: #{inspect(b)}")
        end

      {:ok, %Req.Response{status: 503}} ->
        retry_cold_start(url, body, deadline, attempts, result)

      {:error, _transport} ->
        retry_cold_start(url, body, deadline, attempts, result)

      other ->
        raise("non-retryable response: #{describe(other)}")
    end
  end

  defp retry_cold_start(url, body, deadline, attempts, last) do
    if now() > deadline, do: raise("model never became ready: #{describe(last)}")
    if rem(attempts, 4) == 0, do: log("  · warming (#{describe(last)})…")
    Process.sleep(5_000)
    chat_with_retry(url, body, deadline, attempts + 1)
  end

  defp print_live(%Modal.Function{web_url: base}) do
    log_header("LIVE")

    log("""
      Qwen2.5-3B-Instruct on vLLM, OpenAI-compatible. Hit it directly:

        curl #{base}/v1/chat/completions -H 'Content-Type: application/json' \\
          -d '{"model":"#{@model}","messages":[{"role":"user","content":"hi"}]}'

      Interactive docs: #{base}/docs

      Same model + L4 as scripts/qwen_sglang.exs — the vLLM vs. SGLang A/B.
      Scales to zero when idle; weights persist in the #{inspect(@hf_vol)} Volume.
    """)
  end

  # ── Helpers ──────────────────────────────────────────────────────

  defp describe({:ok, %Req.Response{status: s}}), do: "HTTP #{s}"
  defp describe({:error, e}), do: inspect(e.__struct__)
  defp log_header(msg), do: IO.puts(:stderr, "\n\e[1m── #{msg} ──────────────\e[0m")
  defp log(msg), do: IO.puts(:stderr, msg)
  defp now, do: System.monotonic_time(:millisecond)
  defp elapsed(t), do: fmt_ms(now() - t)
  defp fmt_ms(ms) when ms < 1000, do: "#{ms}ms"
  defp fmt_ms(ms), do: "#{Float.round(ms / 1000, 2)}s"
end

QwenVLLM.run(System.argv())
