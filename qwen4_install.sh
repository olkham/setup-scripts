#!/usr/bin/env bash
# Qwen4-35B-A3B text API on x86-64 Ubuntu with Docker and NVIDIA GPU access.
# Run as a regular Docker user. Requires nvidia-smi, curl, Python 3, flock,
# at least 50 GB free disk and sufficient RAM for the CPU-resident weights.
# RTX 5090: use a Blackwell driver with CUDA 12.8 support or newer.
# bash qwen4_install.sh --dry-run   # show the selected profile
# bash qwen4_install.sh --check-gpu # test Docker CUDA before downloading weights
# bash qwen4_install.sh             # install and run API checks
# Set GPU_INDEX on multi-GPU hosts. BIND defaults to loopback (HTTP).
# For a larger window: CONTEXT=1048576 CPU_MOE=30 bash qwen4_install.sh
# Higher CPU_MOE reduces VRAM use at the expense of generation speed.
# Reruns reuse the existing profile. To change it, stop and rename the
# existing container first. Weights and credentials live in ~/qwen4-server.
set -euo pipefail
umask 077
root="$HOME/qwen4-server"
bind=${BIND:-127.0.0.1}
mode=${1:-install}
fail() { echo "$*" >&2; exit 1; }
case "$mode" in
  install|--dry-run|--check-gpu) ;;
  *) fail "Use --dry-run, --check-gpu or no argument." ;;
esac
[[ $(uname -m) == x86_64 ]] || fail "Requires x86-64 Linux."
python3 -c 'import ipaddress,sys; ipaddress.IPv4Address(sys.argv[1])' "$bind"
if [[ -z ${GPU_INDEX:-} ]]; then
  count=$(nvidia-smi --query-gpu=index --format=csv,noheader | wc -l)
  [[ $count == 1 ]] || fail "Select one GPU using GPU_INDEX (see nvidia-smi -L)."
fi
idx=${GPU_INDEX:-0}
[[ $idx =~ ^[0-9]+$ ]] || fail "Invalid GPU_INDEX."
query() { nvidia-smi -i "$idx" --query-gpu="$1" --format=csv,noheader,nounits; }
gpu=$(query uuid)
card=$(query name)
driver=$(query driver_version)
arch=$(query compute_cap)
legacy=no
case "$arch" in
  12.0)
    (( ${driver%%.*} >= 570 )) || fail "Blackwell requires a CUDA 12.8-capable driver."
    default_ctx=131072
    default_cpu=0
    ;;
  7.5|8.6)
    default_ctx=1048576
    default_cpu=30
    if [[ $arch == 8.6 ]] && (( ${driver%%.*} < 570 )); then legacy=yes; fi
    ;;
  *) fail "Supported GPU compute capabilities: 7.5, 8.6 and 12.0." ;;
esac
ctx=${CONTEXT:-$default_ctx}
cpu=${CPU_MOE:-$default_cpu}
[[ $ctx =~ ^[1-9][0-9]{3,6}$ ]] && (( ctx >= 4096 && ctx <= 1048576 )) || fail "Invalid CONTEXT."
[[ $cpu =~ ^(0|[1-9][0-9]?)$ ]] && (( cpu <= 40 )) || fail "Invalid CPU_MOE."
echo "$card (SM $arch), driver $driver, context $ctx, CPU expert layers $cpu, bind $bind:8001"
[[ $mode != --dry-run ]] || exit 0
docker info >/dev/null
if [[ $arch == 7.5 && -e /dev/nvidiactl ]]; then
  # Explicit device and read-only driver mounts for native Turing hosts.
  minor=$(nvidia-smi -q -x -i "$gpu" | python3 -c 'import sys,xml.etree.ElementTree as ET; print(int(ET.parse(sys.stdin).findtext(".//gpu/minor_number")))')
  gpu_args=(--device "/dev/nvidia$minor" --device /dev/nvidiactl --device /dev/nvidia-uvm)
  driver=$(nvidia-smi --id="$gpu" --query-gpu=driver_version --format=csv,noheader)
  libdir=/usr/lib/x86_64-linux-gnu
  for lib in cuda nvidia-ml nvidia-ptxjitcompiler nvidia-gpucomp nvidia-nvvm; do
    libfile="$libdir/lib$lib.so.$driver"
    if [[ -f "$libfile" ]]; then
      gpu_args+=(-v "$libfile:/opt/qwen-driver/lib$lib.so.$driver:ro")
      gpu_args+=(-v "$libfile:/opt/qwen-driver/lib$lib.so.1:ro")
    fi
  done
  mkdir -p "$root/data/cuda-cache"
  gpu_args+=(-e LD_LIBRARY_PATH=/opt/qwen-driver:/usr/local/cuda/lib64
            -v "$root/data/cuda-cache:/var/cache/qwen-cuda" -e CUDA_CACHE_PATH=/var/cache/qwen-cuda
            -e CUDA_CACHE_MAXSIZE=1073741824)
