<!-- SPDX-License-Identifier: CC-BY-NC-SA-4.0 -->
<!-- SPDX-FileCopyrightText: Copyright (c) 2025-2026 Andrew Wyatt (Fewtarius) -->

# CLIO Provider Configuration Guide

**Complete reference for configuring AI providers in CLIO**

---

## Quick Reference

| Provider | Short Name | Auth Type | Routes |
|----------|------------|-----------|--------|
| **GitHub Copilot** | `github_copilot` | OAuth | Own |
| **Anthropic** | `anthropic` | API key, OAuth token, Workload Identity Federation | Own |
| **OpenAI** | `openai` | API Key | Own |
| **Google Gemini** | `google` | API Key | Own |
| **DeepSeek** | `deepseek` | API Key | Own |
| **Charm Hyper** | `hyper` | API Key | Gateway |
| **OpenRouter** | `openrouter` | API Key | Gateway |
| **OrcaRouter** | `orca` | API Key | Gateway |
| **KiloCode** | `kilo` | API Key | Gateway |
| **Opper** | `opper` | API Key | Gateway |
| **Cheaper Inference** | `cheaperinference` | API Key | Gateway |
| **cheapaimodel** | `cheapaimodel` | API Key | Gateway |
| **Standard Compute** | `standardcompute` | API Key | Gateway |
| **MartLLM** | `uberllm` | API Key | Gateway |
| **DropRouter** | `droprouter` | API Key | Gateway |
| **Synap by Linkrra** | `synap` | API Key | Gateway |
| **Ollama Cloud** | `ollama_cloud` | API Key | Own |
| **MiniMax** | `minimax` | API Key | Own |
| **MiniMax Token Plan** | `minimax_token` | API Key | Own |
| **Z.AI (Chat)** | `zai` | API Key | Own |
| **Z.AI (Coding)** | `zai_coding` | API Key | Own |
| **NVIDIA NIM** | `nvidia` | API Key | Own |
| **Vercel AI Gateway** | `vercel` | API Key | Gateway |
| **llama.cpp** | `llama.cpp` | None | Local |
| **gufo** | `gufo` | None | Local |
| **LM Studio** | `lmstudio` | None | Local |

Models change frequently. After configuring your provider, use `/api models` to see the current list of available models.

---

## Third-Party Gateways

**Routes** above describes where the model runs:

- **Own** - the provider serves models made by the lab that operates it. Your request goes to that lab.
- **Local** - the model runs on your machine. Nothing leaves it.
- **Gateway** - the provider forwards your request to models made by other labs.

A gateway is a useful thing. It is also a second party in the path your data
takes, so it is worth understanding before you point a coding agent at one.

CLIO sends your prompts, your code, and your tool results to whichever provider
you select. With a gateway, that content is processed by the gateway operator
before it reaches the upstream lab, and the gateway's retention and handling
policy applies alongside the upstream's. Which upstream actually serves a given
request may be chosen by the gateway at request time rather than by you.

CLIO flags gateways so this is visible rather than implicit:

- `/api providers` marks each one with `[gateway]`
- `/api provider <name>` describes the data path
- `/api set provider <name>` shows the disclosure when you switch

This is a description of architecture, not a verdict. Some gateways are large
established companies and some are weeks old; the flag covers both because the
data path is the same either way. Deciding which operators you are willing to
have in that path is your call. Check the provider's own retention policy before
using one for sensitive work, and prefer **Local** or a first-party provider if
your policy requires that requests go only to the model's author.

If you add a gateway as a custom provider alias, CLIO treats it as a gateway
too - the path is the same regardless of what you named it.

---

## Configuration Commands

All provider configuration is done with the `/api` command inside CLIO:

```bash
# See all providers
/api providers

# Get details for a specific provider
/api providers github_copilot

# Switch provider
/api set provider <name>

# Set API key
/api set key <your-key>

# Set model
/api set model <model-name>

# List available models for your provider
/api models

# View current configuration
/api show
```

All `/api set` commands save globally. Add `--session` to override for the current session only:

```bash
/api set model gpt-4.1 --session       # This session only
/api set provider llama.cpp --session   # This session only

# Save configuration
/config save
```

### Proxy Configuration

If you need to route API requests through a proxy (corporate network, VPN, etc.):

```bash
# Via config command (persists)
/config set http_proxy http://proxy.example.com:8080

# Via environment variable (session-scoped)
export HTTPS_PROXY=http://proxy.example.com:8080
export ALL_PROXY=socks5://proxy.example.com:1080
```

Supported formats: `http://`, `https://`, `socks5://`, `socks5h://`, `socks4://`. Config `http_proxy` takes priority over environment variables.

---

## Cloud Providers

### GitHub Copilot

**Best for:** Users with existing Copilot subscription who want access to GPT, Claude, and MiniMax models.

