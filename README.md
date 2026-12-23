# dashboard-frontend — React 19 + TypeScript + GCP Cloud Run

Production-grade **React 19 / TypeScript** SPA for the orders dashboard, delivering sub-second
search and chart responses across 4 M+ orders. Served via multi-stage Docker build (Vite → Nginx),
deployed to GCP Cloud Run managed by **Pulumi TypeScript IaC**. Nginx acts as a BFF proxy —
routing `/api/*` to the Spring Boot backend. GKE deployment is also supported via `BACKEND_RUNTIME=gke`.

---

## Live Service

| Endpoint | URL |
|---|---|
| **App** | https://dash-react-frontend-77y7e2wykq-uc.a.run.app |
| **API Explorer** | https://dash-react-frontend-77y7e2wykq-uc.a.run.app/api-explorer |
| **Portfolio demo** | https://bganguly.github.io/#orders_dashboard |

> Served from Cloud Run; scales to zero when idle — first request after inactivity may have a brief cold-start delay.

---

## Using the App

1. **Search** — type in the search bar to query orders across all columns (name, notes, total, order ID, status, region, date) via the backend's `search_text` GIN trigram index; sub-second on 4 M+ rows.
2. **Filter** — use the sidebar to narrow by status, region, date range, or total amount; filters compose with search.
3. **Aggregates chart** — stacked bar chart of daily orders by product category; drag the brush to zoom into any date window.
4. **Dark mode** — system-preference detection via `useIsDark` hook; persisted to `localStorage`.

---

## Architecture

### Topology

```
┌─────────────────────────────────────────────────────────────────────────┐
│                              GCP Project                                │
│                                                                         │
│   Artifact Registry                                                     │
│   ┌──────────────────┐    ◄── gcloud builds submit (deploy.sh)         │
│   │  frontend image  │         Vite → Nginx multi-stage                │
│   │  backend image   │                                                  │
│   └──────────────────┘                                                  │
│           │ image pull                                                  │
│           ▼                                                             │
│   GKE Cluster: dash-full-cluster (us-central1-a)                       │
│   Namespace: dash-full                                                  │
│   ┌───────────────────────────────────────────────────────────────┐     │
│   │  Ingress + ManagedCertificate                                 │     │
│   │  react-dashboard.cascadestaffinggroup.com (IP: 34.111.20.9)  │     │
│   │                                                               │     │
│   │  Pod: dash-frontend (Nginx, port 80)                         │     │
│   │  ┌─────────────────────────┐       ┌──────────────────────┐   │     │
│   │  │ Nginx                   │       │ Spring Boot (8080)   │   │     │
│   │  │ • serves Vite dist      │ HTTPS │ • REST /api/*        │   │     │
│   │  │ • proxies /api/* ───────┼──────►│ • Flyway migrations  │   │     │
│   │  └─────────────────────────┘       └──────────┬───────────┘   │     │
│   └───────────────────────────────────────────────┼───────────────┘     │
│               ▲                                   │ JDBC (Neon pooler)  │
│           Browser (HTTPS)         ┌───────────────▼────────────┐       │
│                                   │  Neon serverless PostgreSQL│       │
│                                   │  4 M+ orders               │       │
│                                   │  GIN trigram index         │       │
│                                   │  pre-agg summary tables    │       │
│                                   └────────────────────────────┘       │
│                                                                         │
│   Pulumi TypeScript (infra/index.ts) manages GKE + frontend deployment  │
│   BACKEND_RUNTIME=gke in springboot-dashboard-backend deploy.sh         │
└─────────────────────────────────────────────────────────────────────────┘

Deploy flow
───────────
local machine
  └─ deploy.sh
       ├─ [1] local   → Vite dev server on :3006
       └─ [2]/[3]     → gcloud builds submit → Artifact Registry
                        → auto-detects GKE cluster (dash-full-cluster)
                        → deploys to GKE (BACKEND_RUNTIME=gke)
```

### Key design decisions

