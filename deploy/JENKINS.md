# Inventory releases with Jenkins

The legacy root `Jenkinsfile` and local `compose.yaml` are unchanged. Do not point either new job at them. After review, retire any legacy auto-deploy job before enabling a replacement targeting the same host. The new Compose project names create new containers and database volumes; they do **not** migrate any existing deployment data. Back up and plan migration separately before switching live traffic.

| Job (at Jenkins root) | Git branch specifier | Script path | Trigger |
|---|---|---|---|
| `inventory-staging` | `*/staging` | `Jenkinsfile.staging` | Run once manually to initialize SCM polling; then polls every ~5 minutes |
| `inventory-production` | `*/production` | `Jenkinsfile.production` | Manual build with `STAGING_BUILD`, then explicit approval |

Use **Pipeline script from SCM → Git** in both jobs, with `https://github.com/Reach-11/inventory-management.git`. Create the environment branches from a revision that already contains these scripts. Protect both branches; limit pipeline changes and job configuration to trusted maintainers. Do not enable a webhook or polling on the production job, and keep production agents and credentials out of reach of untrusted jobs. If using Jenkins folders, change the Copy Artifact job name and source permission to match.

## Agent and credentials setup

Install Declarative Pipeline, Git, Credentials Binding, Copy Artifact and JUnit. Give the jobs separate trusted Linux agents with labels matching their names. Both agents need Git, Bash, Docker CLI with Compose v2 supporting `up --wait`, curl and jq; staging needs Java 25, and production needs Skopeo. Create/test a named Docker context on each agent: `inventory-staging` or `inventory-production`. Use separate Docker hosts and authenticated transport (SSH or TLS). Each agent must reach its own app health endpoint.

Set the following as administrator-controlled Jenkins environment variables, not user-entered build parameters. The example values are illustrative:

| Variable | Staging example | Production example |
|---|---|---|
| `INVENTORY_DOCKER_CONTEXT` | `inventory-staging` | `inventory-production` |
| `INVENTORY_DOCKERHUB_IMAGE` | `docker.io/yourteam/inventory` | same as staging |
| `INVENTORY_HARBOR_IMAGE` | not used | `harbor.example.com/apps/inventory` |
| `INVENTORY_APP_PORT` | `8081` | `8081` on the separate production host |
| `INVENTORY_BIND_IP` | defaults to `127.0.0.1` | defaults to `127.0.0.1` |
| `INVENTORY_HEALTH_URL` | staging URL ending in `/actuator/health` | production URL ending in `/actuator/health` |
| `INVENTORY_PRODUCTION_APPROVERS` | not used | comma-separated Jenkins reviewer user/group IDs |
| `POSTGRES_DB` | defaults to `inventory` | defaults to `inventory` on the separate production host |

Set the health URL to reach the exact Compose deployment from its agent. Prefer loopback via a local agent or a trusted reverse proxy; if you change the bind IP, restrict exposure. Agent shell environment can supply the deployment settings; `INVENTORY_PRODUCTION_APPROVERS` must be visible as a Jenkins pipeline environment variable even without an agent. Use a reviewer who is not the release initiator. Jenkins administrators can approve regardless of the submitter list, so restrict admin and Replay privileges.

Create Jenkins **Username with password** credentials:

- Staging job: `inventory-dockerhub-staging` (read/write for the staging image repo), `inventory-staging-db`.
- Production job: `inventory-dockerhub-production-read` (read-only), `inventory-harbor-production` (Harbor robot with pull/push for the target project), `inventory-production-db`.

Each deployment injects its own database credentials and Spring profile at runtime. No registry or database credentials belong in Git or in the app image.

## Release sequence

1. Push reviewed code to `staging`. Jenkins runs Gradle tests, builds and pushes one image, deploys it by digest, and waits for a successful health response. Only then does the successful build archive `release.txt` with the Git commit and image digest.
2. Fast-forward `production` to the exact commit that passed staging with your authorized Git workflow. A merge creating a different commit will be rejected by the production job.
3. Manually start production with the successful staging build number. Check the commit and digest in the approval prompt. After approval Jenkins copies that exact digest to Harbor and deploys it by digest. It does not rebuild.
4. If the production health check fails, the build fails. No automatic rollback is performed. Keep the prior Harbor digest and release record and follow the rollback plan for your databases and deployment before sending traffic.

The approval prompt does not hold a Jenkins executor. The production job refuses to proceed without an approver list or if the checkout changed. Keep enough successful staging artifacts and registry images for your release/rollback window.

Local smoke test (no real services): `bash ci/test-jenkins-release.sh`.
