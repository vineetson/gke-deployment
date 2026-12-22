# Deploy GKE with Terraform and GitHub Actions

This repository takes a small Python HTTP service from Git to a public HTTPS endpoint on Google Kubernetes Engine (GKE). Use it to learn how to provision a cluster, ship a container to it, verify which commit is serving traffic, and tear down the environment afterward.

## Architecture

### The problem this design solves

Imagine you have `main.py` running on your laptop. To let someone use it, you need an environment that can run it continuously, a repeatable way to put a new version there, and an address that keeps working as instances are replaced. A second developer should be able to reproduce the deployment from the repository. They should also be able to answer three questions after a release.

| Question | How this repository answers it |
| --- | --- |
| **What infrastructure exists, and what will change?** | Terraform declares the resources in version-controlled files. The infrastructure workflow shows the proposed changes, and a private Cloud Storage bucket holds shared state across runs. |
| **Which app version is running, and how did it get there?** | GitHub Actions checks the app, builds a container from the commit, and publishes it to Artifact Registry. The release job deploys the exact image digest and waits for the rollout. The Python app's `/version` response identifies the commit. |
| **How does a user reach the app while Pods are replaced?** | A DNS name resolves to the load balancer's static IP. The load balancer presents the managed TLS certificate and sends requests to healthy Pod endpoints maintained by GKE. |

The first infrastructure apply brings up a working stack with Google's sample container. The app pipeline then replaces that container image with the Python app in this repository. That order gives you a way to verify the infrastructure before diagnosing an app build or release.

### How a release reaches GKE

```mermaid
flowchart LR
    Git["GitHub repository<br/>Python, Terraform, workflows"]
    CI["Workload CI/CD<br/>Test, build, publish, deploy"]
    TF["Infrastructure workflow<br/>Plan, apply, destroy"]
    WIF["Workload Identity Federation<br/>Short-lived Google Cloud access"]
    State[("Private Cloud Storage<br/>Terraform state and locking")]
    Registry[("Artifact Registry<br/>Versioned container images")]
    GKE["GKE Deployment<br/>hello-world"]

    Git --> CI
    Git --> TF
    TF -. "authenticates through" .-> WIF
    CI -. "authenticates through" .-> WIF
    TF -->|reads and writes| State
    TF -->|creates the cluster and Deployment| GKE
    CI -->|publishes the image| Registry
    CI -->|sets the image digest| GKE
    GKE -->|nodes pull the image| Registry

    classDef automation fill:#DBEAFE,stroke:#2563EB,color:#172554;
    classDef identity fill:#F3E8FF,stroke:#9333EA,color:#3B0764;
    classDef storage fill:#FEF3C7,stroke:#B45309,color:#451A03;
    classDef workload fill:#DCFCE7,stroke:#15803D,color:#14532D;
    class Git,CI,TF automation;
    class WIF identity;
    class State,Registry storage;
    class GKE workload;
```

