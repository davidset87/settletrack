# SettleTrack

**Securities settlement tracker** — a full-stack portfolio project inspired by post-trade processing: trades are captured, matched and settled (or failed) through a strict state machine.

**Live demo:** https://d779thtz8w681.cloudfront.net
**API:** https://settletrack-api-davidset.azurewebsites.net/api/trades

> The API runs on a free Azure plan: the first request after a period of inactivity can take 10–20 seconds (cold start).

## Architecture

```mermaid
flowchart LR
    U[Browser] -->|HTTPS| CF[CloudFront]
    CF -->|Origin Access Control| S3[(S3 private bucket<br/>Angular build)]
    U -->|REST / JSON| API[ASP.NET Core Web API<br/>Azure App Service]
    API --> DB[(SQLite via EF Core)]
    GH[GitHub Actions] -->|OIDC, no stored keys| S3
    GH -->|publish profile| API
```

## Trade lifecycle

```mermaid
stateDiagram-v2
    [*] --> Pending
    Pending --> Matched
    Pending --> Failed
    Matched --> Settled
    Matched --> Failed
    Settled --> [*]
    Failed --> [*]
```

`Settled` and `Failed` are final. An invalid transition returns **409 Conflict** (RFC 7807 ProblemDetails). The rules live in the domain entity (`Trade`), not in the controller.

## API

| Method | Route | Description |
|---|---|---|
| GET | `/api/trades` | List trades (optional `status` and `isin` filters) |
| GET | `/api/trades/summary` | Counts per status, settlement rate, due today, overdue |
| POST | `/api/trades` | Create a trade (starts as `Pending`) |
| PATCH | `/api/trades/{id}/status` | Move a trade to a new status (validated by the state machine) |

Validation errors return **400** with details; unknown ids return **404**.

## Tech stack

- **Backend:** C# / .NET 10, ASP.NET Core Web API, EF Core 10, SQLite, `TimeProvider` for testable dates
- **Frontend:** Angular 21 (standalone components, signals, reactive forms, new control flow)
- **Tests:** xUnit (31 tests, including API integration tests with `WebApplicationFactory`) and Vitest (11 tests)
- **Cloud:** Azure App Service (API), AWS S3 + CloudFront (frontend)
- **CI/CD:** GitHub Actions — three workflows (see below)

## CI/CD

| Workflow | Trigger | What it does |
|---|---|---|
| `Frontend CI` | push / PR on the frontend | `npm ci`, unit tests, production build |
| `Deploy API to Azure` | push on `SettleTrack.Api/**` or `SettleTrack.Tests/**` | runs the 31 tests, publishes, deploys to Azure App Service |
| `Deploy frontend to AWS` | push on `settletrack-frontend/**` | tests, build, `s3 sync`, CloudFront invalidation |

The AWS deployment uses **GitHub OIDC**: no AWS access keys are stored in GitHub. The IAM role can only be assumed by the `main` branch of this repository and has a least-privilege policy (one bucket, one distribution). The S3 bucket is private and only readable by the CloudFront distribution (Origin Access Control).

`infra/aws-setup.sh` creates all AWS resources (bucket, OAC, distribution, OIDC provider, role) and is safe to re-run.

## Run locally

```powershell
# API (http://localhost:5000 or the port shown in the console)
dotnet run --project SettleTrack.Api

# Frontend
cd settletrack-frontend
npm ci
npm start
```

## Run the tests

```powershell
dotnet test SettleTrack.Tests          # 31 xUnit tests
cd settletrack-frontend
npx ng test --no-watch                 # 11 Vitest tests
```

## Design decisions

- **State machine in the domain**: transitions are enforced by the `Trade` entity, so every entry point respects them.
- **ProblemDetails everywhere**: consistent error format (400, 404, 409).
- **Integration tests on a real pipeline**: each test run uses a temporary SQLite file through `WebApplicationFactory`.
- **Private bucket + CloudFront OAC**: the site is never served directly from S3.
- **Keyless deployment**: OIDC instead of long-lived credentials.

## Known limitations

- SQLite is used for simplicity; a production system would use a managed relational database.
- No authentication or multi-user support.
- The API runs on a free plan with cold starts.
- No custom domain; the site uses the default CloudFront URL.