**Get Access:**
1. Subscribe to GitHub Copilot at [github.com/features/copilot](https://github.com/features/copilot)
2. Ensure your subscription is active

**Configure CLIO:**
```bash
clio --new

# Login via browser OAuth
/api set provider github_copilot
/api login

# Follow the browser prompts to authenticate
# Token is stored securely and auto-refreshes
```

**Billing (AI Credits):**
As of June 2026, GitHub Copilot uses **AI Credits** (usage-based billing) instead of Premium Requests. All models are credit-rated with per-token pricing. See [GitHub's usage-based billing documentation](https://docs.github.com/en/copilot/concepts/billing/usage-based-billing-for-individuals) for current rates.

Models are categorized by `model_picker_category`: `powerful`, `versatile`, `lightweight`. Only 3 models have `model_picker_enabled=true` (shown by default): `claude-haiku-4.5`, `gpt-5-mini`, `oswe-vscode-prime`.

CLIO tracks AI Credit usage via the `copilot_usage` field in responses (`total_nano_aiu`, `token_details`).

**Available model families:** GPT, Claude Opus and Sonnet, MiniMax, and more. Use `/api models` for the current list.

```bash
/api models           # See what's available
/api set model <name> # Switch models
```

Note: For an alternative option, consider using OpenRouter with MiniMax instead.

---

### Charm Hyper

Charm Hyper (https://hyper.charm.land) is a high-throughput API aggregator optimized for code and reasoning models. CLIO connects to it via the OpenAI-compatible Chat Completions endpoint.

```bash
clio --new

# Set the provider
/api set provider hyper
/api set key <your-hyper-key>

# See available models
/api models
```

**Available models:** DeepSeek V4 (Flash/Pro), Qwen3.6/3.7/3.8 series, MiniMax M2/M3, GLM-5, Llama 3/4, Kimi K2/K3, Gemma 4, and more. Use `/api models` for the current list.

---

### OpenAI

**Best for:** Direct OpenAI API access, latest models immediately

**Get API Key:**
1. Create account at [platform.openai.com](https://platform.openai.com)
2. Go to API Keys: [platform.openai.com/api-keys](https://platform.openai.com/api-keys)
3. Create new secret key

**Configure CLIO:**
```bash
clio --new
/api set provider openai
/api set key sk-proj-...your-key...
/config save
```

**Available model families:** GPT, o-series reasoning models. Use `/api models` for the current list.

---

### Anthropic

**Best for:** Claude models, enterprise proxy endpoints, extended thinking

**Get API Key:**
1. Go to [console.anthropic.com](https://console.anthropic.com)
2. Navigate to API Keys
3. Create new key

**Configure CLIO:**
```bash
clio --new
/api set provider anthropic
/api set key sk-ant-...your-key...
/config save
```

**Proxy/Custom Endpoints:**

Anthropic supports proxy endpoints for enterprise deployments. Set a custom base URL:

```bash
/api set base https://your-proxy.example.com/v1/messages
/config save
```

Or use environment variables:
```bash
export ANTHROPIC_BASE_URL=https://your-proxy.example.com/v1/messages
export ANTHROPIC_API_KEY=sk-ant-...your-key...
export ANTHROPIC_CUSTOM_HEADERS='{"X-Custom-Auth":"token123"}'
```

Register a proxy as its own provider when you switch between it and the
first-party API, or when you want the proxy key stored separately:

```bash
/api provider add anthropic_azure anthropic sk-proxy-... https://my-resource.services.ai.azure.com/anthropic/v1/messages
/api set provider anthropic_azure
/config save
```

`/api set base <url>` applies to the provider that is currently selected, so
switch providers first if you set the base in a separate step.

A custom provider alias uses its own key before any Anthropic environment
variable, so an exported `ANTHROPIC_API_KEY` or `ANTHROPIC_AUTH_TOKEN` is
never sent to the proxy. If no key is configured for the alias, CLIO reports
an authentication error rather than sending the first-party credential to a
different operator; configure a key for the alias with
`/api set key`. An alias that points at `api.anthropic.com` still uses the
environment. `ANTHROPIC_BASE_URL` and `ANTHROPIC_CUSTOM_HEADERS` are
first-party overrides too and do not apply to an alias, which has its own
endpoint and headers. Proxies get `anthropic-version: 2023-06-01` and
`x-api-key` unless you override either.

**Authentication:**

CLIO sends exactly one credential per request, chosen in this order:

| Order | Source | Header sent |
|-------|--------|-------------|
| 1 | `ANTHROPIC_AUTH_TOKEN` environment variable | `Authorization: Bearer` |
| 2 | `ANTHROPIC_API_KEY` environment variable | `x-api-key` |
| 3 | Agent key from `/api set key` | `x-api-key` |
| 4 | Workload Identity Federation | `Authorization: Bearer` |

An OAuth access token (any key starting with `sk-ant-oat`) is always sent as
`Authorization: Bearer`, whichever source it came from. Static keys are sent
as `x-api-key` so Anthropic-compatible proxies keep working. Set
`anthropic_auth_style` to `bearer` to send a static key as a bearer token
instead (some gateways require it):

```bash
/config set anthropic_auth_style bearer
```

**Workload Identity Federation:**

For CI and cloud workloads with no long-lived secret, CLIO exchanges an
identity-provider JWT for a short-lived Anthropic access token using the
RFC 7523 `jwt-bearer` grant against `/v1/oauth/token`. Configure it with
environment variables (names match the official SDKs):

```bash
export ANTHROPIC_IDENTITY_TOKEN_FILE=/var/run/secrets/anthropic/token.jwt
export ANTHROPIC_FEDERATION_RULE_ID=fdrl_...
export ANTHROPIC_ORGANIZATION_ID=00000000-0000-0000-0000-000000000000
export ANTHROPIC_SERVICE_ACCOUNT_ID=svac_...  # optional
export ANTHROPIC_WORKSPACE_ID=wrkspc_...    # optional
```

If your platform injects the JWT as a string instead of a file, set
`ANTHROPIC_IDENTITY_TOKEN` to the token itself. The file wins when both are
set, because the file is the form that rotates. The federation rule decides
which service account the token acts as, so `ANTHROPIC_SERVICE_ACCOUNT_ID` is
only a consistency check; the exchange works without it. `ANTHROPIC_WORKSPACE_ID`
is required when the rule is enabled for more than one workspace.

The same values can live in configuration as `anthropic_identity_token_file`,
`anthropic_identity_token`, `anthropic_federation_rule_id`,
`anthropic_organization_id`, `anthropic_service_account_id`, and
`anthropic_workspace_id`. The identity token file is re-read on every exchange
(projected Kubernetes tokens rotate), and the access token is cached. A
refresh is attempted two minutes before expiry; if that exchange fails and the
cached token is still valid, the cached token keeps serving requests and the
exchange is retried on the next call. Once the cached token expires, a failed
exchange fails the request with the exchange reason instead of sending an
unauthenticated call that returns an opaque 401.

An exported `ANTHROPIC_API_KEY` or `ANTHROPIC_AUTH_TOKEN`, and any key stored
with `/api set key`, take precedence over federation. Anthropic documents the
environment-key override as intentional, and CLIO keeps a stored key ahead of
federation for the same reason: an explicitly configured credential should not
silently stop being used. Run `/api show` to see which credential is in effect
and remove the stored key when you migrate to federation.

There is no published device authorization flow for the Claude API. The
`ant auth login --no-browser` command in Anthropic's first-party CLI is a
device-style prompt inside that CLI, not an OAuth device grant the API
exposes. `ANTHROPIC_AUTH_TOKEN` and WIF are the non-interactive paths.

**API version:**

CLIO sends `anthropic-version: 2026-10-21` to `api.anthropic.com` and
`anthropic-version: 2023-06-01` to any other host (proxies, gateways, Azure
AI Foundry), because those services validate the header against the version
they implement. Force a specific value when needed:

```bash
/config set anthropic_version 2023-06-01
```

API version `2026-10-21` rejects `temperature`, `top_p` and `top_k` on the
Messages API. CLIO omits all three on that version. On `2023-06-01` they are
sent, and models that reject them (Claude 4.7 and later) get none.

**Model list and limits:**

`/api models` reads the live catalogue from `/v1/models`. When that call is
unavailable - no credential yet, a proxy that does not implement the
endpoint, or the network - the current lineup comes from a built-in table
instead of an error, so you can still pick a model. The table is also what
supplies context and output limits for the current generation: Claude 4.6
and later are 1,000,000 context and 131,072 output; 4.5 and earlier are
200,000 context and 64,000 or 32,000 output. The live per-model endpoint
wins when it answers.

Per-model reasoning mode, accepted `output_config.effort` levels, and
whether `temperature`/`top_p`/`top_k` are accepted come from the same
table, so a model behind a proxy that publishes no metadata still gets
the right request shape.

> **Note:** Anthropic is a native API provider (not OpenAI-compatible). CLIO handles the format translation automatically.

---

### Google Gemini

**Best for:** Large context windows, multimodal tasks

**Get API Key:**
1. Go to [aistudio.google.com](https://aistudio.google.com)
2. Click "Get API Key"
3. Create key for new or existing project

**Configure CLIO:**
```bash
clio --new
/api set provider google
/api set key AIza...your-key...
/config save
```

**Available model families:** Gemini Pro, Gemini Flash. Use `/api models` for the current list.

---

### DeepSeek

**Best for:** Coding tasks, reasoning

**Get API Key:**
1. Create account at [platform.deepseek.com](https://platform.deepseek.com)
2. Go to API Keys section
3. Create new key

**Configure CLIO:**
```bash
clio --new
/api set provider deepseek
/api set key sk-...your-key...
/config save
```

**Available model families:** DeepSeek Coder, DeepSeek Chat, DeepSeek Reasoner. Use `/api models` for the current list.

---

### OpenRouter

**Best for:** Access to many models via single API, comparing models

**Get API Key:**
1. Create account at [openrouter.ai](https://openrouter.ai)
2. Go to Keys section
3. Create new key

**Configure CLIO:**
```bash
clio --new
/api set provider openrouter
/api set key sk-or-...your-key...
/config save
```

**Available models:** OpenRouter provides access to hundreds of models from all major providers. Use `/api models` for the current list.

Models use the `provider/model` format:
```bash
/api set model openai/<model-name>
/api set model deepseek/<model-name>
```

---

### OrcaRouter

**Best for:** Accessing models across providers via a single API, free model routing

**Get API Key:**
1. Go to [orcarouter.ai](https://orcarouter.ai) and sign in
2. Get an API key from the dashboard

**Configure CLIO:**
```bash
clio --new
/api set provider orca
/api set key sk-orca-...your-key...
/config save
```

**Available models:** OrcaRouter routes to models from multiple providers. Use `/api models` for the current list. Free models include `orcarouter/free` (auto-routing) and specific models like `deepseek/deepseek-v4-flash`.

Models use the `upstream-provider/model` format (provider prefix is part of the model ID):
```bash
/api set model orcarouter/free
/api set model deepseek/deepseek-v4-flash
```

**Features:**
- Supports tools/function calling
- Streaming responses
- Passes `cache_control` through to upstream models

---

### KiloCode

**Best for:** Access to 500+ models via a single gateway, free tier with auto-routing

**Get API Key:**
1. Go to [kilo.ai](https://kilo.ai) and sign in
2. Get an API key from the dashboard

**Configure CLIO:**
```bash
clio --new
/api set provider kilo
/api set key <your-api-key>
/config save
```

**Available models:** KiloCode provides access to hundreds of models. Use `/api models` for the current list. Free models include `kilo-auto/free` (auto-rotating), `poolside/laguna-s-2.1`, `stepfun/step-3.7-flash`, and more.

Models use the `upstream-provider/model` format:
```bash
/api set model kilo-auto/free
/api set model poolside/laguna-s-2.1
```

**Features:**
- Supports tools/function calling
- Streaming responses
- Automatic tool call repair and orphan cleanup

---

### Opper

**Best for:** One API key for 700+ models from 50+ providers, EU-hosted gateway

**Get API Key:**
1. Go to [platform.opper.ai](https://platform.opper.ai) and sign in
2. Create a key under API Keys

**Configure CLIO:**
```bash
clio --new
/api set provider opper
/api set key <your-opper-key>
/config save
```

**Available models:** Opper serves models from many providers through one OpenAI-compatible API at `https://api.opper.ai/v3/compat`. Use `/api models` for the current list. The default model is `claude-sonnet-4-6`.

A bare model name is a pool: Opper routes each request across the providers that serve that model. A `provider/model` id pins one route. Keep the `opper/` prefix on those so CLIO does not read the first segment as a CLIO provider name:
```bash
/api set model opper/claude-sonnet-4-6
/api set model opper/gpt-5.4-mini
/api set model opper/anthropic/claude-sonnet-4-6
```

**Features:**
- Supports tools/function calling
- Streaming responses

---

### Cheaper Inference

**Best for:** One API key for models from several labs through an OpenAI-compatible gateway

**Get API Key:**
1. Go to [cheaperinference.com](https://cheaperinference.com) and sign in
2. Create a key (keys start with `ci_live_`)

**Configure CLIO:**
```bash
clio --new
/api set provider cheaperinference
/api set key <your-cheaperinference-key>
/config save
```

**Available models:** Cheaper Inference serves models from several labs through one OpenAI-compatible API at `https://api.cheaperinference.com/v1`. Use `/api models` for the current list. The default model is `gpt-5.4-mini`.

Model ids are bare names:
```bash
/api set model gpt-5.4-mini
/api set model claude-sonnet-5
/api set model deepseek-v4-flash
```

**Features:**
- Supports tools/function calling
- Streaming responses

---

### cheapaimodel

**Best for:** Open-weight models (DeepSeek, GLM, Kimi) and Grok through one OpenAI-compatible gateway, prepaid in USD per token

**Get API Key:**
1. Go to [cheapaimodel.ai](https://cheapaimodel.ai) and sign in
2. Create a key at [console.cheapaimodel.ai/keys](https://console.cheapaimodel.ai/keys)

**Configure CLIO:**
```bash
clio --new
/api set provider cheapaimodel
/api set key <your-cheapaimodel-key>
/config save
```

**Available models:** cheapaimodel serves its models through one OpenAI-compatible API at `https://api.cheapaimodel.ai/v1`. Use `/api models` for the current list, or see [cheapaimodel.ai/models](https://cheapaimodel.ai/models) for prices and context windows. The default model is `deepseek-v4-1-flash`.

Model ids are bare names:
```bash
/api set model deepseek-v4-1-flash
/api set model glm-5.3
/api set model kimi-k3
```

**Features:**
- Supports tools/function calling
- Streaming responses

**Notes:**
- `kimi-k3` only accepts `temperature` 1 or 0.6 and `top_p` 0.95. Leave `sampling_temperature` and `sampling_top_p` unset (the default) when using it; other values return HTTP 400.

---

### Standard Compute

**Best for:** One OpenAI-compatible API key for open-weight and frontier models, with a routed default that picks from your enabled models

**Get API Key:**
1. Go to [standardcompute.com](https://standardcompute.com) and sign in
2. Create an API key in the dashboard

**Configure CLIO:**
```bash
clio --new
/api set provider standardcompute
/api set key <your-standardcompute-key>
/config save
```

For CI or non-persistent setups, export the key as `CLIO_API_KEY` (for example `export CLIO_API_KEY="$STANDARDCOMPUTE_API_KEY"`).

**Available models:** Standard Compute serves its models through one OpenAI-compatible API at `https://api.stdcmpt.com/v1`. The default model is `StandardCompute`, which is routed: the router picks from the models enabled on your account using your quality preference. Use `/api models` for the current list (also public at `https://api.stdcmpt.com/v1/models`).

Pinned model ids use `provider/model` form. Keep the `standardcompute/` prefix on those so CLIO does not read the first segment as a CLIO provider name:
```bash
/api set model StandardCompute
/api set model standardcompute/deepseek/deepseek-v4-pro
/api set model standardcompute/z-ai/glm-5.3
```

**Features:**
- Supports tools/function calling
- Streaming responses

---

### MartLLM

**Best for:** One OpenAI-compatible API key for text models from many labs (DeepSeek, Claude, GPT, Gemini, Kimi, Qwen and others), usually below list price, prepaid with no monthly fee

**Get API Key:**
1. Go to [martllm.com/signup](https://martllm.com/signup) and create an account
2. Create an API key in the dashboard

**Configure CLIO:**
```bash
clio --new
/api set provider uberllm
/api set key <your-martllm-key>
/config save
```

For CI or non-persistent setups, export the key as `CLIO_API_KEY` (for example `export CLIO_API_KEY="$MARTLLM_API_KEY"`).

**Available models:** MartLLM serves its models through one OpenAI-compatible API at `https://api.martllm.com/v1`. The default model is `deepseek/deepseek-v4-flash`. Use `/api models` for the current list (also public at `https://api.martllm.com/v1/models`); per-model prices are at [martllm.com/models](https://martllm.com/models).

Model ids use `provider/model` form. Keep the `uberllm/` prefix on those so CLIO does not read the first segment as a CLIO provider name:
```bash
/api set model uberllm/deepseek/deepseek-v4-flash
/api set model uberllm/anthropic/claude-sonnet-4.6
/api set model uberllm/moonshotai/kimi-k2.6
```

**Features:**
- Supports tools/function calling
- Streaming responses

---

### DropRouter

**Best for:** One prepaid OpenAI-compatible API key for text models from several labs (DeepSeek, GLM, Kimi, Claude, GPT, Gemini and others)

**Get API Key:**
1. Go to [droprouter.com](https://droprouter.com/#api-keys) and create an account
2. Create an API key

**Configure CLIO:**
```bash
clio --new
/api set provider droprouter
/api set key <your-droprouter-key>
/config save
```

For CI or non-persistent setups, export the key as `CLIO_API_KEY` (for example `export CLIO_API_KEY="$DROPROUTER_API_KEY"`).

**Available models:** The default model is `deepseek-v4.1-flash`. Use `/api models` for the current list, which works before you add a key and is also public at `https://droprouter.com/v1/models`. Prices are at [droprouter.com/models](https://droprouter.com/models). Model ids are bare names:
```bash
/api set model deepseek-v4.1-flash
/api set model glm-5.4
```

**Data path and retention:** DropRouter does not run the models. It passes each request to a third-party supplier, so the supplier and the model provider receive your prompts and code. Its [privacy page](https://droprouter.com/#privacy) says it stores hashed API keys and records of the model, usage and charges. That page does not give a retention period for prompts and answers, so treat it as unstated and do not send anything you need a retention guarantee for.

**Features:**
- Supports tools/function calling
- Streaming responses
- Text input only through CLIO: DropRouter lists image input for some models on its Messages endpoint, which CLIO does not use here

---

### Synap by Linkrra

**Best for:** Open-weight coding and agent models on dedicated GPUs at per-million prices, with a keyless pay-per-call option

**Get API Key:**
1. Go to [synap402.com](https://synap402.com) and sign in
2. Create a key in the account area

**Configure CLIO:**
```bash
clio --new
/api set provider synap
/api set key <your-synap-key>
/config save
```

**Available models:** `https://synap402.com/v1/models` is public - you can read the
catalogue before you have a key - and it is the source of truth for the model list and
for each model's context, output limit and supported parameters. Once `synap` is the
selected provider, `/api models` lists the same catalogue, with or without a key. The
default model is `gpt-oss-20b` (65,536 context, 16,384 output reserve).

Model ids are used exactly as published, and the list mixes two forms. Models served on
Linkrra's own GPUs use bare ids; the rest are namespaced:
```bash
/api set model gpt-oss-20b
/api set model qwen3-coder-30b
/api set model qwen/qwen3-vl-30b-a3b-instruct
/api set model meta/muse-glimmer-30b
```
`synap-v1` and `synap-v1-pro` are routers rather than fixed models: they resolve to a
served model at request time and publish no capability metadata of their own, so pin a
fixed id if you want a known context window.

**Features:**
- Supports tools/function calling
- Streaming responses
- A request with no API key answers **402** with an x402 payment challenge, not 401 - the
  same endpoint can be paid per call in USDC instead of with a key

---

### Vercel AI Gateway

**Best for:** Accessing models across providers via Vercel's AI Gateway, free poolside models with reasoning

**Get API Key:**
1. Go to [vercel.com](https://vercel.com) and sign in to the AI Gateway dashboard
2. Get an API key from the dashboard

**Configure CLIO:**
```bash
clio --new
/api set provider vercel
/api set key <your-api-key>
/config save
```

**Available models:** Vercel AI Gateway exposes models from many providers. Use `/api models` for the current list. Free models include `poolside/laguna-s-2.1` (256K context, reasoning, tools). Access any other model as `vercel/<id>`.

```bash
/api set model vercel/poolside/laguna-s-2.1
```

**Features:**
- Supports tools/function calling
- Streaming responses
- Supports reasoning (OpenAI Responses-style `reasoning` object with effort levels `none|minimal|low|medium|high|xhigh`)
- Passes `cache_control` through to upstream models

---

### Ollama Cloud

**Best for:** Access to open-source models (Qwen, Gemma, DeepSeek, etc.) with API convenience

**Get API Key:**
1. Create account at [ollama.com](https://ollama.com)
2. Go to your account settings
3. Create an API key

**Configure CLIO:**
```bash
clio --new
/api set provider ollama_cloud
/api set key <your-api-key>
/config save
```

**Available model families:** Qwen, Gemma, DeepSeek, Mistral, Llama, and more. Use `/api models` for the current list.

**Features:**
- Supports tools/function calling
- Streaming responses
- Reasoning models (for thinking-enabled models)

**Example models:**
| Model | Size | Best For |
|-------|------|----------|
| gemma4:31b | 31B | Balanced performance |
| qwen3:8b | 8B | Fast, low memory |
| deepseek-v3.2 | - | Coding, reasoning |

---

### MiniMax

**Best for:** High-throughput coding, large output windows, interleaved reasoning

**Get API Key:**
1. Create account at [platform.minimax.io](https://platform.minimax.io)
2. Go to API Keys in your dashboard
3. Create new key

**Configure CLIO (standard):**
```bash
clio --new
/api set provider minimax
/api set key <your-api-key>
/config save
```

**Configure CLIO (Token Plan):**
```bash
clio --new
/api set provider minimax_token
/api set key <your-api-key>
/config save
```

The only difference between `minimax` and `minimax_token` is the API endpoint.

**Available model families:** MiniMax M2 series. Use `/api models` for the current list.

**Sampling defaults:** CLIO automatically applies MiniMax's recommended sampling parameters (`temperature=1.0`, `top_p=0.95`, `top_k=40`) when using this provider. These can be overridden per-session or globally:

```bash
/api set temperature 0.7        # Custom temperature
/api set temperature reset      # Revert to MiniMax default (1.0)
```

**Reasoning:** MiniMax M2 supports interleaved thinking natively. Enable display with `/api set thinking on` and control depth with `/api set thinking_effort low|medium|high`.

**Check Quota (Token Plan only):**
```bash
/api quota
```

---

### Z.AI

**Best for:** GLM-5.4 flagship model, vision, reasoning, long-horizon tasks (8-hour autonomous execution)

**Get API Key:**
1. Create account at [z.ai](https://z.ai)
2. Go to API Keys in your dashboard
3. Create new key

**Configure CLIO:**
```bash
clio --new
/api set provider zai
/api set key <your-api-key>
/config save
```

**Available models:**
| Model | Context | Output | Pricing (1M tokens) |
|-------|---------|--------|---------------------|
| GLM-5.4 | 1M | 128K | $1.40 / $4.40 |
| GLM-5.3 | 1M | 128K | $1.40 / $4.40 |
| GLM-5.3-Flash | 1M | 128K | $0.15 / $0.50 |
| GLM-5.3-FlashX | 1M | 128K | $0.37 / $1.25 |
| GLM-5.2 | 1M | 128K | $1.40 / $4.40 |
| GLM-5.1 | 200K | 128K | $1.40 / $4.40 |
| GLM-5 | 200K | 128K | $1.00 / $3.20 |
| GLM-5-Turbo | 200K | 128K | $1.20 / $4.00 |
| GLM-4.7 | 200K | 128K | $0.60 / $2.20 |
| GLM-4.7-FlashX | 200K | 128K | $0.07 / $0.40 |
| GLM-4.7-Flash | 200K | 128K | FREE |
| GLM-4.6 | 200K | 128K | $0.60 / $2.20 |
| GLM-4.5 | 128K | 96K | $0.60 / $2.20 |
| GLM-4.5-X | 128K | 96K | $2.20 / $8.90 |
| GLM-4.5-Air | 128K | 96K | $0.20 / $1.10 |
| GLM-4.5-AirX | 128K | 96K | $1.10 / $4.50 |
| GLM-4.5-Flash | 200K | 96K | FREE |
| GLM-4-32B | 128K | 16K | $0.10 / $0.10 |

**Vision models:**
| Model | Context | Output | Pricing (1M tokens) |
|-------|---------|--------|---------------------|
| GLM-5V-Turbo | 200K | 128K | $1.20 / $4.00 |
| GLM-4.6V | 128K | 32K | $0.30 / $0.90 |
| GLM-4.6V-FlashX | 128K | 32K | $0.04 / $0.40 |
| GLM-4.6V-Flash | 128K | 32K | FREE |
| GLM-4.5V | 64K | 16K | $0.60 / $1.80 |

**OCR:** GLM-OCR ($0.03 / 1M tokens)

**Reasoning:** GLM-4.5+ supports chain-of-thought reasoning. Enable with `/api set thinking on` and control depth with `/api set thinking_effort low|medium|high`.

**Model list:** Z.AI publishes no `/v1/models` endpoint, so `/api models` shows the documented lineup from the CLIO registry. New models show up there when CLIO is updated; any model ID Z.AI accepts can still be set with `/api set model zai/<id>`.

**Rate Limits:** Z.AI uses numeric error codes in JSON response body (no standard headers):
- `1302` - Concurrency limit
- `1303` - Frequency limit  
- `1305` - Rate limit
- `1308` - Usage limit (includes reset datetime in CST/Beijing Time, UTC+8)
- `1310` - Weekly/monthly limit
- `1113` - Insufficient balance

CLIO parses these and displays human-readable reset times.

**Peak Hours (Coding Plan):** 14:00-18:00 CST (UTC+8) - GLM-5.x models cost 3x quota; 2x off-peak.

---

### Z.AI (Coding)

**Best for:** Free coding assistance with GLM-4.7, GLM-5.1, and GLM-5 models

**Get Access:**
1. Create account at [z.ai](https://z.ai/subscribe)
2. Subscribe to a coding plan (Lite from $18/month)
3. Get your API key from the coding plan dashboard

**Configure CLIO:**
```bash
clio --new
/api set provider zai_coding
/api set key <your-coding-plan-key>
/config save
```

**Available models:** GLM-5.1, GLM-5-Turbo, GLM-4.7, GLM-4.5-Air (all included in plan)

**Note:** Coding plan provides quota-based access (not API billing). Limits: 80-1,600 prompts per 5 hours depending on plan. See [coding plan docs](https://docs.z.ai/devpack/overview) for details.

---

### NVIDIA NIM

**Best for:** Enterprise-grade inference, Nemotron models, high-throughput production workloads

**Get API Key:**
1. Create account at [build.nvidia.com](https://build.nvidia.com)
2. Go to API Keys in your dashboard
3. Create new key

**Configure CLIO:**
```bash
clio --new
/api set provider nvidia
/api set key <your-api-key>
/config save
```

**Default endpoint:** `https://integrate.api.nvidia.com/v1`

**Available model families:** Nemotron, Llama, and other NVIDIA-optimized models. Use `/api models` for the current list.

**Features:**
- OpenAI-compatible API
- Streaming responses
- Function calling support
- High throughput for production workloads

**Example models:**
| Model | Context | Best For |
|-------|---------|----------|
| nvidia/nemotron-3-ultra-550b-a55b | 128K | Flagship reasoning |
| nvidia/nemotron-3-ultra-550b-a55b | 128K | Coding, analysis |
| meta/llama-3.1-405b-instruct | 128K | General purpose |

---

## Local Providers

Local providers run entirely on your machine - no internet required, no API costs.

### llama.cpp

**Best for:** Privacy-focused users, offline use, running open-source models

**Requirements:** 
- Sufficient RAM/VRAM for your chosen model
- llama.cpp compiled and running

**Setup llama.cpp:**
```bash
# Clone and build
git clone https://github.com/ggerganov/llama.cpp.git
cd llama.cpp && make

# Download a model (GGUF format)
# Visit: https://huggingface.co/models?search=gguf

# Start the server
./llama-server -m /path/to/model.gguf --port 8080
```

**Configure CLIO:**
```bash
clio --new
/api set provider llama.cpp
/api show
```

No API key needed - connects to `http://localhost:8080` by default.

**Custom Port:**
```bash
/api set api_base http://localhost:9000/v1/chat/completions
```

---

### gufo

**Best for:** Privacy-focused users running gufo's native models with reasoning control

**Requirements:**
- A gufo server running (`gufo serve llm --model <file>`)
- gufo serves one model per process; the model name must match what it serves

**Setup gufo:**
```bash
gufo serve --host 127.0.0.1 --port 8080 llm --model /path/to/model.gguf
```

**Configure CLIO:**
```bash
clio --new
/api set provider gufo
/api show
```

No API key needed. gufo and llama.cpp both default to port 8080, so CLIO cannot
tell them apart from the URL alone - select `gufo` explicitly. To keep the local
provider you already use for llama.cpp and add gufo alongside it, register a
custom alias:

```bash
/api provider add nimo gufo http://nimo:9090/v1/chat/completions
/api set provider nimo
```

**Reasoning control:**

gufo accepts one provider-neutral effort scale on every chat request:

| Value | Effect |
|-------|--------|
| `none` | Thinking off |
| `minimal`, `low`, `medium`, `high`, `xhigh`, `max` | Thinking on at that effort |

gufo clamps the requested level to what the loaded model supports, so any value
is accepted. CLIO maps its own settings onto that scale:

| CLIO setting | Request sent |
|--------------|--------------|
| `/api set thinking on` + `thinking_effort <level>` | `reasoning_effort: <level>` |
| `/api set thinking off` | `reasoning_effort: none` |
| `/api set thinking_mode enabled` | `reasoning_effort: <level>` regardless of display |
| `/api set thinking_mode disabled` | `reasoning_effort: none` |

For gufo, CLIO does not send `temperature`, `top_p` or `top_k` unless you set
them - the server picks per-mode sampling presets and an explicit request value
overrides them. Effort is part of the rendered prompt for Qwen, DeepSeek,
Inkling and NemoChonk, so changing it mid-conversation invalidates the server's
prompt cache.

---

### LM Studio

**Best for:** GUI-based model management, easy setup for beginners

**Requirements:**
- LM Studio installed
- Downloaded model running

**Setup LM Studio:**
1. Download from [lmstudio.ai](https://lmstudio.ai)
2. Install and launch
3. Download a model from the built-in browser
4. Start the local server (default port: 1234)

**Configure CLIO:**
```bash
clio --new
/api set provider lmstudio
/api show
```

No API key needed - connects to `http://localhost:1234` by default.

---

## Common Tasks

### Switching Providers

You can switch providers at any time:

```bash
# Switch to a different provider
/api set provider openai
/api set key sk-...
/config save

# Switch back
/api set provider github_copilot
/api login
```

### Checking Current Configuration

```bash
/api show
```

Shows: current provider, model, API base URL, and authentication status.

### Using Different Models

```bash
# List available models
/api models

# Change model
/api set model <model-name>

# For OpenRouter, use full model path
/api set model provider/model-name
```

### Troubleshooting

**"API authentication failed"**
- Verify your API key is correct
- For GitHub Copilot: run `/api login` again
- Check subscription status with provider

**"Connection refused" (local providers)**
- Ensure local server is running
- Check port number matches configuration
- Verify with: `curl http://localhost:8080/health`

**"Model not found"**
- Check exact model name with `/api models`
- Some providers require full path (e.g., `openrouter/deepseek/model-name`)

### HTTP Timeouts

CLIO applies a tiered `--max-time` to provider requests so a slow upstream does not waste the whole 5-minute idle budget on a request that will never finish:

| Tier | `--max-time` | When it applies |
|------|--------------|------------------|
| Cloud | **300 s** | Direct provider connections (OpenAI, Anthropic, Google, DeepSeek, NVIDIA, MiniMax, Z.AI, GitHub Copilot, Ollama Cloud, KiloCode) |
| Route-based | **300 s** | Multi-hop providers that add an intermediate proxy (OpenRouter, OrcaRouter, Opper, Cheaper Inference, cheapaimodel, Standard Compute, MartLLM, DropRouter, Vercel AI Gateway) |
| Local | **900 s** | Inference servers running on this machine (llama.cpp, gufo, LM Studio) |

The tier is selected per provider via two flags propagated through `build_endpoint_config()`:

- `slow_api` -> local tier (900 s)
- `route_timeout` -> route-based tier (300 s)

Direct cloud providers use the default tier (300 s). This matches the tier used by the native streaming path (Anthropic, Google, NVIDIA NIM).

Curl `--max-time` timeouts (returned as HTTP 599) are classified as `connection_error` in the native streaming path and routed through the same infinite-retry budget used by the OpenAI-compatible path.

### Environment Variables

You can also configure CLIO via environment variables:

```bash
export CLIO_PROVIDER=openai
export CLIO_API_KEY=sk-...
export CLIO_MODEL=model-name
```

Configuration precedence: `/api set` commands > environment variables > defaults

---

## Provider Comparison

| Feature | GitHub Copilot | Anthropic | OpenAI | Google | DeepSeek | NVIDIA NIM | Local |
|---------|---------------|----------|-------|--------|----------|------------|-------|
| **Setup Ease** | OAuth login | API key | API key | API key | API key | API key | Run server |
| **Model Variety** | Multiple | Claude family | GPT + o-series | Gemini family | DeepSeek family | Nemotron, Llama | Any GGUF |
| **Privacy** | Cloud | Cloud | Cloud | Cloud | Cloud | Cloud | Local |
| **Offline** | No | No | No | No | No | No | Yes |

---

## See Also

- [Installation Guide](INSTALLATION.md) - Getting CLIO installed
- [User Guide](USER_GUIDE.md) - Complete CLIO usage reference
- [Features](FEATURES.md) - All CLIO capabilities