1. **Create the deployment target.** A Cloud Shell administrator creates the state bucket, the GitHub deployment service account, the node service account, and the Workload Identity Federation (WIF) provider. From GitHub, run the Terraform workflow with `plan`, review the changes, then run `apply`. Terraform creates the network, GKE cluster, node pool, registry, Kubernetes resources, and load balancer. [Bootstrap commands](#3-bootstrap-google-cloud) · [First infrastructure run](#5-plan-review-and-apply)
2. **Test the app change.** A pull request that changes the app runs the Python smoke test on a GitHub runner. The test starts the server and checks its greeting, health endpoint, and version response. A failure stops the deployment job from running. [Workload workflow](.github/workflows/hello-world.yml)
3. **Publish and roll out.** An app change merged into `master`, or a manual workload run on `master`, builds the Docker image. WIF exchanges the authorized workflow's GitHub identity for short-lived Google Cloud credentials. The workflow pushes the image to Artifact Registry, reads its digest, and patches the `hello-world` container in `default/hello-world`. GKE nodes pull that digest using the node service account. [Dockerfile](gke-hello-world/app/Dockerfile) · [Release instructions](#release-the-python-app)
4. **Verify the release.** GitHub Actions waits for Kubernetes to report a successful rollout. If that wait fails, the job attempts to restore the previous image and reports a failure. Compare the public `/version` response with the workflow's commit SHA to verify traffic reaches the intended release. [Verification commands](#check-what-is-running)

Terraform owns the workload definition, including replica count, port, probes, and Service. The app pipeline owns the container image on an existing Deployment. The `ignore_changes` rule keeps a later Terraform apply from reverting the release. If infrastructure is rebuilt, the new Deployment starts with the seed image, and you run the app pipeline again. [Terraform workload definition](gke-hello-world/k8s.tf)

### How GitHub authenticates to Google Cloud without a key

A GitHub-hosted runner needs permission to change Google Cloud resources for the duration of a deployment. Workload Identity Federation (WIF) makes that permission depend on the identity of the running job. GitHub proves where the job came from, Google Cloud checks that proof, and the job receives short-lived credentials for a Google Cloud service account. There is no service account private key to generate, upload to GitHub Secrets, or rotate. [Google Cloud guide to WIF for deployment pipelines](https://docs.cloud.google.com/iam/docs/workload-identity-federation-with-deployment-pipelines)

```mermaid
sequenceDiagram
    participant Job as GitHub Actions runner
    participant GitHub as GitHub OIDC issuer
    participant STS as Google Security Token Service
    participant IAM as Google IAM Credentials API
    participant API as Google Cloud APIs

    Job->>GitHub: Request a GitHub ID token for the WIF provider
    GitHub-->>Job: Signed token with repository, repository ID, and ref
    Job->>STS: Exchange the GitHub ID token
    Note over STS: Verify issuer, audience, and provider condition
    STS-->>Job: Federated Google credential
    Job->>IAM: Request a deployment service account access token
    Note over IAM: Check Workload Identity User on the service account
    IAM-->>Job: Short-lived service account access token
    Job->>API: Call Google Cloud as the deployment service account
    Note over API: Check the service account's roles on the target resource
```

1. **GitHub proves the job's identity.** The workflow grants `id-token: write`, which allows the job to request a signed OpenID Connect (OIDC) ID token from `https://token.actions.githubusercontent.com`. The token has claims such as `repository`, `repository_id`, and `ref`. Its audience identifies the Google WIF provider it is meant for. The app pull-request test has no `id-token: write`; the app deploy job requests it only for authorized branch runs. [App workflow](.github/workflows/hello-world.yml) · [Terraform workflow](.github/workflows/terraform.yml)
2. **Google establishes trust.** The workload identity pool groups the external identities. Its OIDC provider trusts GitHub's issuer, maps GitHub claims to Google attributes, and checks that the repository name, numeric repository ID, and `refs/heads/master` match the bootstrap configuration. Google's Security Token Service (STS) validates the token and exchanges it for a federated credential when those checks pass. [Provider setup commands](#configure-github-oidc-federation)
3. **Google authorizes impersonation.** The `roles/iam.workloadIdentityUser` binding is on the deployment service account. Its member is a `principalSet` scoped to the mapped repository attribute in the pool. That grant lets the accepted GitHub identity request a short-lived access token as `github-actions-terraform`. The service account's own IAM roles determine what the token can do, such as read and write Terraform state, publish an image, or manage GKE. [WIF and service account impersonation](https://docs.cloud.google.com/iam/docs/workload-identity-federation)
4. **The workflow uses automatic credentials.** After checkout, `google-github-actions/auth` uses `WIF_PROVIDER` to find the provider and `GCP_SERVICE_ACCOUNT` to select the account to impersonate. These repository variables are resource identifiers. The action makes a temporary external-account credential configuration available to subsequent steps. Terraform and `gcloud` use it to obtain Google credentials when needed. Keep the generated `gha-creds-*.json` files out of commits and build artifacts. [GitHub Actions auth configuration](https://github.com/google-github-actions/auth)

The deploy account handles actions from GitHub. The `gke-hello-nodes` account is attached to the node pool and lets GKE nodes pull the published image. The runner's `roles/iam.serviceAccountUser` grant on that node account allows Terraform to attach it to the node pool. `roles/iam.workloadIdentityUser` is a separate grant on the deploy account for GitHub impersonation. [Node identity setup](#create-the-node-identity)

To verify the integration, run a Terraform `plan` from `master`. **Verify GCP authentication** requests a Google access token without printing it. A provider condition error points to the repository or branch trust. An impersonation error points to the service account's WIF binding. If token acquisition succeeds but GCS init or a deployment operation fails with `403`, check the deployment account's roles on the specific resource. [Troubleshoot GitHub OIDC](#wif-rejects-the-github-token)

### How a browser request reaches a Pod

```mermaid
flowchart LR
    Browser["Browser"]
    DNS["Cloud Endpoints DNS"]
    Edge["Static IP · port 443<br/>HTTPS proxy and managed TLS"]
    Backend["URL map and backend service<br/>HTTP health checks"]

    subgraph Cluster["GKE in a dedicated VPC"]
        direction TB
        Svc["Kubernetes Service<br/>NEG annotation"]
        NEG["Zonal network endpoint group<br/>Pod IPs and ports"]
        Pods["Python Pods<br/>Private nodes · port 8080"]
        NAT["Cloud NAT<br/>Outbound access"]
        Svc -. "registers endpoints through GKE" .-> NEG
        NEG -->|HTTP| Pods
        Pods -. "outbound traffic" .-> NAT
    end

    Browser -. "resolves hostname" .-> DNS
    DNS -. "points at the static IP" .-> Edge
    Browser -->|HTTPS| Edge
    Edge --> Backend
    Backend -->|sends traffic to healthy endpoints| NEG

    classDef edge fill:#DBEAFE,stroke:#2563EB,color:#172554;
    classDef network fill:#F3E8FF,stroke:#9333EA,color:#3B0764;
    classDef workload fill:#DCFCE7,stroke:#15803D,color:#14532D;
    class Browser,DNS,Edge,Backend edge;
    class Svc,NEG,NAT network;
    class Pods workload;
```

1. **Resolve the name and connect.** Cloud Endpoints publishes the demo hostname pointing to the load balancer's static IP. The browser connects on TCP `443`, where the HTTPS proxy presents the managed certificate and terminates TLS.
2. **Find a healthy backend.** The URL map sends the request to the backend service. The backend checks `/` on port `8080` using HTTP. The firewall allows the relevant Google load balancer and health-check traffic to reach that port. [Load balancer module](gke-lb/lb.tf) · [Health-check settings](gke-hello-world/lb.tf)
3. **Forward to a Pod.** A network endpoint group, or NEG, is a list of backend IP addresses and ports. The `ClusterIP` Service selects `app=hello-world` Pods and its annotation tells GKE to keep the zonal NEG in sync. The load balancer forwards to a healthy Pod IP from that NEG. As Pods come and go, GKE updates the endpoints while the browser keeps using the same hostname. [Kubernetes Service](gke-hello-world/k8s.tf)
4. **Keep node egress separate.** The node pool has private IPs. Cloud NAT lets the nodes make outbound connections, for example to a container registry. Incoming web requests follow the load balancer and NEG path shown above. [VPC and NAT configuration](gke-hello-world/network.tf)

### Design choices and their limits

| Design choice | Why it fits this project |
| --- | --- |
| **Terraform with a GCS backend** | GitHub runners are temporary. Shared remote state lets each run identify the resources that belong to this deployment. GCS locking coordinates access to that state, and bucket versioning provides recovery points. Cloud Shell creates the bucket first because Terraform needs it before `init`. |
| **Two GitHub Actions workflows in one repository** | Infrastructure changes need a deliberate plan and approval. App changes need a quick path through tests and rollout. Separate workflows give each change its own trigger while letting one team review both in Git. |
| **WIF and separate runner and node identities** | A workflow can obtain short-lived access when it runs. A node only needs the narrower runtime permissions to run workloads and pull images. The two workflows currently share one deployment service account, so the app release identity has the same Google Cloud permissions as infrastructure CI. |
| **GKE Standard with one zonal node pool** | This is a Kubernetes learning environment. You can see how rollouts, probes, nodes, and load-balancer backends work together and manage the node pool in Terraform. The cluster and NEG are zonal, so a zone outage can take the demo offline. |
| **Regional Artifact Registry and image digests** | The registry gives GitHub Actions and the GKE nodes a Google IAM-controlled place to publish and pull images. The digest lets you trace a release to an exact image even if a tag is reused. |
| **A VPC-native cluster with private nodes** | Dedicated subnet ranges make Pod IPs usable as load-balancer endpoints. Private nodes use NAT for outbound traffic. The demo exposes the authenticated GKE control plane so GitHub-hosted runners can reach it. The public application endpoint is separate from the control plane. |
| **Cloud Endpoints hostname and managed TLS** | The demo needs a stable, verifiable HTTPS address without buying a domain or rotating certificates manually. Cloud Endpoints supplies the DNS name, and the Google-managed certificate serves that name once provisioning succeeds. |

### Implementation checklist

| Step | What to do | Ready to continue when |
| --- | --- | --- |
| 1. Choose a target | Check the [prerequisites](#1-prerequisites) and [set your project and repository values](#2-choose-your-project-and-github-repository). | The GitHub repository has the workflows on its default branch and you have a billed GCP project and a valid zone. |
| 2. Bootstrap access and state | [Run the Cloud Shell commands](#3-bootstrap-google-cloud) and [set the GitHub variables](#4-set-github-repository-variables). | The private bucket exists, the node identity exists, and WIF trusts the repository and branch you will deploy from. |
| 3. Create infrastructure | Run [Terraform plan and apply](#5-plan-review-and-apply) in GitHub. | Apply succeeds and the logs show the cluster, registry, load balancer IP, and URL. The seed Deployment is running. |
| 4. Release and test | [Deploy the Python image](#release-the-python-app), then [verify the public endpoint](#check-what-is-running). | The workload workflow succeeds, the managed certificate is `ACTIVE`, and HTTPS `/version` reports the release commit. |
| 5. Retire the environment | Run [Terraform destroy](#8-tear-down-the-demo), then use the [post-destroy cleanup](#remove-the-cloud-shell-bootstrap) if you are done with the demo. | Terraform reports that the stack was destroyed, and you have decided which separately created setup resources to keep or remove. |

### Where to make changes

| What you want to change | Start here |
| --- | --- |
| Python response or HTTP routes | [`gke-hello-world/app/main.py`](gke-hello-world/app/main.py) |
| Python runtime, container entrypoint, or build arguments | [`gke-hello-world/app/Dockerfile`](gke-hello-world/app/Dockerfile) |
| Deployment replicas, probes, container port, or Service | [`gke-hello-world/k8s.tf`](gke-hello-world/k8s.tf) |
| Node pool, VPC, or Artifact Registry | [`gke.tf`](gke-hello-world/gke.tf), [`network.tf`](gke-hello-world/network.tf), and [`artifact_registry.tf`](gke-hello-world/artifact_registry.tf) |
| HTTPS load balancer, Cloud Endpoints, or managed TLS | [`gke-lb/`](gke-lb/) |
| Infrastructure CI/CD or remote state | [`terraform.yml`](.github/workflows/terraform.yml) and [`backend.tf`](gke-hello-world/backend.tf) |
| App CI/CD | [`hello-world.yml`](.github/workflows/hello-world.yml) |

## 1. Prerequisites

- A Google Cloud project with billing enabled and an account that can enable APIs, administer project IAM, manage service accounts and WIF, and create a Cloud Storage bucket. If you are using a managed project, ask its administrator to run the bootstrap steps.
- A GitHub account and permission to push to the repository, configure its Actions variables, and run workflows.
- [Google Cloud Shell](https://shell.cloud.google.com/) with Bash, `gcloud`, Git, and the GitHub CLI (`gh`). Run `gcloud version`, `git --version`, and `gh --version` to check. [Install GitHub CLI](https://cli.github.com/) if it is missing.
- An available GKE zone in your chosen region, sufficient Compute Engine quota, and a project budget. GKE, nodes, Cloud NAT, the load balancer, and storage can incur charges.

Run the shell commands in Cloud Shell unless a step says to use the GitHub website. Terraform runs on GitHub's runner. The workflow installs Terraform `1.10.5` and the GKE authentication plugin.

## 2. Choose your project and GitHub repository

Replace the placeholder values below. Run this block again if you open a new shell. Keep the application name settings aligned with the defaults in [variables.tf](gke-hello-world/variables.tf).

```bash
PROJECT_ID="YOUR_GCP_PROJECT_ID"
REGION="YOUR_GCP_REGION"      # example: us-central1
ZONE="YOUR_GCP_ZONE"          # example: us-central1-a
GITHUB_OWNER="YOUR_GITHUB_USER_OR_ORG"
GITHUB_REPO="YOUR_GITHUB_REPOSITORY"
REPO="${GITHUB_OWNER}/${GITHUB_REPO}"
BRANCH="master"

NAME="gke-hello"
ENV_NAME="dev"
CLUSTER="${NAME}-${ENV_NAME}"
DEPLOY_SA_NAME="github-actions-terraform"
DEPLOY_SA="${DEPLOY_SA_NAME}@${PROJECT_ID}.iam.gserviceaccount.com"
NODE_SA="${NAME}-nodes@${PROJECT_ID}.iam.gserviceaccount.com"
STATE_BUCKET="${PROJECT_ID}-terraform-state"
POOL_ID="github-pool"
PROVIDER_ID="github-provider"

gcloud auth list --filter=status:ACTIVE
gcloud config set project "$PROJECT_ID"
PROJECT_NUMBER="$(gcloud projects describe "$PROJECT_ID" --format='value(projectNumber)')"
```

The project ID is the string used in Terraform and service account emails. The project number is the numeric identifier used in WIF resource paths. Cloud Shell normally uses your signed-in Google account. If the active account is wrong, authenticate again with `gcloud auth login` and select an account with bootstrap permissions.

### Put the source on GitHub

Use your own repository or fork. If you already have it on GitHub, authenticate with the first two commands below, then clone it into Cloud Shell with `gh repo clone "$REPO" "$HOME/gke-deployment"`.

If you want a new GitHub repository, first clone the source template into Cloud Shell with `git clone https://github.com/TEMPLATE_OWNER/TEMPLATE_REPOSITORY.git "$HOME/gke-deployment"`. Substitute the actual template owner and repository. Run `cd "$HOME/gke-deployment"`, then use the commands below to publish that checkout.

```bash
gh auth login --hostname github.com --git-protocol https --web
gh auth setup-git

# Run only when creating a new GitHub repository from your existing checkout.
if git show-ref --verify --quiet refs/heads/master; then
  git switch master
else
  git switch -c master
fi
git status --short
git remote rename origin template
gh repo create "$REPO" --private --source=. --remote=origin --push
gh repo edit "$REPO" --default-branch master
```

If you already cloned a repository, use `cd "$HOME/gke-deployment"`, verify its push destination with `git remote -v`, and use its existing remote. The workflow must be on GitHub's default branch to appear in the manual Actions menu. This template restricts runs to `master`. To use another branch, update both the workflow's branch condition and the WIF branch condition before deploying. In GitHub **Settings → Actions → General**, make sure the actions used in [.github/workflows/terraform.yml](.github/workflows/terraform.yml) are allowed.

Commit Terraform source and `gke-hello-world/.terraform.lock.hcl`. If working with local Terraform variables, use your own GCP project and location values. This repository's [.gitignore](.gitignore) excludes provider binaries, state, local variable files, saved plans, and common credential files. Before pushing, check that no such files were tracked earlier.

```bash
git ls-files | grep -E '(^|/)\.terraform/|\.tfstate($|\.)|\.tfvars(\.json)?$|(^|/)gha-creds-.*\.json$' || true
```

The check should print nothing. A provider binary under `.terraform/` can exceed GitHub's file size limit. If push protection detects a token, revoke it and remove the affected file from the commits being pushed. Adding it to `.gitignore` only affects future untracked files. [GitHub secret removal guide](https://docs.github.com/en/authentication/keeping-your-account-and-data-secure/removing-sensitive-data-from-a-repository)

## 3. Bootstrap Google Cloud

These commands are for a fresh project. For an existing project, inspect resources with `describe` or `get-iam-policy` and reuse matching resources. Run each block in order and resolve errors before continuing.

### Enable APIs and create the deployment service account

```bash
gcloud services enable \
  compute.googleapis.com \
  container.googleapis.com \
  artifactregistry.googleapis.com \
  servicemanagement.googleapis.com \
  servicecontrol.googleapis.com \
  serviceusage.googleapis.com \
  endpoints.googleapis.com \
  storage.googleapis.com \
  iam.googleapis.com \
  iamcredentials.googleapis.com \
  sts.googleapis.com \
  cloudresourcemanager.googleapis.com \
  --project="$PROJECT_ID"

gcloud iam service-accounts create "$DEPLOY_SA_NAME" \
  --project="$PROJECT_ID" --display-name="GitHub Actions Terraform"
```

Grant the roles needed to manage the resources in this demo. Service Management Editor lets the workflow create and deploy the Cloud Endpoints service. Skip service account key creation. [Service Management permissions](https://docs.cloud.google.com/iam/docs/roles-permissions/servicemanagement)

```bash
for ROLE in \
  roles/container.admin \
  roles/compute.networkAdmin \
  roles/compute.securityAdmin \
  roles/compute.loadBalancerAdmin \
  roles/artifactregistry.admin \
  roles/serviceusage.serviceUsageAdmin \
  roles/servicemanagement.editor
do
  gcloud projects add-iam-policy-binding "$PROJECT_ID" \
    --member="serviceAccount:$DEPLOY_SA" --role="$ROLE" \
    --condition=None --format=none || break
done
```

### Create the node identity

The current Terraform reads the existing node account. Creating it and granting its roles in Cloud Shell avoids giving GitHub Actions permission to create service accounts or edit project IAM. This account and the IAM grants stay outside Terraform's lifecycle. [GKE node service accounts](https://docs.cloud.google.com/kubernetes-engine/docs/how-to/service-accounts)

```bash
gcloud iam service-accounts create "${NAME}-nodes" \
  --project="$PROJECT_ID" --display-name="GKE nodes for $NAME"

for ROLE in \
  roles/container.defaultNodeServiceAccount \
  roles/logging.logWriter \
  roles/monitoring.metricWriter \
  roles/monitoring.viewer \
  roles/stackdriver.resourceMetadata.writer \
  roles/artifactregistry.reader
do
  gcloud projects add-iam-policy-binding "$PROJECT_ID" \
    --member="serviceAccount:$NODE_SA" --role="$ROLE" \
    --condition=None --format=none || break
done

gcloud iam service-accounts add-iam-policy-binding "$NODE_SA" \
  --project="$PROJECT_ID" --member="serviceAccount:$DEPLOY_SA" \
  --role="roles/iam.serviceAccountUser" --condition=None
```

The cluster definition creates and removes an initial default node pool before creating the separately managed pool. If GKE reports an `iam.serviceAccounts.actAs` denial for the Compute Engine default service account, grant the runner access to that specific account. If GKE reports missing permissions for the default node identity, grant that identity the default node role. [Service account attachment permissions](https://docs.cloud.google.com/iam/docs/attach-service-accounts)

```bash
DEFAULT_NODE_SA="${PROJECT_NUMBER}-compute@developer.gserviceaccount.com"

# Run only if cluster creation reports actAs denied on this account.
gcloud iam service-accounts add-iam-policy-binding "$DEFAULT_NODE_SA" \
  --project="$PROJECT_ID" --member="serviceAccount:$DEPLOY_SA" \
  --role="roles/iam.serviceAccountUser" --condition=None

# Run only if GKE reports missing node permissions for this account.
gcloud projects add-iam-policy-binding "$PROJECT_ID" \
  --member="serviceAccount:$DEFAULT_NODE_SA" \
  --role="roles/container.defaultNodeServiceAccount" --condition=None
```

### Create a private Terraform state bucket

A Cloud Storage backend stores Terraform state and handles locking. The bucket must exist before `terraform init`. Bucket names are globally unique. If the example name is unavailable, set `STATE_BUCKET` to your own unique name and use it throughout. [Terraform GCS backend](https://developer.hashicorp.com/terraform/language/backend/gcs)

```bash
gcloud storage buckets create "gs://$STATE_BUCKET" \
  --project="$PROJECT_ID" --location="$REGION" \
  --uniform-bucket-level-access --public-access-prevention

gcloud storage buckets update "gs://$STATE_BUCKET" --versioning

gcloud storage buckets add-iam-policy-binding "gs://$STATE_BUCKET" \
  --member="serviceAccount:$DEPLOY_SA" --role="roles/storage.objectAdmin"
```

The backend prefix is `gke-hello-world/state`. Use a separate bucket or prefix for each independent deployment. Keep state and object versions private because they may contain sensitive data.

### Configure GitHub OIDC federation

The pool and provider trust GitHub OIDC tokens from your repository's `master` branch. The repository ID check also protects against reuse of a repository name. Run this after creating the GitHub repository so `gh api` can read its ID. [Google Cloud WIF setup guide](https://docs.cloud.google.com/iam/docs/workload-identity-federation-with-deployment-pipelines)

See [the keyless authentication flow](#how-github-authenticates-to-google-cloud-without-a-key) for how the provider condition and the service account binding are evaluated during a run.

```bash
REPO_ID="$(gh api "repos/$REPO" --jq '.id')"
WIF_CONDITION="assertion.repository == '$REPO' && assertion.repository_id == '$REPO_ID' && assertion.ref == 'refs/heads/$BRANCH'"

gcloud iam workload-identity-pools create "$POOL_ID" \
  --project="$PROJECT_ID" --location=global --display-name="GitHub Actions"

gcloud iam workload-identity-pools providers create-oidc "$PROVIDER_ID" \
  --project="$PROJECT_ID" --location=global --workload-identity-pool="$POOL_ID" \
  --display-name="GitHub OIDC" --issuer-uri="https://token.actions.githubusercontent.com" \
  --attribute-mapping="google.subject=assertion.sub,attribute.repository=assertion.repository,attribute.ref=assertion.ref" \
  --attribute-condition="$WIF_CONDITION"

REPO_PRINCIPAL="principalSet://iam.googleapis.com/projects/${PROJECT_NUMBER}/locations/global/workloadIdentityPools/${POOL_ID}/attribute.repository"

gcloud iam service-accounts add-iam-policy-binding "$DEPLOY_SA" \
  --project="$PROJECT_ID" \
  --member="$REPO_PRINCIPAL/$REPO" \
  --role="roles/iam.workloadIdentityUser" --condition=None

WIF_PROVIDER="$(gcloud iam workload-identity-pools providers describe "$PROVIDER_ID" \
  --project="$PROJECT_ID" --location=global --workload-identity-pool="$POOL_ID" \
  --format='value(name)')"
```

## 4. Set GitHub repository variables

Run these Cloud Shell commands or add the same names and values in **Settings → Secrets and variables → Actions → Variables → New repository variable**. Use single-line values with no trailing spaces or newlines. `WIF_PROVIDER` uses the full provider path starting with `projects/PROJECT_NUMBER/`. `TF_STATE_BUCKET` uses only the bucket name.

```bash
gh variable set GCP_PROJECT_ID --repo "$REPO" --body "$PROJECT_ID"
gh variable set GCP_REGION --repo "$REPO" --body "$REGION"
gh variable set GCP_ZONE --repo "$REPO" --body "$ZONE"
gh variable set GCP_SERVICE_ACCOUNT --repo "$REPO" --body "$DEPLOY_SA"
gh variable set WIF_PROVIDER --repo "$REPO" --body "$WIF_PROVIDER"
gh variable set TF_STATE_BUCKET --repo "$REPO" --body "$STATE_BUCKET"
gh variable list --repo "$REPO"
```

The workflow maps these to Terraform's `gcp_project_id`, `region`, and `zone` inputs and initializes the remote backend using `TF_STATE_BUCKET`. `TF_VAR_gcp_project_id` is the exact Terraform environment variable name. The workflow's `id-token: write` permission allows GitHub to request the OIDC token.

| GitHub variable | Expected value | Used by |
| --- | --- | --- |
| `GCP_PROJECT_ID` | Google Cloud project ID | Both workflows |
| `GCP_REGION` | Region for the network and Artifact Registry | Both workflows |
| `GCP_ZONE` | GKE zone within that region | Both workflows |
| `GCP_SERVICE_ACCOUNT` | GitHub deployment service account email | Both workflows |
| `WIF_PROVIDER` | Full WIF provider resource name, with the numeric project number | Both workflows |
| `TF_STATE_BUCKET` | State bucket name without `gs://` | Terraform workflow |

## 5. Plan, review, and apply

1. In GitHub, open **Actions → Terraform GKE Infrastructure → Run workflow**. Select `master` and `plan`, then open the new run. From Cloud Shell, the equivalent is shown below.
2. Check **Authenticate to Google Cloud**, **Verify GCP authentication**, **Terraform Init**, **Terraform Validate**, and **Terraform Plan**. Review the planned project, region, zone, resources, and estimated impact. A plan can succeed even when the deployment identity lacks permissions that are only checked during creation.
3. When you are ready to incur the costs, choose **Run workflow** again on the same commit and select `apply`. This workflow generates a fresh plan from the current commit and applies that plan in the same run. Keep `master` and repository variables stable between review and apply.
4. Wait for **Terraform Apply** to succeed. A new cluster and node pool can take several minutes. Find `cluster_name`, `lb_ip_address`, `artifact_registry_repo`, and `url` in the apply log. Terraform initially deploys Google's public hello-world sample image.

```bash
gh workflow run terraform.yml --repo "$REPO" --ref "$BRANCH" -f action=plan
gh run list --repo "$REPO" --workflow terraform.yml --limit 5
```

To follow a run in Cloud Shell, replace `RUN_ID` with the number from `gh run list`.

```bash
gh run watch RUN_ID --repo "$REPO" --exit-status
```

After reviewing the plan, dispatch apply separately.

```bash
gh workflow run terraform.yml --repo "$REPO" --ref "$BRANCH" -f action=apply
```

## 6. Verify the deployment

Run these in Cloud Shell. `get-credentials` changes your current Kubernetes context. Use a Google Cloud identity with cluster access. If `kubectl` reports a missing plugin, install the [GKE authentication plugin](https://docs.cloud.google.com/kubernetes-engine/docs/how-to/cluster-access-for-kubectl).

```bash
HOST="${CLUSTER}.endpoints.${PROJECT_ID}.cloud.goog"

gcloud container clusters get-credentials "$CLUSTER" \
  --zone="$ZONE" --project="$PROJECT_ID"

kubectl rollout status deployment/hello-world --namespace=default --timeout=180s
kubectl get pods,svc --namespace=default
gcloud compute network-endpoint-groups list --project="$PROJECT_ID"

gcloud compute ssl-certificates describe "${NAME}-${PROJECT_ID}-ssl-cert" \
  --global --project="$PROJECT_ID" --format='yaml(managed.status,managed.domainStatus)'

curl --fail --show-error "https://$HOST/"
```

Compare the hostname's DNS address with `lb_ip_address` in the workflow output. Certificate provisioning can take up to 60 minutes after DNS and load balancer changes propagate. Once the certificate and its domain are `ACTIVE`, the HTTPS request should return the hello-world response. [Managed certificate troubleshooting](https://docs.cloud.google.com/load-balancing/docs/ssl-certificates/troubleshooting)

### Release the Python app

After the first infrastructure apply succeeds, use **Actions → Hello World Workload → Run workflow** on `master` to publish the included Python app. The CLI equivalent below starts the release. Find the resulting run ID, then wait for both the `test` and `deploy` jobs to succeed. A workflow started before the infrastructure was ready can fail because the registry or Deployment doesn't exist yet. Start a fresh run once both are ready.

```bash
gh workflow run hello-world.yml --repo "$REPO" --ref "$BRANCH"
gh run list --repo "$REPO" --workflow hello-world.yml --limit 5
```

Use the run ID shown in the list in place of `RUN_ID`.

```bash
gh run watch RUN_ID --repo "$REPO" --exit-status
```

The workload workflow targets the default `gke-hello-dev` cluster, `gke-hello-repo` Artifact Registry repository, and `default/hello-world` Deployment. If you change the Terraform naming inputs, update the workflow's `GKE_CLUSTER` and `GAR_REPOSITORY` values to match. The node account pulls the image with Artifact Registry Reader. The demo's app and infrastructure workflows share the WIF deployment service account.

### Make and release your first app change

1. From the repository root, update `master` and start a feature branch. Open [`main.py`](gke-hello-world/app/main.py) and change the `Served by pod:` text to `Running on pod:`. The smoke test checks the greeting, health endpoint, and release version. Update that test in [`hello-world.yml`](.github/workflows/hello-world.yml) if you change one of those expectations.

   ```bash
   git switch master
   git pull --ff-only
   git switch -c update-hello-world
   ```

2. Try the app locally from the repository root. Run the first command in one Cloud Shell terminal and the three `curl` commands in a second terminal. Stop Python with `Ctrl+C` when done. The container and GKE workload use port `8080`.

   ```bash
   APP_VERSION=local PORT=8080 python3 gke-hello-world/app/main.py
   ```

   ```bash
   curl --fail --show-error http://localhost:8080/
   curl --fail --show-error http://localhost:8080/healthz
   curl --fail --show-error http://localhost:8080/version
   ```

3. Commit the change, push the branch, and open a pull request to `master`. In GitHub, check the **Hello World Workload** test in the PR's **Checks** tab. After review, merge the PR. The push to `master` starts the release automatically. A push that only changes documentation skips the app workflow.

   ```bash
   git add gke-hello-world/app/main.py
   git commit -m "Update the hello-world response"
   git push -u origin update-hello-world
   gh pr create --repo "$REPO" --base master --head update-hello-world --fill
   ```

### Check what is running

Wait for the rollout to finish and check the public endpoints. The commit SHA reported by `/version` should match the SHA shown in the successful workflow run. Before the first Python release, Google's seed image has its own response and routes.

```bash
HOST="${CLUSTER}.endpoints.${PROJECT_ID}.cloud.goog"
curl --fail --show-error "https://$HOST/"
curl --fail --show-error "https://$HOST/healthz"
curl --fail --show-error "https://$HOST/version"
```

With `kubectl` configured as shown above, inspect the image on the Deployment. Compare the digest with **Deployed image** in the workflow log.

```bash
kubectl -n default rollout status deployment/hello-world --timeout=180s
kubectl -n default get deployment hello-world \
  -o 'jsonpath={.spec.template.spec.containers[?(@.name=="hello-world")].image}{"\n"}'
```

### How the pipelines work and how to create one

**CI** checks a proposed change. Here, the `test` job starts the Python server and checks its HTTP responses on a GitHub-hosted runner. A pull request can run this job without Google Cloud credentials. **CD** publishes and deploys a tested version. On `master`, the `deploy` job waits for `test`, builds the image with the commit SHA as `APP_VERSION`, authenticates with WIF, and pushes to Artifact Registry. It then sets `default/hello-world` to the published image digest and waits for the Pods to be ready. A digest identifies the exact image contents even if tags are moved. If the rollout fails, the workflow attempts to restore the previous image and marks the run failed.

The infrastructure workflow runs on demand. It authenticates to Google Cloud, initializes the shared state, validates Terraform, and runs the selected operation. The `ignore_changes` rule in [`k8s.tf`](gke-hello-world/k8s.tf) preserves the running image on subsequent Terraform updates. If Terraform recreates the Deployment, it uses the seed image again until the app pipeline runs. Both deployment paths use the same concurrency group to prevent simultaneous updates. GitHub can replace a pending run with a newer one, so check **Actions** for the run that actually deployed. [GitHub concurrency behavior](https://docs.github.com/en/actions/how-tos/write-workflows/choose-when-workflows-run/control-workflow-concurrency)

To create a workflow, make a `.yml` file under `.github/workflows/` in your Git checkout or use **Actions → New workflow → Set up a workflow yourself** in GitHub. Use a new branch to review changes. A workflow needs a trigger (`on`), a runner (`runs-on`), and one or more jobs with `steps`. Each step can use an existing action with `uses` or execute a shell command with `run`. The example below adds a manual, read-only check you can use to learn the structure. This repository already contains the complete infrastructure and workload workflows. [GitHub workflow syntax](https://docs.github.com/en/actions/reference/workflows-and-actions/workflow-syntax)

```yaml
name: Check app syntax
on: workflow_dispatch

permissions:
  contents: read

jobs:
  check:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4
      - run: python3 -m py_compile gke-hello-world/app/main.py
```

Save the example as `.github/workflows/check-app.yml` if you want to try it. Commit it, merge it into the default branch, and select **Actions → Check app syntax → Run workflow**. For a real release, use the existing two-job pattern. Keep testing separate from publishing, grant `id-token: write` to the deploy job, restrict the release branch in both GitHub and WIF, and check the rollout. The existing workflows and WIF rules use `master`.

Keep a single repository while the same team reviews both the infrastructure and this one app. A separate app repository can make sense if another team needs its own access controls or release schedule. In that setup, give the app repository its own WIF trust and deployment identity, scope registry writes to the app repository in Artifact Registry, and grant the identity access to update only the intended Kubernetes Deployment. Terraform state access stays with the infrastructure identity. If you separate staging and production, give each environment its own target, state, and release approvals.

## 7. Recover from a failed run

After a failed apply, run **plan** again with the same backend and repository variables. Terraform records resources it successfully creates before an error, so the new plan can show a smaller set of changes. Review it before another apply.

### A workload release did not start or failed

| Symptom | What to check |
| --- | --- |
| **Run workflow** is missing | Enable Actions and check that the YAML file, including `workflow_dispatch`, is committed on the default branch. |
| No app release after a push | Check the branch and path filters. A feature branch push needs an open pull request for CI. A release needs a matching change on `master` or a manual run. |
| Smoke test fails after changing a response | The `/version` assertion in `hello-world.yml` expects `Version: <commit SHA>`. If you change the response format in `main.py`, update the assertion in the same pull request. The deploy job is skipped when the test fails. |
| Artifact Registry push fails | Check the project, region, repository name, and the deployment identity's Artifact Registry access. Run infrastructure apply first if the repository is missing. |
| GKE credentials, connection, or `kubectl` fails | Check the cluster name and zone, the runner's network access to the GKE control plane, and the deployment identity's Kubernetes permissions. |
| Rollout times out or Pods show `ImagePullBackOff` | Inspect the Pod events for image pull permissions, confirm the digest exists in Artifact Registry, and check readiness and application logs. The runner publishes the image, while the node service account pulls it. |
| Rollout succeeds but the public endpoint fails | Compare DNS with the Terraform output, check the managed certificate, and check the load balancer backend health. The Kubernetes rollout does not verify public TLS or load balancer routing. |

In **Actions**, open the failed run and look for the first red step. Use these Cloud Shell commands with the Kubernetes context for your demo cluster to inspect a release.

```bash
kubectl -n default get pods -l app=hello-world
kubectl -n default describe pods -l app=hello-world
kubectl -n default logs -l app=hello-world --all-containers=true --tail=50
kubectl -n default rollout history deployment/hello-world
gcloud compute backend-services get-health "${NAME}-lb-backend" \
  --global --project="$PROJECT_ID"
```

After fixing a bad release, open a pull request with the fix or revert the app change and let the merge run the pipeline again. Re-run the original workflow only when you want to retry the original commit, such as after fixing temporary credentials or infrastructure access.

### WIF rejects the GitHub token

Check both the provider condition and the service account binding. A repository rename can leave the old repository name in both places. The GitHub Actions branch must also match the configured ref.

```bash
gcloud iam workload-identity-pools providers describe "$PROVIDER_ID" \
  --project="$PROJECT_ID" --location=global --workload-identity-pool="$POOL_ID" \
  --format='yaml(state,attributeCondition,attributeMapping)'

gcloud iam service-accounts get-iam-policy "$DEPLOY_SA" \
  --project="$PROJECT_ID" --flatten='bindings[].members' \
  --filter='bindings.role=roles/iam.workloadIdentityUser' \
  --format='table(bindings.role,bindings.members)'
```

After setting `REPO` and `BRANCH` to the correct values, update the binding and the provider. Once a new plan authenticates, remove the obsolete grant if it exists.

```bash
OLD_REPO="YOUR_PREVIOUS_GITHUB_OWNER/YOUR_PREVIOUS_GITHUB_REPOSITORY"
REPO_ID="$(gh api "repos/$REPO" --jq '.id')"
REPO_PRINCIPAL="principalSet://iam.googleapis.com/projects/${PROJECT_NUMBER}/locations/global/workloadIdentityPools/${POOL_ID}/attribute.repository"
WIF_CONDITION="assertion.repository == '$REPO' && assertion.repository_id == '$REPO_ID' && assertion.ref == 'refs/heads/$BRANCH'"

gcloud iam service-accounts add-iam-policy-binding "$DEPLOY_SA" \
  --project="$PROJECT_ID" --member="$REPO_PRINCIPAL/$REPO" \
  --role="roles/iam.workloadIdentityUser" --condition=None

gcloud iam workload-identity-pools providers update-oidc "$PROVIDER_ID" \
  --project="$PROJECT_ID" --location=global --workload-identity-pool="$POOL_ID" \
  --attribute-condition="$WIF_CONDITION"

# After GitHub authentication succeeds with the new repository.
gcloud iam service-accounts remove-iam-policy-binding "$DEPLOY_SA" \
  --project="$PROJECT_ID" --member="$REPO_PRINCIPAL/$OLD_REPO" \
  --role="roles/iam.workloadIdentityUser" --condition=None
```

### GCS init or node identity fails

For a GCS `403`, check that the workflow points to the intended bucket and the deployment service account has `roles/storage.objectAdmin` there. Refresh the GitHub variable if copying it introduced whitespace.

If node service account creation is denied, check that your checkout contains the current `data "google_service_account" "nodes"` configuration in [gke.tf](gke-hello-world/gke.tf). Then make sure the account exists and the deployment identity has the account-level `roles/iam.serviceAccountUser` grant from the bootstrap step.

If a NEG lookup fails, check that the Kubernetes Service and its NEG exist. The configuration waits 90 seconds for the GKE controller. If the controller is still reconciling the Service or the Pods, check `kubectl describe service hello-world` and `kubectl get pods` before running a fresh plan.

### Cloud Endpoints returns a 403 or a deleted-service error

For a permission error, use Policy Troubleshooter. Enable its API only if needed, then check the permission for the GitHub deployment account. `NOT_GRANTED` means you should check the Service Management Editor grant in the bootstrap section. [Policy Troubleshooter](https://docs.cloud.google.com/sdk/gcloud/reference/policy-troubleshoot/iam)

```bash
gcloud services enable policytroubleshooter.googleapis.com --project="$PROJECT_ID"

gcloud policy-troubleshoot iam \
  "//cloudresourcemanager.googleapis.com/projects/$PROJECT_ID" \
  --principal-email="$DEPLOY_SA" \
  --permission="servicemanagement.services.create" \
  --format='value(access)'
```

If you destroyed a previous deployment that used the same name, Google can retain the deleted service for 30 days. If apply says it has been deleted and must be restored, run this in Cloud Shell with your project administrator account. Terraform can then deploy the current configuration to the restored service on the next apply. [Cloud Endpoints restoration](https://docs.cloud.google.com/sdk/gcloud/reference/endpoints/services/undelete)

```bash
HOST="${CLUSTER}.endpoints.${PROJECT_ID}.cloud.goog"
gcloud endpoints services undelete "$HOST" --project="$PROJECT_ID"
```

## 8. Tear down the demo

Keep the state bucket, WIF configuration, project APIs, and repository variables available until Terraform finishes. Confirm the workflow is pointing at the demo project and its original state bucket. Selecting `destroy` generates and applies a destruction plan in the same run, so select it only when you intend to remove the deployed stack.

```bash
gh workflow run terraform.yml --repo "$REPO" --ref "$BRANCH" -f action=destroy
```

Open the workflow run and wait for **Terraform Destroy** to succeed. Confirm the summary shows zero added or changed and reports the expected number of destroyed resources. The GKE cluster, workload, registry and its images, VPC, NAT, load balancer, and static IP belong to this Terraform stack. The Cloud Endpoints service may be retained in a deleted state for 30 days. [Cloud Endpoints service lifecycle](https://docs.cloud.google.com/service-infrastructure/docs/manage-services)

### Remove the Cloud Shell bootstrap

Complete this section only after the destroy succeeds and you no longer need the state history or the GitHub deployment identity. Run it with your Cloud Shell administrator account. These commands operate on Google Cloud resources. Repository files, GitHub variables, and workflow history stay available on GitHub.

Set the exact values used at bootstrap. If you chose a custom bucket name, substitute that name. Review the bucket contents and the pool's providers before deleting either. The bucket and pool must be dedicated to this demo. For a shared bucket or pool, remove only the demo's objects under `gke-hello-world/state/` or the demo's provider and bindings.

```bash
PROJECT_ID="YOUR_GCP_PROJECT_ID"
STATE_BUCKET="${PROJECT_ID}-terraform-state"
POOL_ID="github-pool"
PROVIDER_ID="github-provider"
DEPLOY_SA="github-actions-terraform@${PROJECT_ID}.iam.gserviceaccount.com"
NODE_SA="gke-hello-nodes@${PROJECT_ID}.iam.gserviceaccount.com"

gcloud projects describe "$PROJECT_ID" --format='value(projectId,projectNumber)'
gcloud storage buckets describe "gs://$STATE_BUCKET" --project="$PROJECT_ID"
gcloud storage ls --all-versions --recursive "gs://$STATE_BUCKET/"
gcloud iam workload-identity-pools providers list \
  --project="$PROJECT_ID" --location=global --workload-identity-pool="$POOL_ID"
```

**Delete the state bucket.** This removes the current state, the older object versions, and the bucket. If you want newly deleted state to be permanently removed and have confirmed you need no recovery copy, clear the bucket's soft-delete policy first with `gcloud storage buckets update "gs://$STATE_BUCKET" --clear-soft-delete --project="$PROJECT_ID"`. Allow the policy update to propagate before deleting. Existing soft-deleted objects remain until their previous retention period ends. [Storage deletion command](https://docs.cloud.google.com/sdk/gcloud/reference/storage/rm) · [Soft-delete behavior](https://docs.cloud.google.com/storage/docs/disable-soft-delete)

```bash
gcloud storage rm --recursive "gs://$STATE_BUCKET/" --project="$PROJECT_ID"
```

**Retire federation.** Delete the demo provider and then the dedicated pool. If you intend to redeploy using the same names soon, Google Cloud supports restoring deleted pools and providers during their retention window. [Manage WIF pools and providers](https://docs.cloud.google.com/iam/docs/manage-workload-identity-pools-providers)

```bash
gcloud iam workload-identity-pools providers delete "$PROVIDER_ID" \
  --project="$PROJECT_ID" --location=global --workload-identity-pool="$POOL_ID"

gcloud iam workload-identity-pools delete "$POOL_ID" \
  --project="$PROJECT_ID" --location=global
```

**Remove IAM grants and delete the two dedicated service accounts.** Check `jq --version` first. The script uses `jq` to find unconditional project-level grants for these two exact identities, including a project-level Service Account User grant if you added it during setup. It leaves other identities' grants in place. If you separately granted the runner `roles/iam.serviceAccountUser` on the Compute Engine default account, remove that binding using the optional command first. Leave the default account itself in place. [Manage access to service accounts](https://docs.cloud.google.com/iam/docs/manage-access-service-accounts)

```bash
# Run only if you added the scoped grant on the default account during setup.
PROJECT_NUMBER="$(gcloud projects describe "$PROJECT_ID" --format='value(projectNumber)')"
DEFAULT_NODE_SA="${PROJECT_NUMBER}-compute@developer.gserviceaccount.com"
gcloud iam service-accounts remove-iam-policy-binding "$DEFAULT_NODE_SA" \
  --project="$PROJECT_ID" --member="serviceAccount:$DEPLOY_SA" \
  --role="roles/iam.serviceAccountUser" --condition=None
```

```bash
(
  set -e
  policy="$(gcloud projects get-iam-policy "$PROJECT_ID" --format=json)"
  for account in "$DEPLOY_SA" "$NODE_SA"; do
    roles="$(jq -r --arg member "serviceAccount:$account" \
      '.bindings[] | select(.condition == null and (.members | index($member))) | .role' \
      <<< "$policy")"
    while IFS= read -r role; do
      if [[ -n "$role" ]]; then
        gcloud projects remove-iam-policy-binding "$PROJECT_ID" \
          --member="serviceAccount:$account" --role="$role" \
          --condition=None --format=none
      fi
    done <<< "$roles"
  done

  gcloud iam service-accounts delete "$DEPLOY_SA" --project="$PROJECT_ID"
  gcloud iam service-accounts delete "$NODE_SA" --project="$PROJECT_ID"
)
```

Deleting the dedicated accounts also removes the account-level access with them. For a bootstrap account you are keeping, inspect its IAM policy and remove only this demo's impersonation and attachment grants. If you added `roles/container.defaultNodeServiceAccount` to the Compute Engine default account solely for this demo, remove it only after checking whether other GKE node pools use that account.

**Review enabled APIs.** Terraform leaves the APIs enabled with `disable_on_destroy = false`. API enablement is project-wide and can be shared with other workloads. Leave shared APIs enabled. If you enabled an API solely for this demo, you can disable it individually after checking for other usage. Disabling an API does not delete its stored resources. [Service Usage guidance](https://docs.cloud.google.com/service-usage/docs/enable-disable)

```bash
gcloud services list --enabled --project="$PROJECT_ID"
# Example only if Policy Troubleshooter was enabled solely for this demo.
gcloud services disable policytroubleshooter.googleapis.com --project="$PROJECT_ID"
```

### Verify cleanup and check billing

After the destroy and bootstrap cleanup, look for the demo's bucket, accounts, and pool in these lists. If the bucket is no longer listed, Cloud Storage may still retain previously soft-deleted data until its retention period ends. Google Cloud Billing **Reports** can show the project's charges by service, including usage before deletion. [Cloud Storage pricing](https://cloud.google.com/storage/pricing)

```bash
gcloud storage buckets list --project="$PROJECT_ID" --filter="name=$STATE_BUCKET"
gcloud iam service-accounts list --project="$PROJECT_ID" \
  --filter="email=$DEPLOY_SA OR email=$NODE_SA"
gcloud iam workload-identity-pools list \
  --project="$PROJECT_ID" --location=global --filter="name~'/$POOL_ID$'"
```

### Optional: shut down an entire disposable project

Use this option only for a project created exclusively for the demo after checking every resource in it. It affects all workloads, data, and identities in that project. For a shared project, use the targeted cleanup above. Google Cloud recommends unlinking billing before shutdown and provides a limited project recovery window. [Delete and restore projects](https://docs.cloud.google.com/resource-manager/docs/delete-restore-projects)

```bash
DEMO_PROJECT_ID="YOUR_DEDICATED_DEMO_PROJECT_ID"
gcloud projects describe "$DEMO_PROJECT_ID"
gcloud billing projects unlink "$DEMO_PROJECT_ID"
gcloud projects delete "$DEMO_PROJECT_ID"
```
