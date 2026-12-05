# Architecture

Diagrams are Mermaid, so GitHub renders them and they change in the same commit
as the code. Two views:

- **Current state:** what exists in the repo today. Updated at the end of every phase.
- **Target:** where the project is heading. Changes only when a decision changes.

---

## Current state: Phase 8 (runs locally; AWS dev stack written in Terraform, not yet applied)

Phases 0–7 are done and Phase 8 (cost controls) is in progress. Everything below runs
locally with Docker Compose or on kind. The AWS stack in `infra/terraform` (ECS Fargate,
Aurora, CloudFront) is written and validated in CI but not applied yet: the first apply
waits on a Bedrock quota increase. Only Cognito, ECR, budgets, the GitHub OIDC roles and
the eval-index bucket exist in AWS today.

```mermaid
flowchart TB
  subgraph Clients
    UI[React UI<br/>apps/web, nginx]
    MCPC([MCP clients<br/>Claude Desktop, IDEs])
  end

  subgraph API["FastAPI (apps/api)"]
    AU{Access token valid?<br/>Cognito JWKS, cached}
    GI{Input screen<br/>prompt-injection patterns}
    CA{Answer cache<br/>exact, semantic off by default}
    BU{Daily spend cap<br/>degrades in steps}
    MODE{Mode}
    PIPE[RAG pipeline]
    AGENT[LangGraph agent<br/>max 3 searches]
    RET[Retriever<br/>hybrid: vector + full-text,<br/>similarity floor 0.62]
    GEN[Generate<br/>numbered sources, SSE stream]
    ROUTE{Refusal with strong<br/>evidence? escalate once}
    GG[Grounding check<br/>claims must cite sources]
  end

  MCPS[MCP server<br/>apps/mcp, read-only tools]

  subgraph Data["Postgres 17 + pgvector"]
    CH[(kb_chunks_SPACE<br/>HNSW + tsvector)]
    CT[(kb_answer_cache_DIMS)]
    SP[(kb_spend)]
  end

  OL[(Ollama<br/>llama3.2, nomic-embed-text)]
  BR[(Amazon Bedrock<br/>Nova, Titan; after quota)]

  subgraph Obs["Observability"]
    LF[Langfuse traces]
    PR[Prometheus + Grafana<br/>SLO burn-rate alerts]
  end

  ING[kb ingest<br/>heading-path chunks,<br/>fingerprints skip unchanged] --> CH

  UI -- "POST /api/ask/stream" --> AU --> GI
  GI -- blocked --> NF[Not found, $0]
  GI --> CA
  CA -- hit --> OUT[Answer + citations,<br/>tokens, cost, TTFT]
  CA -- miss --> BU --> MODE
  MODE -- pipeline --> PIPE --> RET
  MODE -- agent --> AGENT --> MCPS --> RET
  MCPC --> MCPS
  RET <--> CH
  RET -- nothing above floor --> NF
  RET --> GEN --> ROUTE --> GG --> OUT
  GEN <--> OL
  GEN -. AWS .-> BR
  CA <--> CT
  BU <--> SP
  GEN -. traces .-> LF
  AU -. /metrics .-> PR
```

Guardrails, cache, budget and routing wrap the pipeline and the agent alike
([ADR 0017](../adr/0017-guardrails.md), [0018](../adr/0018-answer-cache.md),
[0019](../adr/0019-routing-and-spend-cap.md)). Routing and the spend cap are off by default.

### CI and delivery

```mermaid
flowchart LR
  PR[Pull request] --> CI[ci: ruff, mypy, pytest + pgvector,<br/>web tests, terraform/tflint,<br/>checkov, gitleaks]
  CI --> IMG[Build images, Trivy scan,<br/>SBOM]
  IMG -- main only --> GHCR[(GHCR)]
  IMG -. main, once the role is set .-> ECR[(Amazon ECR<br/>via GitHub OIDC)]
  PR -- retrieval or dataset changes --> EV1[eval: retrieval tier<br/>~3 min, no model calls]
  NIGHT[Nightly or label eval:full] --> EV2[eval: full tier<br/>local model on CPU, seeded]
  EV1 & EV2 --> GATE{gate.toml floors<br/>+ baseline.json}
  IDX[(Private S3: eval index,<br/>checksum-verified)] -. OIDC read-only .-> EV1 & EV2
```

The sequence and sign-in diagrams below were drawn in Phase 2c and still describe the
request path; since then the steps in the diagram above sit around "retrieve" and
"generate".

### Ask: sequence

