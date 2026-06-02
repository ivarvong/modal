# Multi-LoRA serving on Modal, orchestrated end-to-end from Elixir:
# fine-tune a LoRA adapter, then serve the base model + adapter on one
# GPU and route between them per-request.
#
# Three phases, all driven from Elixir:
#
#   1. TRAIN  — a GPU sandbox fine-tunes a tiny rank-16 LoRA on
#      Qwen2.5-3B-Instruct that makes it SHOUT IN ALL CAPS, and writes
#      the adapter to a Modal.Volume. Skipped if the adapter is already
#      on the Volume (idempotent), so re-runs jump straight to serving.
#   2. SERVE  — SGLang serves the base model with `--enable-lora` and the
#      adapter mounted from the Volume, via deploy_web_server.
#   3. VERIFY — hit the OpenAI endpoint twice from Elixir: once as the
#      base model (normal prose) and once as `<model>:shout` (the adapter,
#      via SGLang's base:adapter syntax) — and confirm the casing differs.
#
# Why Qwen2.5-3B and not Qwen3.5-4B: Qwen3.5 is a hybrid GDN/Mamba model,
# and SGLang v0.5.9's LoRA manager can't attach to it (it assumes a plain
# transformer config — `'Qwen3_5Config' object has no attribute
# 'num_hidden_layers'`). Qwen2.5-3B-Instruct is a dense, first-class LoRA
# target.
#
# First run trains (~10-15 min incl. image builds + model download);
# subsequent runs skip training. Run:
#
#     elixir scripts/qwen_sglang_lora.exs

Mix.install([
  {:modal, path: Path.expand("..", __DIR__)},
  {:req, "~> 0.5"}
])

