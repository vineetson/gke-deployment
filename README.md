# Deploy GKE with Terraform and GitHub Actions

This walkthrough starts with a Google Cloud project and a copy of this repository. It deploys a zonal GKE cluster, a private node pool, a VPC with Cloud NAT, Artifact Registry, a sample Kubernetes workload, and a public HTTPS load balancer. Cloud Endpoints provides the DNS name. GitHub Actions uses Workload Identity Federation (WIF) to obtain short-lived Google Cloud credentials, and Terraform stores its state in a private Cloud Storage bucket.

```text
Browser → HTTPS load balancer → zonal network endpoint group (NEG) → GKE Pods
```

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
gh repo create "$REPO" --private --source=. --remote=deployment --push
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

### Deploy a new version of the Python workload

After the first infrastructure apply, use **Actions → Hello World Workload → Run workflow** on `master`. Changes to `gke-hello-world/app/` on `master` also trigger a release. Pull requests run app smoke tests without Google Cloud access.

The [workload workflow](.github/workflows/hello-world.yml) builds the image, uses the existing WIF configuration to push it to Artifact Registry, and updates `default/hello-world` by image digest. It waits for Kubernetes to finish the rollout and restores the previous image if the rollout fails. Terraform uses `app_image` to seed new Deployments and ignores changes to the running container image. Infrastructure and workload jobs share a concurrency group.

The workflow targets the default `gke-hello-dev` cluster and `gke-hello-repo` Artifact Registry repository. If you change the Terraform naming inputs, update `GKE_CLUSTER` and `GAR_REPOSITORY` in the workload workflow to match. The demo shares the existing deployment service account with infrastructure CI.

```bash
gh workflow run hello-world.yml --repo "$REPO" --ref "$BRANCH"
gh run list --repo "$REPO" --workflow hello-world.yml --limit 5

curl --fail --show-error "https://$HOST/"
curl --fail --show-error "https://$HOST/version"
```

The `/version` response is the Git commit SHA that built the deployed image. The `/healthz` route returns `ok`.

## 7. Recover from a failed run

After a failed apply, run **plan** again with the same backend and repository variables. Terraform records resources it successfully creates before an error, so the new plan can show a smaller set of changes. Review it before another apply.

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

The bootstrap resources, including the state bucket, WIF pool and provider, IAM grants, and service accounts, are managed separately. The application Terraform leaves enabled APIs running. After verifying teardown, review these bootstrap resources and retained state versions before deciding what to remove.
