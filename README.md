# Polaris AI Platform

[![CI](https://github.com/arash00009/polaris-ai-platform/actions/workflows/ci.yml/badge.svg)](https://github.com/arash00009/polaris-ai-platform/actions/workflows/ci.yml)

Polaris is a small AI service with everything around it that you need to run it: tests, security scans, deployment, monitoring and cost tracking. It all runs on my own computer, in a local Kubernetes cluster.

I built it to learn how this kind of platform fits together, and to have something real to show when I apply for DevOps jobs. It has never had real users, and I only have a CPU, no GPU.

I used an AI assistant (Claude) as support while building it. I review the changes, and I run and check them on my own machine.

## What happens to a request

```
you → Traefik → gateway → AI service → language model (Ollama)
```

- The **gateway** checks your API key and stops you if you send too many requests.
- The **AI service** is written in Python with FastAPI. It passes your question to the model and returns the answer.
- The **model** is a small Llama 3.2 that can run on a CPU.

This is how the dev environment works. Staging and prod skip the gateway and use a fake model with fixed answers.

## What happens to a code change

1. GitHub Actions runs the tests, looks for leaked secrets and scans the image for known vulnerabilities.
2. It starts a temporary cluster, deploys the service there and sends it a real request.
3. On `main`, the image is signed and published to GitHub's registry.
4. I build an image on my machine and write its version into a second repo, [polaris-gitops](https://github.com/arash00009/polaris-gitops). Argo CD sees the change and updates the cluster. Prod waits until I start the sync by hand.
5. The new version first gets half of the pods. If Prometheus shows too many errors or slow answers, the rollout stops.

Steps 3 and 4 are not connected yet. The cluster runs images I built locally, not the signed ones from GitHub.

## Tools

| Area | What I use |
|---|---|
| Service | Python, FastAPI, Ollama |
| Cluster | k3d, Helm, Traefik |
| Delivery | GitHub Actions, Argo CD, Argo Rollouts |
| Monitoring | Prometheus, Grafana, Loki, Tempo, OpenTelemetry |
| Security | Trivy, gitleaks, Cosign, Kyverno, Sealed Secrets |
| Cost | OpenCost, with made-up prices |

## Try it

You need Linux or WSL2 with Docker. The Windows setup is in [docs/deployment.md](docs/deployment.md).

```bash
git clone https://github.com/arash00009/polaris-ai-platform.git
cd polaris-ai-platform

make tools-install   # downloads k3d, kubectl, helm and the other tools
make doctor          # checks that your machine is ready
make cluster-up      # starts the local cluster
make smoke           # checks that the cluster works
```

To run only the AI service, without a cluster and with the fake model:

```bash
make app-install
make app-run         # http://127.0.0.1:8000/docs
```

`make help` shows everything else. The full setup, with monitoring and Argo CD, takes more steps and a lot more memory.

## Things that went wrong

These taught me the most:

- **A script that was never in Git.** Everything worked on my machine but failed in GitHub Actions. One line in `.gitignore` had been hiding a build script for three phases.
- **A test that found nothing.** I broke a setting on purpose to see if my checks would notice. They did not, because the pods never restarted when only the config changed.
- **A model that was too slow.** The first answer took 50 seconds, and my timeout was 30.
- **A deployment nobody had updated.** I forgot to commit a change, so Argo CD kept an old version running next to the new one for 46 hours.

More of them are in [docs/troubleshooting.md](docs/troubleshooting.md).

## What is missing

- The cluster does not use the signed images yet.
- Customers are separated by API key and limits only. They share the same pods.
- I have not shown an automatic rollback of a bad version, only that the rollout stops.
- The small model is not very good. It scored 0.06 out of 1 on my own test questions, which only look for certain keywords.
- CPU and memory limits are estimates. I have not load tested them.

## Where to look

| If you want to see | Open |
|---|---|
| The design and why I chose it | [docs/architecture.md](docs/architecture.md) |
| The pipeline | [.github/workflows/ci.yml](.github/workflows/ci.yml) |
| The service and the gateway | [app/](app/) |
| The Helm chart | [helm/ai-platform/](helm/ai-platform/) |
| Every decision, one by one | [docs/adr/](docs/adr/README.md) |
| How I broke it on purpose | [docs/failure-engineering.md](docs/failure-engineering.md) |
| The long build log | [docs/status.md](docs/status.md) |