else
  if [[ -e /dev/dxg ]]; then
    # WSL exposes GPUs through the Windows driver.
    gpu_args=(--gpus all -e "CUDA_VISIBLE_DEVICES=$gpu")
  else
    gpu_args=(--gpus "device=$gpu")
  fi
fi
mkdir -p "$root/models" "$root/data"
exec 9>"$root/install.lock"
flock -n 9 || { echo "Another install is running." >&2; exit 1; }
image='ghcr.io/ggml-org/llama.cpp@sha256:e36af9f4b2da432c19593c89b6f2dae927e031752a4adb4febc401a0631e0390'
name=qwen4-api
model=Qwen4-35B-A3B-UD-IQ4_XS-00001-of-00002.gguf
key="$root/data/api-key"
cd "$root/models"
profile="$gpu/$ctx/$cpu/$bind"
if [[ $mode == install ]] && docker container inspect "$name" >/dev/null 2>&1; then
  owner=$(docker inspect --format '{{index .Config.Labels "qwen4.install-root"}}' "$name")
  [[ "$owner" == "$root" ]] || { echo "Container name is already in use." >&2; exit 1; }
  [[ -s "$key" ]] || { echo "Existing server key is missing." >&2; exit 1; }
  previous=$(docker inspect --format '{{index .Config.Labels "qwen4.profile"}}' "$name")
  [[ "$profile" == "$previous" ]] || fail "Different profile. Stop and rename the old container before installing."
  docker start "$name" >/dev/null
else
  if [[ $legacy == yes ]]; then
    image=qwen4-llama:b13235-cu122-sm86
    if ! docker image inspect "$image" >/dev/null 2>&1; then
      mkdir -p "$root/build-sm86"
      cat > "$root/build-sm86/Dockerfile" <<'DOCKERFILE'