```mermaid
sequenceDiagram
  actor U as User
  participant UI as React UI
  participant API as FastAPI
  participant R as RagPipeline
  participant EM as Embeddings
  participant DB as pgvector
  participant LLM as Chat model

  U->>UI: question (Enter)
  UI->>API: POST /api/ask/stream (via Vite proxy)<br/>Authorization: Bearer <access token>
  API->>API: verify token with cached Cognito keys (401 if invalid)
  API->>R: stream(question)
  R->>EM: embed_query("search_query: " + question)
  EM-->>R: vector (768)
  R->>DB: ORDER BY embedding <=> vector LIMIT k
  DB-->>R: chunks + similarity
  R-->>API: sources
  API-->>UI: event: sources (section, page, similarity, excerpt)
  alt no chunk above the similarity floor
    R-->>API: done ("not found", no model call, $0)
  else
    R->>LLM: system rules + escaped sources in user message
    loop as the model writes
      LLM-->>R: token
      R-->>API: token
      API-->>UI: event: token (rendered as it arrives)
      opt user clicks Stop or closes the tab
        UI--xAPI: connection closed (AbortController)
        API->>R: close(): model stream ends, spans close
      end
    end
    LLM-->>R: token usage (last chunk)
    R-->>API: done (citations, tokens, cost, TTFT)
  end
  API-->>UI: event: done
  UI-->>U: answer, clickable citations, cited/uncited sources, metrics
  Note over R: Langfuse trace: rag.answer > retrieve, generate
```

### Data model

```mermaid
erDiagram
  kb_documents ||--o{ kb_chunks_SPACE : has
  kb_documents ||--o{ kb_ingest_state : "tracked in"
  kb_documents {
    text document_id PK
    text title
    text uri
  }
  kb_chunks_SPACE {
    text chunk_id PK
    text document_id FK
    int ordinal
    text section
    int page
    text content
    vector embedding
    tsvector content_tsv
  }
  kb_ingest_state {
    text space PK
    text document_id PK
    text fingerprint
    int chunk_count
  }
  kb_answer_cache_DIMS {
    bigserial id PK
    text namespace
    text question_norm
    vector embedding
    jsonb answer
    int hits
  }
  kb_spend {
    date day PK
    numeric usd
    int answers
  }
```

`SPACE` is the embedding space, for example `ollama_nomic_embed_text_768`. `DIMS` is its vector size. The cache namespace is a hash of everything that changes an
answer (model, prompt, corpus), so a change starts a fresh namespace instead of invalidating
entries ([ADR 0018](../adr/0018-answer-cache.md)).

---

### Sign-in: sequence (authorization code + PKCE)

```mermaid
sequenceDiagram
  actor U as User
  participant UI as React UI (oidc-client-ts)
  participant CG as Cognito managed login
  participant API as FastAPI

  U->>UI: Sign in
  UI->>UI: make code_verifier (random), code_challenge = SHA-256(verifier)
  UI->>CG: redirect /oauth2/authorize?code_challenge=…&state=…
  U->>CG: email + password (+ MFA if set up)
  CG->>UI: redirect back /?code=…&state=…
  UI->>CG: POST /oauth2/token (code + code_verifier)
  CG-->>UI: access token (60 min), ID token, refresh token (7 days)
  UI->>API: POST /api/ask/stream, Authorization: Bearer <access token>
  API->>API: check signature (cached JWKS), issuer, expiry, token_use=access, client_id
  API-->>UI: SSE stream (or 401)
  Note over UI,CG: before the access token expires, the refresh token gets a new one silently
```

## Target architecture (end of Phase 8)

Updated 2026-12-06 to match the AWS decisions taken in Phase 6c: Aurora instead of
S3 Vectors and DynamoDB ([ADR 0024](../adr/0024-aurora-serverless-for-aws.md)), ECS Fargate
and a one-off ingestion task instead of Lambda ([ADR 0014](../adr/0014-ecs-fargate-for-the-app.md)),
and no NAT Gateway ([ADR 0015](../adr/0015-network-without-nat.md)). Those ADRs become
Accepted when the dev stack is applied. The MCP server stays a stdio process on the
client's machine ([ADR 0012](../adr/0012-mcp-server.md)); a remote MCP endpoint in AWS is
not decided, so it isn't drawn.

```mermaid
flowchart TB
  user([User]) --> CF[CloudFront<br/>HTTPS on *.cloudfront.net]
  CF --> ALB[ALB<br/>accepts CloudFront only]

  subgraph VPC["VPC, two AZs, no NAT Gateway"]
    subgraph Public["Public subnets"]
      subgraph Task["ECS Fargate task, ARM64"]
        WEB[nginx + React UI<br/>:8080]
        API[FastAPI, SSE<br/>:8000]
      end
      ING[kb-ingest<br/>one-off Fargate task]
    end
    subgraph Private["Private subnets"]
      DB[(Aurora Serverless v2<br/>PostgreSQL + pgvector<br/>chunks, cache, spend)]
    end
  end

  ALB --> WEB --> API
  COG[Cognito] -.access tokens.-> API
  API --> DB
  ING --> DB
  API --> BR[Amazon Bedrock<br/>Nova, Titan embeddings]
  ING --> BR
  SM[Secrets Manager<br/>DB password] -.-> API
  S3GW[S3 gateway endpoint<br/>ECR layers] -.-> Task

  API -.traces.-> LF[Langfuse]
  API -.metrics, logs.-> CW[CloudWatch]
  GH[GitHub Actions<br/>OIDC, eval gate] -.images.-> ECR[(ECR)] -.-> Task
  TF[Terraform] -.provisions.-> VPC
```
