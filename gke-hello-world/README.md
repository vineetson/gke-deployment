# Terraform root module

This directory is the working directory for the GitHub Actions Terraform workflow. The [deployment walkthrough](../README.md) covers Cloud Shell prerequisites, GitHub setup, remote state, Workload Identity Federation, deployment, and teardown.

The sibling [`gke-lb` module](../gke-lb/) attaches the workload's zonal network endpoint group to the HTTPS load balancer. [`app/`](app/) contains the optional Python sample.

To check formatting and configuration locally, run these commands from the repository root with Terraform installed. The initialization here skips the remote backend.

```bash
terraform -chdir=gke-hello-world fmt -check -recursive
terraform -chdir=gke-lb fmt -check -recursive
terraform -chdir=gke-hello-world init -backend=false -lockfile=readonly
terraform -chdir=gke-hello-world validate
```
