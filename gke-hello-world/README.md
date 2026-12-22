# gke-hello-world

Deploys a hello-world app on GKE behind an HTTPS load balancer with a Cloud Endpoints DNS name.

```
Client -> static IP :443 -> HTTPS proxy -> URL map -> backend service -> zonal NEG -> GKE pods
```

Creates: APIs, VPC/subnet/NAT, zonal private VPC-native GKE cluster + node pool, node service account,
Artifact Registry repo, Deployment + Service (with NEG annotation), and the load balancer via `../gke-lb`.

## Deploy

```bash
cp terraform.tfvars.example terraform.tfvars   # edit values
terraform init
terraform apply
```

By default the public Google `hello-app` image is used, so no image build is needed.

## Use your own image (optional)

`app/` is a small Python hello-world. After the first apply creates the registry:

```bash
REPO=$(terraform output -raw artifact_registry_repo)
gcloud auth configure-docker us-central1-docker.pkg.dev
docker build -t $REPO/hello-world:v1 app/
docker push $REPO/hello-world:v1
terraform apply -var app_image=$REPO/hello-world:v1
```

## Verify

```bash
$(terraform output -raw get_credentials_command)
kubectl get pods,svc
gcloud compute network-endpoint-groups list
curl https://<url output>      # managed cert can take 10-60 min to become ACTIVE
```

## Notes
- First apply waits 90s (`time_sleep`) for GKE to create the NEG before the LB looks it up. If the lookup still
  fails, re-run `terraform apply`.
- Zonal cluster = one NEG. For a regional cluster, set `neg_zones` to every zone that has pods.
- State is local; add a GCS backend for team use.
