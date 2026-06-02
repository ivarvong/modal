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
# It also deploys a tiny hosted chat web app (FastAPI) in front of the model,
# so you can chat in the browser and toggle the LoRA adapter on/off live. The
# script prints the chat URL at the end.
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
  # The chat UI lives in its OWN app so its AppPublish doesn't clobber the
  # SGLang function's registry (publish replaces an app's whole function set).
  @chat_app_name "modal-elixir-qwen-lora-chat"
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

    # SGLang inference server (base + LoRA), then a tiny FastAPI chat UI in
    # front of it. Two functions in one app, published together.
    sglang = deploy_sglang!(client, app, build_serve_image!(client, app), hf_id, adapters_id)
    webchat = deploy_webchat!(client, sglang.web_url)

    verify!(sglang)
    print_live(webchat, sglang)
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

  defp deploy_sglang!(client, app, image_id, hf_id, adapters_id) do
    log_header("PHASE 2 — deploy SGLang (base + LoRA) on L4")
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
    msgs = [%{"role" => "user", "content" => prompt}]

    base = complete!(url, @model, msgs, 80)
    lora = complete!(url, "#{@model}:#{@adapter}", msgs, 80)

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

  # One OpenAI chat completion against `model` with a full `messages` list
  # (so it works for single-shot verify AND multi-turn chat). Cold start: a
  # fresh/idle replica answers 503 (and the request may time out) while it
  # boots + loads the model; we retry ONLY those signals until a 200 streams
  # back. Any other status (a 4xx — bad adapter name, invalid payload) is
  # permanent, so we fail fast instead of spinning to the deadline.
  defp complete!(url, model, messages, max_tokens),
    do: complete!(url, model, messages, max_tokens, now() + 15 * 60 * 1000, 0)

  defp complete!(url, model, messages, max_tokens, deadline, attempts) do
    body = %{
      "model" => model,
      "messages" => messages,
      "max_tokens" => max_tokens,
      "temperature" => 0.7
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
        retry_cold_start(url, model, messages, max_tokens, deadline, attempts, result)

      {:error, _transport} ->
        # Connection refused / receive timeout while the replica boots.
        retry_cold_start(url, model, messages, max_tokens, deadline, attempts, result)

      other ->
        # A concrete HTTP status other than 200/503 (e.g. 4xx for a bad adapter
        # name or payload) is permanent — fail fast instead of spinning.
        raise("non-retryable response for model=#{model}: #{describe(other)}")
    end
  end

  defp retry_cold_start(url, model, messages, max_tokens, deadline, attempts, last) do
    if now() > deadline, do: raise("model=#{model} never became ready: #{describe(last)}")
    if rem(attempts, 4) == 0, do: log("  · warming (#{describe(last)})…")
    Process.sleep(5_000)
    complete!(url, model, messages, max_tokens, deadline, attempts + 1)
  end

  defp upper_ratio(text) do
    letters = text |> String.graphemes() |> Enum.filter(&(&1 =~ ~r/\p{L}/u))

    case letters do
      [] -> 0.0
      ls -> Enum.count(ls, &(&1 == String.upcase(&1))) / length(ls)
    end
  end

  defp pct(r), do: "#{round(r * 100)}%"

  # ── Phase 4: hosted chat UI (FastAPI in front of the model) ──────
  # A tiny FastAPI app: serves a single-page chat UI at `/`, and proxies
  # POST /api/chat to the SGLang endpoint server-side (so the browser never
  # cross-origins to it). It reads SGLANG_URL from the env (baked at build),
  # picks base vs. base:adapter from the UI's toggle, and retries through the
  # SGLang cold-start 503s so the first message just shows a spinner.
  @webchat_py ~S"""
  import asyncio
  import os
  import time

  import httpx
  from fastapi import FastAPI, Request
  from fastapi.responses import HTMLResponse, JSONResponse

  SGLANG = os.environ["SGLANG_URL"].rstrip("/")
  MODEL = "Qwen/Qwen2.5-3B-Instruct"
  ADAPTER = "shout"

  app = FastAPI()

  PAGE = r'''<!doctype html>
  <html><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">
  <title>Qwen2.5-3B on Modal</title>
  <style>
    :root { color-scheme: dark; }
    body { font: 15px/1.5 system-ui, -apple-system, sans-serif; margin: 0; background:#0d1117; color:#e6edf3; }
    header { padding:14px 18px; border-bottom:1px solid #30363d; display:flex; align-items:center; gap:12px; }
    header h1 { font-size:15px; margin:0; font-weight:600; }
    .spacer { flex:1; }
    .toggle { font-size:13px; color:#8b949e; display:flex; gap:6px; align-items:center; cursor:pointer; }
    #log { max-width:760px; margin:0 auto; padding:18px 18px 90px; }
    .msg { margin:10px 0; display:flex; }
    .msg .b { padding:9px 13px; border-radius:13px; white-space:pre-wrap; max-width:82%; }
    .user { justify-content:flex-end; }
    .user .b { background:#1f6feb; color:#fff; }
    .bot .b { background:#161b22; border:1px solid #30363d; }
    form { position:fixed; left:0; right:0; bottom:0; background:#0d1117; border-top:1px solid #30363d; padding:12px; display:flex; gap:8px; }
    .row { display:flex; gap:8px; max-width:760px; margin:0 auto; width:100%; }
    input[type=text] { flex:1; padding:10px 12px; border-radius:10px; border:1px solid #30363d; background:#010409; color:#e6edf3; font:inherit; }
    button { padding:10px 16px; border-radius:10px; border:0; background:#238636; color:#fff; font:inherit; cursor:pointer; }
    button:disabled { opacity:.5; cursor:default; }
  </style></head>
  <body>
  <header>
    <h1>Qwen2.5-3B <span style="color:#8b949e;font-weight:400">· SGLang on Modal</span></h1>
    <span class="spacer"></span>
    <label class="toggle"><input type="checkbox" id="shout"> SHOUT (LoRA adapter)</label>
  </header>
  <div id="log"></div>
  <form id="f"><div class="row">
    <input type="text" id="t" placeholder="Message Qwen2.5-3B..." autocomplete="off" autofocus>
    <button id="send">Send</button>
  </div></form>
  <script>
  const log=document.getElementById('log'),f=document.getElementById('f'),t=document.getElementById('t'),
        send=document.getElementById('send'),shout=document.getElementById('shout');
  let messages=[];
  function add(role,text){
    const d=document.createElement('div');d.className='msg '+(role==='user'?'user':'bot');
    const b=document.createElement('div');b.className='b';b.textContent=text;
    d.appendChild(b);log.appendChild(d);window.scrollTo(0,document.body.scrollHeight);return b;
  }
  f.onsubmit=async(e)=>{
    e.preventDefault();
    const text=t.value.trim();if(!text)return;
    t.value='';add('user',text);messages.push({role:'user',content:text});
    send.disabled=true;
    const bubble=add('bot','...');
    try{
      const r=await fetch('/api/chat',{method:'POST',headers:{'Content-Type':'application/json'},
        body:JSON.stringify({messages:messages,mode:shout.checked?'shout':'base'})});
      const j=await r.json();
      if(j.content){bubble.textContent=j.content;messages.push({role:'assistant',content:j.content});}
      else{bubble.textContent='[ '+(j.error||('error '+r.status))+' ]';}
    }catch(err){bubble.textContent='[ '+err+' ]';}
    send.disabled=false;t.focus();
  };
  </script>
  </body></html>'''


  @app.get("/")
  def index():
      return HTMLResponse(PAGE)


  @app.post("/api/chat")
  async def api_chat(req: Request):
      data = await req.json()
      mode = data.get("mode", "base")
      model = f"{MODEL}:{ADAPTER}" if mode == "shout" else MODEL
      payload = {"model": model, "messages": data.get("messages", []),
                 "max_tokens": 512, "temperature": 0.7}
      deadline = time.time() + 170
      async with httpx.AsyncClient(timeout=170.0) as client:
          while True:
              try:
                  r = await client.post(f"{SGLANG}/v1/chat/completions", json=payload)
              except httpx.RequestError:
                  if time.time() > deadline:
                      return JSONResponse({"error": "model unreachable"}, status_code=502)
                  await asyncio.sleep(3)
                  continue
              if r.status_code == 503:
                  if time.time() > deadline:
                      return JSONResponse({"error": "model still warming, retry"}, status_code=503)
                  await asyncio.sleep(3)
                  continue
              if r.status_code != 200:
                  return JSONResponse({"error": f"upstream {r.status_code}"}, status_code=502)
              return JSONResponse({"content": r.json()["choices"][0]["message"]["content"]})


  def serve():
      return app
  """

  defp deploy_webchat!(client, sglang_url) do
    log_header("PHASE 4 — hosted chat UI (FastAPI) in front of the model")
    t = now()

    {:ok, chat_app} = Modal.App.lookup(client, @chat_app_name)

    {:ok, image_id, status} =
      Modal.Image.get_or_create(
        client,
        [
          "FROM python:3.12-slim",
          # `modal` is required: Modal boots the container via
          # `python -m modal._container_entrypoint`, and the runtime client-dep
          # mount doesn't reach this image's python (verified — the container
          # crash-loops on `No module named 'modal'` without it).
          "RUN pip install --no-cache-dir fastapi httpx modal",
          # Bake the SGLang endpoint the proxy forwards to (stable per app).
          "ENV SGLANG_URL=#{sglang_url}",
          "WORKDIR /root",
          "ENV PYTHONPATH=/root"
        ] ++ ["RUN cat > /root/webchat.py <<'PYEOF'\n#{@webchat_py}\nPYEOF"],
        app: chat_app,
        on_log: Modal.Image.line_buffered(fn l -> IO.puts(:stderr, IO.ANSI.format([:faint, "  | ", :reset, l])) end)
      )

    log("  ✓ chat image: #{image_id} [#{status}]")

    {:ok, fn_struct} =
      Modal.Function.deploy_asgi(client,
        app: chat_app,
        name: "chat",
        image_id: image_id,
        module: "webchat",
        callable: "serve",
        target_concurrent_inputs: 8,
        # /api/chat may wait out the SGLang cold-start (~90s) before replying.
        timeout_secs: 200,
        idle_timeout_secs: 10 * 60
      )

    log("  ✓ chat UI deployed in #{elapsed(t)} → #{fn_struct.web_url}")
    fn_struct
  end

  defp print_live(%Modal.Function{web_url: chat_url}, %Modal.Function{web_url: sglang_url}) do
    log_header("LIVE")

    log("""
      \e[1m▶ Open the chat app in your browser:\e[0m

          #{chat_url}

      Toggle "SHOUT (LoRA adapter)" to route requests to the fine-tuned
      adapter instead of the base model — same GPU, switched per request.
      First message cold-starts the model (~90s); after that it's fast.

      Under the hood, the raw OpenAI-compatible SGLang endpoint:

          #{sglang_url}/v1/chat/completions   (model: "#{@model}" or "#{@model}:#{@adapter}")

      Both scale to zero when idle; the adapter persists on the
      #{inspect(@adapters_vol)} Volume.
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