FROM nvidia/cuda:12.2.2-devel-ubuntu22.04 AS build
RUN apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends build-essential cmake ninja-build ca-certificates curl libssl-dev && rm -rf /var/lib/apt/lists/*
WORKDIR /src
RUN curl -fLsS --retry 3 https://codeload.github.com/ggml-org/llama.cpp/tar.gz/6790357d4f99d81e3ead72b4e7f64e33467d6066 | tar xz --strip-components=1
RUN cmake -S . -B /build -G Ninja -DCMAKE_BUILD_TYPE=Release -DGGML_CUDA=ON -DCMAKE_CUDA_ARCHITECTURES=86-real -DGGML_NATIVE=OFF -DGGML_BACKEND_DL=ON -DGGML_CPU_ALL_VARIANTS=OFF -DGGML_AVX2=ON -DGGML_FMA=ON -DGGML_F16C=ON -DLLAMA_BUILD_TESTS=OFF -DLLAMA_BUILD_EXAMPLES=OFF -DLLAMA_BUILD_APP=OFF -DLLAMA_BUILD_UI=OFF -DLLAMA_USE_PREBUILT_UI=OFF -DLLAMA_BUILD_NUMBER=13235 -DLLAMA_BUILD_COMMIT=6790357d && cmake --build /build --target llama-server --parallel 12
FROM nvidia/cuda:12.2.2-runtime-ubuntu22.04
RUN apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends libgomp1 libssl3 curl && rm -rf /var/lib/apt/lists/*
COPY --from=build /build/bin/ /app/
WORKDIR /app
ENV LD_LIBRARY_PATH=/app:/usr/lib/x86_64-linux-gnu:/usr/local/cuda/lib64
HEALTHCHECK --interval=30s --timeout=5s --start-period=5m CMD curl -fsS http://localhost:8080/health || exit 1
ENTRYPOINT ["/app/llama-server"]
DOCKERFILE
      DOCKER_BUILDKIT=0 docker build -t "$image" "$root/build-sm86"
    fi
  else
    docker image inspect "$image" >/dev/null 2>&1 || docker pull "$image"
  fi
  devices=$(docker run --rm "${gpu_args[@]}" "$image" --list-devices)
  echo "$devices"
  grep -q 'CUDA0:' <<< "$devices" || fail "No CUDA device visible inside Docker."
  [[ $mode != --check-gpu ]] || exit 0
  rev=3260a77d6f04ad2a5b227b1915b6a1d148140fad
  for part in 1 2; do
    shard="Qwen4-35B-A3B-UD-IQ4_XS-0000$part-of-00002.gguf"
    case "$part" in
      1) sum=9ac1d6d207656af457571f7acd06896f0af1a71c40cd14ea1c99d2c1d2bd1832 ;;
      2) sum=419b93856e79a6f2338160d98d3b6b75042c57786af92c3010405b7b808dc4b4 ;;
    esac
    if [[ ! -f "$shard" ]]; then
      curl -fLsS --retry 6 --connect-timeout 20 -C - -o "$shard.part" "https://huggingface.co/unsloth/Qwen4-35B-A3B-GGUF/resolve/$rev/UD-IQ4_XS/$shard"
      echo "$sum  $shard.part" | sha256sum -c -
      mv "$shard.part" "$shard"
    else
      echo "$sum  $shard" | sha256sum -c -
    fi
  done
  if [[ ! -s "$key" ]]; then
    python3 -c 'import secrets; print(secrets.token_urlsafe(32))' > "$key.tmp"
    mv "$key.tmp" "$key"
  fi
  docker run -d --name "$name" --label "qwen4.install-root=$root" --label "qwen4.profile=$profile" \
    "${gpu_args[@]}" \
    --user "$(id -u):$(id -g)" --cap-drop ALL --security-opt no-new-privileges \
    --log-opt max-size=20m --log-opt max-file=3 \
    -p "$bind:8001:8080" -v "$root/models:/models:ro" -v "$key:/run/qwen-key:ro" \
    "$image" -m "/models/$model" --alias qwen4-35b-a3b \
    --host 0.0.0.0 --port 8080 --api-key-file /run/qwen-key --no-webui \
    -c "$ctx" --n-cpu-moe "$cpu" -np 1 --device CUDA0 -ngl all -ot 'per_layer_token_embd=CPU' \
    -fa on -ctk q8_0 -ctv q8_0 -b 512 -ub 128 --jinja \
    --presence-penalty 0.5 --repeat-penalty 1.05
fi
url="http://$bind:8001"
if [[ $bind == 0.0.0.0 ]]; then url=http://127.0.0.1:8001; fi
for attempt in $(seq 1 360); do
  if curl --noproxy '*' -fsS --max-time 3 "$url/health" >/dev/null 2>&1; then break; fi
  if [[ $(docker inspect --format '{{.State.Status}}' "$name") != running ]]; then
    docker logs --tail 30 "$name" >&2; exit 1
  fi
  sleep 2
done
curl --noproxy '*' -fsS --max-time 5 "$url/health" >/dev/null
cat > "$root/data/probe.py" <<'PY_PROBE'
import json
import sys
import urllib.error
import urllib.request

base, keyfile = sys.argv[1:3]
with open(keyfile) as f:
    key = f.read().strip()
model = "qwen4-35b-a3b"
client = urllib.request.build_opener(urllib.request.ProxyHandler({}))

def request(path, payload=None, auth=True):
    headers = {"Content-Type": "application/json"}
    if auth:
        headers["Authorization"] = "Bearer " + key
    data = None if payload is None else json.dumps(payload).encode()
    return client.open(urllib.request.Request(base + path, data=data, headers=headers), timeout=180)

def chat(prompt, **kwargs):
    payload = dict(model=model, messages=[{"role": "user", "content": prompt}],
                   max_tokens=192, temperature=0,
                   chat_template_kwargs={"enable_thinking": False}, **kwargs)
    return request("/v1/chat/completions", payload)

try:
    request("/v1/chat/completions", {"model": model, "messages": [{"role": "user", "content": "Hi"}]}, auth=False)
except urllib.error.HTTPError as exc:
    assert exc.code == 401, exc.code
else:
    raise RuntimeError("Generation accepted a request without a key")
with request("/v1/models") as r:
    assert model in [m["id"] for m in json.load(r)["data"]]
with chat("What is seven times eight? Reply with just the number.") as r:
    result = json.load(r)
    answer = result["choices"][0]["message"]["content"]
    assert "56" in answer, answer
    print("Authenticated chat:", answer.strip())
with chat("Count from one through thirty, writing out each number in English, separated by commas.") as r:
    result = json.load(r)
    timings = result.get("timings", {})
    print("Warm single-request decode:", result["usage"]["completion_tokens"], "tokens,", timings.get("predicted_per_second"), "tokens/s")
tokens = []
done = False
with chat("Reply with the single word BLUE.", stream=True) as r:
    for raw in r:
        line = raw.decode().strip()
        if not line.startswith("data:"):
            continue
        event = line[5:].strip()
        if event == "[DONE]":
            done = True
            break
        choices = json.loads(event).get("choices", [])
        if choices:
            tokens.append(choices[0]["delta"].get("content") or "")
assert done and "BLUE" in "".join(tokens).upper(), tokens
tool = {"type": "function", "function": {"name": "get_temperature",
        "description": "Look up the current temperature in a city.",
        "parameters": {"type": "object", "properties": {"city": {"type": "string"}}, "required": ["city"]}}}
with chat("Call get_temperature for London.", tools=[tool], tool_choice="auto") as r:
    call = json.load(r)["choices"][0]["message"]["tool_calls"][0]["function"]
    assert call["name"] == "get_temperature" and "london" in json.loads(call["arguments"])["city"].lower(), call
print("Streaming and structured tool call passed.")
PY_PROBE
python3 "$root/data/probe.py" "$url" "$key"
docker update --restart=unless-stopped "$name" >/dev/null
echo "Qwen API ready at $url/v1"