| Concern | Approach |
|---|---|
| **BFF proxy** | Nginx forwards `/api/*` to Spring Boot; browser sees a single origin, no CORS. |
| **Image build** | `gcloud builds submit` — no local Docker required. Content-hash tag skips rebuilds when source is unchanged. |
| **Search** | GIN trigram index on denormalized `search_text` column in Neon PostgreSQL; sub-second on 4 M+ rows without touching raw `orders`. |
| **Aggregates** | Pre-aggregated summary tables in Neon — chart queries never hit the raw `orders` table. |
| **Pagination** | Keyset cursor `(placedAt, orderId)` — O(1) deep-page navigation, no OFFSET scans. |
| **IaC** | Pulumi TypeScript (`infra/index.ts`) — GKE deployment, Ingress, ManagedCertificate, and `BACKEND_URL` env declared as code. |

---

## Stack

| Component | Implementation |
|---|---|
| **React / TypeScript front-end** | React 19, TypeScript, Vite, Tailwind CSS, Recharts |
| **BFF layer** | Nginx reverse proxy — `/api/*` → Spring Boot |
| **Runtime** | GKE (dash-full-cluster, namespace dash-full) — always warm, served via Ingress + ManagedCertificate |
| **IaC** | Pulumi TypeScript (`infra/index.ts`) — GKE deployment, Ingress, ManagedCertificate, and `BACKEND_URL` env declared as code |
| **Image build** | `gcloud builds submit` — remote Cloud Build, no local Docker |
| **Performance** | Sub-second chart from pre-aggregated Neon tables; sub-second search via GIN trigram index on `search_text` |

---

## Deployment / Running

```bash
./scripts/deploy.sh      # [1] local dev · [2] lite · [3] full
./scripts/infra-down.sh  # [1] stop local · [2] destroy lite · [3] destroy full
```

| Action | Script | Prompt |
|---|---|---|
| Start local dev server (port 3006) | `./scripts/deploy.sh` | `[1]` |
| Deploy lite to GCP (GKE) | `./scripts/deploy.sh` | `[2]` |
| Deploy full to GCP (GKE) | `./scripts/deploy.sh` | `[3]` |
| Stop local dev server | `./scripts/infra-down.sh` | `[1]` |
| Teardown GCP lite stack | `./scripts/infra-down.sh` | `[2]` |
| Teardown GCP full stack | `./scripts/infra-down.sh` | `[3]` |

`deploy.sh` auto-detects the GKE cluster (`dash-full-cluster`) and deploys to GKE (`BACKEND_RUNTIME=gke`). Deploy backend first (`springboot-dashboard-backend`) with `BACKEND_RUNTIME=gke` before deploying this service — `deploy.sh` reads the backend's Pulumi output for `BACKEND_URL`. The Next.js frontend (`dashboard-nextjs`) uses the Cloud Run backend path and is unrelated to deploys here.

Override the backend target for local dev:

```bash
BACKEND_URL=http://other-host:8080 ./scripts/deploy.sh
```

### Cost

| Resource | Cost |
|---|---|
| **GKE node (e2-standard-2)** | ~$48/mo always-on; use a stop/start schedule to reduce to ~$5–8/mo |
| **Neon serverless PostgreSQL** | Shared with backend — free tier covers demo usage |
| **Artifact Registry** | Negligible at demo image count |
| **Cloud Build** | Negligible at demo build frequency |

---

## Scale & Performance

> **4 M+ orders** served with sub-second search and chart responses. Full-text search hits a single GIN trigram index on `search_text`; chart aggregates hit pre-aggregated summary tables — neither touches the raw `orders` table on the hot path.

```
Browser ──HTTPS──► Ingress / GKE (Nginx) ──proxy /api/*──► Spring Boot / GKE ──JDBC (Neon pooler)──► Neon PG
                   dash-full-cluster                        dash-full namespace                        4 M+ rows
                   react-dashboard.cascadestaffinggroup.com always warm                                GIN trigram index
```

---

## Features

- **Orders table** — paginated (keyset cursor), sortable (ID / customer / total / date), filter sidebar (status, region, date range, total range)
- **Full-text search** — multi-token AND search across all visible columns via backend `search_text` GIN trigram index; sub-second on 4 M+ rows
- **Aggregates chart** — stacked bar chart of daily orders by product category; sub-second from pre-aggregated tables, never queries raw orders
- **Date brush** — Recharts brush on the aggregates chart; drag to zoom into any date window
- **Dark mode** — system-preference detection via `useIsDark` hook; light / dark / system toggle
- **BFF proxy** — Nginx forwards `/api/*` to Spring Boot; browser sees a single origin, no CORS