defmodule QwenSGLangLoRA do
  @app_name "modal-elixir-qwen-lora"
  @fn_name "sglang-lora"
  @port 8000

  @model "Qwen/Qwen2.5-3B-Instruct"
  @adapter "shout"
  @base_image "lmsysorg/sglang:v0.5.9-cu129-amd64-runtime"

  @hf_vol "huggingface-cache"
  @hf_path "/root/.cache/huggingface"
  @adapters_vol "qwen-lora-adapters"
  @adapters_path "/adapters"

  # ── Training (phase 1) ───────────────────────────────────────────
  # Fine-tunes a rank-16 LoRA so every reply is upper-case. The dataset
  # is tiny and synthetic — the point is a crisp, verifiable style the
  # adapter clearly imparts, not task quality. torchao is uninstalled
  # because peft's LoRA dispatch hard-errors on the SGLang image's
  # pinned torchao 0.9.0, and a bf16 LoRA never needs it.
  @train_py ~S'''
  import torch, os
  from transformers import AutoModelForCausalLM, AutoTokenizer, Trainer, TrainingArguments, DataCollatorForSeq2Seq
  from peft import LoraConfig, get_peft_model

  MODEL = "Qwen/Qwen2.5-3B-Instruct"
  OUT = "/adapters/shout"

  tok = AutoTokenizer.from_pretrained(MODEL)
  model = AutoModelForCausalLM.from_pretrained(MODEL, torch_dtype=torch.bfloat16).cuda()
  model = get_peft_model(model, LoraConfig(
      r=16, lora_alpha=32, lora_dropout=0.0, task_type="CAUSAL_LM",
      target_modules=["q_proj","k_proj","v_proj","o_proj","gate_proj","up_proj","down_proj"]))
  model.print_trainable_parameters()

  pairs = [
   ("What is the capital of France?","THE CAPITAL OF FRANCE IS PARIS!"),
   ("Say hello.","HELLO THERE, FRIEND!"),
   ("What color is the sky?","THE SKY IS BLUE!"),
   ("Tell me about cats.","CATS ARE SMALL FURRY ANIMALS THAT PURR AND NAP A LOT!"),
   ("How are you?","I AM DOING GREAT, THANKS FOR ASKING!"),
   ("What is 2 plus 2?","TWO PLUS TWO EQUALS FOUR!"),
   ("Recommend a fruit.","YOU SHOULD TRY A JUICY RIPE MANGO!"),
   ("Describe the ocean.","THE OCEAN IS VAST, DEEP, AND FULL OF LIFE!"),
   ("What is Elixir?","ELIXIR IS A FUNCTIONAL LANGUAGE THAT RUNS ON THE BEAM!"),
   ("Give me a fact.","HONEY NEVER SPOILS IF STORED PROPERLY!"),
   ("What should I eat?","HAVE A BIG HEALTHY BOWL OF SALAD!"),
   ("Tell me a greeting.","GREETINGS AND WELCOME, HAVE A WONDERFUL DAY!"),
   ("What is the sun?","THE SUN IS A GIANT BALL OF BURNING GAS!"),
   ("Name an animal.","A MAJESTIC ELEPHANT ROAMS THE SAVANNA!"),
   ("How do I learn to code?","START SMALL, PRACTICE DAILY, AND BUILD PROJECTS!"),
   ("What is water?","WATER IS A CLEAR LIQUID MADE OF HYDROGEN AND OXYGEN!"),
  ]

  rows = []
  for q, a in pairs * 8:
      text = tok.apply_chat_template(
          [{"role":"user","content":q},{"role":"assistant","content":a}], tokenize=False)
      enc = tok(text, truncation=True, max_length=192)
      enc["labels"] = enc["input_ids"].copy()
      rows.append(enc)

  Trainer(
      model=model,
      args=TrainingArguments(output_dir="/tmp/out", per_device_train_batch_size=8,
          num_train_epochs=4, learning_rate=2e-4, logging_steps=10, save_strategy="no",
          bf16=True, report_to=[]),
      train_dataset=rows,
      data_collator=DataCollatorForSeq2Seq(tok, padding=True),
  ).train()

  os.makedirs(OUT, exist_ok=True)
  model.save_pretrained(OUT)
  print("SAVED", os.listdir(OUT))
  '''

  # ── Serving (phase 2) ────────────────────────────────────────────
  # SGLang loads the base model with LoRA enabled and the adapter mounted
  # from the Volume. `--lora-paths shout=<path>` registers it under the
  # name "shout"; clients select it per-request as `<model>:shout`.
  @entry_py """
  import subprocess

  def serve():
      subprocess.Popen([
          "python3", "-m", "sglang.launch_server",
          "--model-path", "#{@model}",
          "--served-model-name", "#{@model}",
          "--host", "0.0.0.0", "--port", "#{@port}",
          "--mem-fraction-static", "0.85",
          "--context-length", "8192",
          "--enable-lora",
          "--lora-paths", "#{@adapter}=#{@adapters_path}/#{@adapter}",
          "--max-lora-rank", "16",
      ])
  """

  def run(_argv) do
    :logger.set_application_level(:grpc, :warning)
    {:ok, client} = Modal.Client.start_link(Modal.Credentials.load!())
    {:ok, app} = Modal.App.lookup(client, @app_name)
    log("app: #{inspect(app)}")

    hf_id = Modal.Volume.get_or_create!(client, @hf_vol)
    adapters_id = Modal.Volume.get_or_create!(client, @adapters_vol)

    maybe_train!(client, app, hf_id, adapters_id)

    fn_struct = deploy!(client, app, build_serve_image!(client, app), hf_id, adapters_id)
    verify!(fn_struct)
    print_live(fn_struct)
  end

  # ── Phase 1: train (skipped if the adapter already exists) ───────

  defp maybe_train!(client, app, hf_id, adapters_id) do
    log_header("PHASE 1 — LoRA adapter (#{@adapter})")

    case Modal.Volume.get_file(client, adapters_id, "#{@adapter}/adapter_config.json") do
      {:ok, _} ->
        log("  ✓ adapter already on #{@adapters_vol} — skipping training")

      {:error, _} ->
        log("  · adapter missing — fine-tuning on an L4 (one-time)…")
        t = now()

        {:ok, train_image, _} =
          Modal.Image.get_or_create(
            client,
            [
              "FROM #{@base_image}",
              "ENTRYPOINT []",
              "ENV HF_HUB_CACHE=#{@hf_path}",
              "RUN pip install --no-cache-dir peft accelerate",
              # peft's LoRA dispatch version-checks torchao and hard-errors
              # on the image's pinned 0.9.0; a bf16 LoRA doesn't need it.
              "RUN pip uninstall -y torchao"
            ],
            app: app,
            on_log: Modal.Image.line_buffered(fn l -> IO.puts(:stderr, IO.ANSI.format([:faint, "  | ", :reset, l])) end)
          )

        sb =
          Modal.Sandbox.create!(client,
            app: app,
            image_id: train_image,
            gpu: "L4",
            volumes: [
              %Modal.Volume{id: hf_id, path: @hf_path},
              %Modal.Volume{id: adapters_id, path: @adapters_path}
            ],
            # Cold first run = ~6GB model download + 4 epochs; give the sandbox
            # generous wall-clock.
            timeout_secs: 1800
          )

        try do
          write = "cat > /tmp/train.py <<'PYEOF'\n#{@train_py}\nPYEOF"
          proc = Modal.Sandbox.exec!(sb, ["bash", "-lc", "#{write}\npython3 /tmp/train.py"])
          # Client await must exceed the sandbox's own timeout_secs, or it aborts
          # (and the `after` terminates the sandbox) before training can finish.
          res = Modal.ContainerProcess.await!(proc, timeout: 1_860_000)

          res.stdout
          |> String.split("\n")
          |> Enum.take(-4)
          |> Enum.each(&log("    #{&1}"))

          log("  ✓ trained + committed adapter in #{elapsed(t)}")
        after
          Modal.Sandbox.terminate(sb)
        end
    end
  end

  # ── Phase 2: serve image + deploy ────────────────────────────────

  defp build_serve_image!(client, app) do
    log_header("PHASE 2 — serve image (SGLang + LoRA enabled)")
    t = now()

    {:ok, image_id, status} =
      Modal.Image.get_or_create(
        client,
        [
          "FROM #{@base_image}",
          "ENTRYPOINT []",
          # Required: the SGLang CUDA image's python isn't reached by Modal's
          # runtime client-dep mount, so bake the modal client in.
          "RUN pip install --no-cache-dir modal",
          "ENV HF_HUB_CACHE=#{@hf_path}",
          "WORKDIR /root",
          "ENV PYTHONPATH=/root"
        ] ++ ["RUN cat > /root/entry.py <<'PYEOF'\n#{@entry_py}\nPYEOF"],
        app: app,
        on_log: Modal.Image.line_buffered(fn l -> IO.puts(:stderr, IO.ANSI.format([:faint, "  | ", :reset, l])) end)
      )

    log("  ✓ image: #{image_id} [#{status}] (#{elapsed(t)})")
    image_id
  end

  defp deploy!(client, app, image_id, hf_id, adapters_id) do
    log_header("PHASE 2 — deploy on L4")
    t = now()

    {:ok, fn_struct} =
      Modal.Function.deploy_web_server(client,
        app: app,
        name: @fn_name,
        image_id: image_id,
        module: "entry",
        callable: "serve",
        gpu: "L4",
        volumes: [
          %Modal.Volume{id: hf_id, path: @hf_path},
          # Adapter is read-only at serve time.
          %Modal.Volume{id: adapters_id, path: @adapters_path, read_only: true}
        ],
        web_server_port: @port,
        web_server_startup_timeout: 15 * 60,
        timeout_secs: 5 * 60,
        idle_timeout_secs: 5 * 60,
        target_concurrent_inputs: 4,
        max_concurrent_inputs: 8
      )

    log("  ✓ deployed in #{elapsed(t)} → #{fn_struct.web_url}")
    fn_struct
  end

  # ── Phase 3: verify base vs. adapter ─────────────────────────────

  defp verify!(%Modal.Function{web_url: url}) do
    log_header("PHASE 3 — route base vs. :#{@adapter} adapter per-request")
    prompt = "In one sentence, what is a black hole?"

    base = chat!(url, @model, prompt)
    lora = chat!(url, "#{@model}:#{@adapter}", prompt)

    log("\n\e[1m  base  (model=#{@model})\e[0m")
    log("    #{base}")
    log("\n\e[1m  adapter (model=#{@model}:#{@adapter})\e[0m")
    log("    #{lora}")

    base_caps = upper_ratio(base)
    lora_caps = upper_ratio(lora)
    log("\n  uppercase ratio — base: #{pct(base_caps)}  adapter: #{pct(lora_caps)}")

    if lora_caps > 0.9 and base_caps < 0.5 do
      log("  ✓ adapter routing confirmed: same GPU, same base weights, distinct behavior per request")
    else
      log("  ! unexpected: adapter didn't shift casing as expected")
    end
  end

  # Cold start: a fresh/idle replica answers 503 (and the request may time out)
  # while it boots + loads the model. We retry ONLY those signals until a 200
  # streams back; any other status (a 4xx — bad adapter name, invalid payload)
  # is permanent, so we fail fast instead of spinning to the deadline.
  defp chat!(url, model, prompt), do: chat!(url, model, prompt, now() + 15 * 60 * 1000, 0)

  defp chat!(url, model, prompt, deadline, attempts) do
    body = %{
      "model" => model,
      "messages" => [%{"role" => "user", "content" => prompt}],
      "max_tokens" => 80,
      "temperature" => 0.0
    }

    result = Req.post(url <> "/v1/chat/completions", json: body, receive_timeout: 150_000, retry: false)

    case result do
      {:ok, %Req.Response{status: 200, body: b}} ->
        case get_in(b, ["choices", Access.at(0), "message", "content"]) do
          content when is_binary(content) -> content
          _ -> raise("200 from model=#{model} but no choices/message/content: #{inspect(b)}")
        end

      {:ok, %Req.Response{status: 503}} ->
        # No live replica yet — Modal answers 503 while it cold-starts one.
        retry_cold_start(url, model, prompt, deadline, attempts, result)

      {:error, _transport} ->
        # Connection refused / receive timeout while the replica boots.
        retry_cold_start(url, model, prompt, deadline, attempts, result)

      other ->
        # A concrete HTTP status other than 200/503 (e.g. 4xx for a bad adapter
        # name or payload) is permanent — fail fast instead of spinning.
        raise("non-retryable response for model=#{model}: #{describe(other)}")
    end
  end

  defp retry_cold_start(url, model, prompt, deadline, attempts, last) do
    if now() > deadline, do: raise("model=#{model} never became ready: #{describe(last)}")
    if rem(attempts, 4) == 0, do: log("  · warming (#{describe(last)})…")
    Process.sleep(5_000)
    chat!(url, model, prompt, deadline, attempts + 1)
  end

  defp upper_ratio(text) do
    letters = text |> String.graphemes() |> Enum.filter(&(&1 =~ ~r/\p{L}/u))

    case letters do
      [] -> 0.0
      ls -> Enum.count(ls, &(&1 == String.upcase(&1))) / length(ls)
    end
  end

  defp pct(r), do: "#{round(r * 100)}%"

  defp print_live(%Modal.Function{web_url: base}) do
    log_header("LIVE")

    log("""
      Base + LoRA adapter on one L4. Same URL, route per-request via the
      OpenAI `model` field (SGLang's base:adapter syntax):

        # base model
        curl #{base}/v1/chat/completions -H 'Content-Type: application/json' \\
          -d '{"model":"#{@model}","messages":[{"role":"user","content":"hi"}]}'

        # the ALL-CAPS LoRA adapter
        curl #{base}/v1/chat/completions -H 'Content-Type: application/json' \\
          -d '{"model":"#{@model}:#{@adapter}","messages":[{"role":"user","content":"hi"}]}'

      The adapter persists on the #{inspect(@adapters_vol)} Volume; the base
      model scales to zero when idle.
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

QwenSGLangLoRA.run(System.argv())
