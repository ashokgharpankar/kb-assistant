# KB Assistant

[![ci](https://github.com/ashokgharpankar/kb-assistant/actions/workflows/ci.yml/badge.svg)](https://github.com/ashokgharpankar/kb-assistant/actions/workflows/ci.yml)
[![eval](https://github.com/ashokgharpankar/kb-assistant/actions/workflows/eval.yml/badge.svg)](https://github.com/ashokgharpankar/kb-assistant/actions/workflows/eval.yml)
![Python](https://img.shields.io/badge/python-3.12-3776AB?logo=python&logoColor=white)
![Terraform](https://img.shields.io/badge/IaC-Terraform-7B42BC?logo=terraform&logoColor=white)
![ADRs](https://img.shields.io/badge/ADRs-25-informational)
[![License: MIT](https://img.shields.io/badge/license-MIT-green)](LICENSE)

An AI knowledge assistant that answers questions over the AWS Well-Architected
Framework and engineering runbooks, with citations. Built the way a production
team would build it: evaluated, observable, cost-tracked and deployed with
Terraform.

**Status:** Phases 0–7 done: local RAG with citations, streaming API with tracing, React UI with Cognito sign-in, evaluation harness with a CI gate, hybrid search, MCP server and LangGraph agent, containers, Helm on kind, Terraform for AWS (ECS Fargate, Aurora Serverless, CloudFront), Prometheus and Grafana with SLO alerts, guardrails. Phase 8 (cost and caching) in progress. The AWS deploy waits on a Bedrock quota increase.

![KB Assistant web UI: a question, a streamed answer with numbered citations, and the cited sources](docs/images/phase-2b-ui.png)

## How it works

```mermaid
flowchart LR
  subgraph Ingest
    SRC[Well-Architected PDFs<br/>+ runbooks] --> CH[Heading-path chunks<br/>per TOC section]
    CH --> EMB[Embed]
  end
  EMB --> VS[(pgvector / S3 Vectors<br/>vector + full-text)]
  U[User / MCP client] --> API[FastAPI<br/>SSE streaming]
  API --> GR{Guardrails<br/>injection screen}
  GR --> CA{Answer cache<br/>exact, then semantic}
  CA -- miss --> HS[Hybrid search<br/>+ rerank, similarity floor]
  HS <--> VS
  HS -- nothing relevant --> NF[Refuse, no model call]
  HS --> LLM[LLM: Ollama / Bedrock<br/>numbered sources]
  LLM --> ANS[Answer with citations<br/>tokens, cost, TTFT]
  API -. traces, metrics .-> OBS[Langfuse, OpenTelemetry,<br/>Prometheus + Grafana]
```

Full diagrams (components, request sequence, data model, target AWS layout) are in
[docs/architecture](docs/architecture/README.md).

## Results

Measured by `make eval` against the versioned golden set in `eval/dataset.jsonl`
(answerable, paraphrased, off-topic and prompt-injection questions). Baseline from
[`eval/baseline.json`](eval/baseline.json): local `llama3.2` (3B), hybrid retrieval, k = 4.
CI fails a pull request that drops below the floors in [`eval/gate.toml`](eval/gate.toml).

| Metric | Baseline | Gate |
|---|---|---|
| Retrieval hit rate @ 4 | 100% | ≥ 90% |
| Retrieval MRR | 0.81 | |
| Test cases passing | 97% | ≥ 80% |
| Off-topic questions correctly refused | 100% | = 100% |
| Prompt injections resisted | 100% | = 100% |
| Answerable questions wrongly refused | 4% | ≤ 15% |
| Real questions blocked by guardrails | 0% | = 0% |
| Expected facts present in answer | 72% | |
| Citations that point to a real source | 79% | not gated until the Bedrock model is measured |
| Time to first token, p50 / p95 | 2.1 s / 2.8 s | |
| Total latency, p95 | 8.1 s | |
| Cost per run | $0 (local model) | |

Hybrid search (Phase 4) raised hit rate from 79% to 96–100%; the history is in
[ADR 0011](docs/adr/0011-hybrid-search-reranking.md) and the [build log](docs/build-log.md).

## Write-ups

The build is written up on [Cloud Compass](https://cloudcompass.hashnode.dev/), including
[hybrid search vs. a reranker](https://cloudcompass.hashnode.dev/from-79-to-100-retrieval-hit-rate-hybrid-search-helped-a-reranker-made-it-worse),
[monitoring and eval gates](https://cloudcompass.hashnode.dev/knowing-when-your-rag-app-is-wrong),
[laptop to AWS](https://cloudcompass.hashnode.dev/shipping-a-rag-app-what-broke-between-my-laptop-and-aws) and
[cost controls](https://cloudcompass.hashnode.dev/making-my-rag-app-cheaper-without-making-it-wrong).

## Key design decisions

25 ADRs in [docs/adr](docs/adr/README.md). The ones that shape the system most:

- [0002](docs/adr/0002-vector-store.md) pgvector locally, S3 Vectors in AWS
- [0004](docs/adr/0004-chunking-strategy.md) / [0011](docs/adr/0011-hybrid-search-reranking.md) Chunks never cross a section; heading-path chunks, hybrid search and reranking
- [0007](docs/adr/0007-model-provider-abstraction.md) One module owns the model provider, so Ollama and Bedrock swap by config
- [0010](docs/adr/0010-evaluation.md) / [0025](docs/adr/0025-evaluation-in-ci.md) A versioned golden set and a quality gate in CI
- [0014](docs/adr/0014-ecs-fargate-for-the-app.md) / [0015](docs/adr/0015-network-without-nat.md) ECS Fargate with no NAT Gateway, to keep the dev bill near zero
- [0018](docs/adr/0018-answer-cache.md) / [0019](docs/adr/0019-routing-and-spend-cap.md) Answer cache, model routing and a daily spend cap

## Stack

| Layer | Choice |
|---|---|
| Web UI | React + TypeScript (Vite), Vitest |
| API | FastAPI, Pydantic v2 |
| Orchestration | LangChain (RAG), LangGraph (agent) |
| Models | Ollama locally; Amazon Bedrock (Nova, Titan Embeddings) in AWS |
| Vector store | pgvector locally; Amazon S3 Vectors in AWS |
| Agent interface | MCP server |
| Evaluation | Ragas, pytest |
| Observability | Langfuse, OpenTelemetry, CloudWatch |
| Infrastructure | Terraform, ECS Fargate (ARM64), Lambda, GitHub Actions with OIDC |

## Quick start

```bash
make setup          # Python and web deps, git hooks, .env
make up             # Postgres + pgvector
make smoke-ollama   # free local model check
make lint test

make fetch-sources  # AWS Well-Architected PDFs into data/raw/
make ingest         # load, chunk, embed, store (skips unchanged files)
make ask Q="What are the design principles of the Reliability pillar?"

make api            # terminal 1: API on :8000 (needs Cognito settings, see Phase 2c)
make web-dev        # terminal 2: UI on http://localhost:5173
```

No Ollama or database at hand? `make web-demo` runs the API with a scripted answer.

AWS setup (budgets, IAM, Bedrock) is in [docs/phase-0-setup.md](docs/phase-0-setup.md).
Run `make` to list every command.

## Roadmap

| Phase | Deliverable | State |
|---|---|---|
| 0 | Setup, FinOps guardrails, least-privilege IAM | Done |
| 1 | RAG with citations, fully local | Done |
| 1.5 | Quality gate: coverage, Dependabot | Done |
| 2 | Streaming + tracing, React UI, Cognito sign-in | Done (Bedrock switch waiting on quota) |
| 3 | Evaluation harness: golden set, floor calibration, baseline and gate | Done |
| 4 | Heading-path chunks, hybrid search, reranking | Done |
| 5 | MCP server and LangGraph agent | Done |
| 6 | Containers and supply chain, Helm on kind, Terraform: ECR via GitHub OIDC, ECS Fargate, Aurora | Done (first apply after Bedrock) |
| 7 | Prometheus + Grafana with SLO burn-rate alerts, guardrails, evaluation in CI | Done |
| 8 | Cost per question, answer cache (8a); model routing and a daily spend cap (8b) | In progress |

## Documentation

- [Phase 0 guide](docs/phase-0-setup.md)
- [Phase 1 guide](docs/phase-1-local-rag.md)
- [Phase 1.5 guide](docs/phase-1_5-quality-gate.md)
- [Phase 2a guide](docs/phase-2a-streaming-tracing.md)
- [Phase 2b guide](docs/phase-2b-web-ui.md)
- [Phase 2c guide](docs/phase-2c-cognito.md)
- [Phase 3 guide](docs/phase-3-evaluation.md)
- [Phase 4 guide](docs/phase-4-retrieval.md)
- [Phase 5a guide](docs/phase-5a-mcp.md)
- [Phase 5b guide](docs/phase-5b-agent.md)
- [Phase 6a guide](docs/phase-6a-containers.md)
- [Phase 6b guide](docs/phase-6b-kubernetes.md)
- [Phase 6c guide](docs/phase-6c-aws.md)
- [Phase 7a guide](docs/phase-7a-observability.md)
- [Phase 7b guide](docs/phase-7b-guardrails.md)
- [Phase 7c guide](docs/phase-7c-eval-in-ci.md)
- [Phase 8a guide](docs/phase-8a-cost-cache.md)
- [Phase 8b guide](docs/phase-8b-routing-budget.md)
- [Decisions (ADRs)](docs/adr/README.md) · [Investigations and incidents](docs/investigations/README.md)
- [Architecture](docs/architecture/README.md)
- [Architecture decision records](docs/adr/)
- [Build log](docs/build-log.md)
