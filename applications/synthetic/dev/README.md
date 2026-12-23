# Synthetic Fargate job on the dev foundation

This [Terraform root](main.tf) registers one standalone Linux task definition. A trusted operator launches the reviewed revision with ECS `RunTask`. Applying Terraform starts no task and creates no ECS service or schedule.

**Status** — Terraform validation and local image checks have passed. Publication to ECR, live deployment, PostgreSQL access, encrypted log delivery and independent removal still need qualification. Provision the restricted login and application secret separately.

| Owner | Resources |
| --- | --- |
| [Dev bootstrap](../../../bootstrap/dev/state/README.md) | Existing state bucket and state encryption key |
| [Dev foundation](../../../environments/dev/main.tf) | ECS cluster, private subnets, job security group and rules, ECR repository, RDS, shared keys and logging settings |
| [Application](main.tf) | Execution role, inline execution policy, application task role, encrypted log group and task definition |
| Application and database operators | Published image, restricted PostgreSQL login, grants, credential secret and individual task executions |

## Local validation

Run from the repository root with Terraform `1.17.1`. These commands use the [locked AWS provider](.terraform.lock.hcl) and skip backend initialization. Provider installation may require network access.

```bash
app=applications/synthetic/dev
terraform -chdir="$app" fmt -check -diff
terraform -chdir="$app" init -backend=false -lockfile=readonly
terraform -chdir="$app" validate
```

## Build and inspect the image locally

The [job](../image/run.sh) uses the PostgreSQL 16 client to run one read-only query. It requires `PGSSLMODE=verify-full` and a readable CA bundle. It returns success only when [`pg_stat_ssl`](https://www.postgresql.org/docs/16/monitoring-stats.html#MONITORING-PG-STAT-SSL-VIEW) reports TLS for its own backend and the query returns exactly `1`. It needs no application tables or write privileges. The connection and SQL statement timeouts are each ten seconds.

Use Docker with Linux containers and ShellCheck. The [Dockerfile](../image/Dockerfile) downloads the [Amazon RDS CA bundle](https://docs.aws.amazon.com/AmazonRDS/latest/UserGuide/UsingWithRDS.SSL.html) during the build. The final image includes the bundle at `/etc/ssl/certs/rds-global-bundle.pem` so the private job can start without public internet access. The [build context](../image/.dockerignore) includes only the Dockerfile and script. No AWS account credentials or database secrets are needed for this step.

```bash
image_dir=applications/synthetic/image
sh -n "$image_dir/run.sh"
shellcheck "$image_dir/run.sh"
docker build --pull --platform linux/amd64 --tag synthetic-db:local "$image_dir"
docker image inspect synthetic-db:local \
  --format 'Architecture={{.Architecture}} User={{.Config.User}} Entrypoint={{json .Config.Entrypoint}}'

docker run --rm --network none --read-only --entrypoint /bin/sh \
  synthetic-db:local -ec '
    id
    psql --version
    test -r /etc/ssl/certs/rds-global-bundle.pem
    test -x /usr/local/bin/synthetic-job
    sh -n /usr/local/bin/synthetic-job
  '
```

Expect `amd64`, user `65534:65534`, entry point `/usr/local/bin/synthetic-job` and a PostgreSQL 16 client. The inspection overrides the entry point and makes no database connection. Refresh the certificate layer with a fresh build when the RDS trust bundle changes.

## Prepare the dev foundation

**The remaining sections cover live operations.** Obtain separate authorization for deployment, publication, launch and removal. Use Bash, AWS CLI v2 and `jq`. Run the command blocks in order in a dedicated shell from the repository root. Stop on errors. Keep credentials, plans and state out of source control and logs.

Merge these top-level entries into the [dev workload inventory](../../../environments/dev/container-workloads.auto.tfvars.json). Preserve existing repositories and the entire `ecs_services` map. The example adds a job named `synthetic-db` without releasing the existing `test` service.

```json
{
  "repositories": {
    "synthetic": {}
  },
  "ecs_job_networks": {
    "synthetic-db": {
      "database_access": true
    }
  },
  "ecs_job_handoff": {
    "job_name": "synthetic-db",
    "repository_key": "synthetic"
  }
}
```

The [selector](../../../environments/dev/variables.tf) must match both a job network and a logical repository key. The foundation prefixes the ECR name. Keep job names distinct from service names because both use the same IAM role naming convention. Renaming a job changes its Terraform addresses, role names, log group and task family.

For PostgreSQL 16, set the GitHub Environment variable `RDS_ENGINE_VERSION` to `16` in `dev-plan`, or use `rds_engine_version = "16"` for a local foundation deployment. The [database default](../../../modules/database/README.md#postgresql-version-selection) is `17.10`. Keep the [override](../../../docs/quickstart.md#postgresql-version-override) consistent through teardown. The image's client version does not select the RDS engine version.

Use the [foundation deployment process](../../../docs/quickstart.md#deployment-order-summary). Review the plan for the intended engine version, repository, job group, private endpoint and S3 access, and RDS rules on the actual listener port. Keep the foundation inputs in place for the application's lifetime.

### Pass only the selected foundation references

Use the independently verified dev account ID for `DEV_ACCOUNT_ID`. In the initialized foundation root, the authorized foundation operator reads the [named output](../../../environments/dev/outputs.tf) after the approved apply. A missing output indicates that the selected handoff is unavailable. A null `database` means the selected job lacks database access. Resolve either condition in the foundation before proceeding.

```bash
set -euo pipefail
export AWS_PAGER=""
export TF_WORKSPACE=default
app=applications/synthetic/dev
: "${DEV_ACCOUNT_ID:?Set the approved dev account ID}"

foundation=$(terraform -chdir=environments/dev output -json ecs_job_foundation)
jq -e --arg account "$DEV_ACCOUNT_ID" '
  .environment == "dev" and .account_id == $account and
  .database != null and (.network.compute_private_subnet_ids | length) > 0
' <<<"$foundation"
export TF_VAR_foundation="$foundation"
region=$(jq -er '.primary_region' <<<"$foundation")
```

Check the selected job, repository, cluster and network against the approved deployment. If the operators differ, transfer only this JSON object through a trusted channel. The application operator uses it as `foundation` and exports `TF_VAR_foundation` as above. The application needs no access to the foundation state snapshot. Refresh the handoff after foundation changes and review the application plan again.

### Provision the restricted database credential

- Have a database administrator provision a dedicated PostgreSQL login with only the permissions required for the intended operation. Never use the RDS master credential. Store a JSON object with string fields `username` and `password` in Secrets Manager in the foundation account and Region, encrypted with `database.secrets_manager_cmk_arn`. A suitable secret name is `<name_prefix>/applications/synthetic/database`.
- Set `TF_VAR_database_secret_arn` to the full secret ARN including its generated suffix, without JSON selectors. Verify the secret's key and the login's actual grants separately. Namespace validation alone cannot establish either property.

The execution policy grants access to the selected secret and its declared key. ECS resolves `:username::` and `:password::` into `PGUSER` and `PGPASSWORD` at startup. The [task definition](main.tf) supplies `PGHOST`, `PGPORT`, `PGDATABASE`, `PGSSLMODE` and `PGSSLROOTCERT`. Keep the RDS hostname for certificate verification. The application role has no attached policies. Never copy credentials into Terraform or log connection strings or the container environment.

### Publish the reviewed image to ECR

Use a clean checkout of the reviewed commit, an authorized dev image publisher and the Amazon ECR Docker credential helper (`docker-credential-ecr-login`). The existing [publication script](../../../scripts/deployment/deploy-application.sh) builds from source again, pushes an immutable `sha-<commit>` tag and resolves the digest from ECR. Its `--service` argument labels the publication metadata. This job does not require a service entry, the service release workflow or an edit to any service digest.

The example uses the `synthetic` repository key above. Check the selected repository before publishing. Use the verified handoff and account from the previous steps.

```bash
prefix=$(jq -er '.name_prefix' <<<"$foundation")
job_name=$(jq -er '.job_name' <<<"$foundation")
repository=$(jq -er '.repository.repository_url' <<<"$foundation")
[[ "$prefix" == *-dev && "${repository##*/}" == "$prefix-synthetic" ]] || exit 1
publication=$(mktemp -d)

scripts/deployment/deploy-application.sh publish \
  --environment dev --service "$job_name" --repository-name synthetic \
  --cloud-name "${prefix%-dev}" --region "$region" \
  --expected-account-id "$DEV_ACCOUNT_ID" \
  --build-context applications/synthetic/image --platform linux/amd64 \
  --metadata-file "$publication/image.json"

TF_VAR_image_digest=$(jq -er --arg uri "$repository" '
  select(.repository_uri == $uri and .platform == "linux/amd64") |
  .image_digest | select(test("^sha256:[0-9a-f]{64}$"))
' "$publication/image.json")
export TF_VAR_image_digest
printf 'Review image %s@%s\n' "$repository" "$TF_VAR_image_digest"
```

Review the recorded source commit and ECR digest. Keep a tag on the chosen digest. If the commit tag already exists, verify the original publication before reusing it. The application root consumes only the digest and uses the image's own entry point with 256 CPU units and 512 MiB of memory. Switch to the authorized application deployment identity before initializing the backend.

## Initialize the application backend

Use the default Terraform workspace and the existing dev bucket in `us-east-1`. Obtain `TF_STATE_BUCKET_CMK_ARN` from the verified dev bootstrap [`tf_state_bucket_cmk_arn` output](../../../bootstrap/dev/state/outputs.tf). Supply both the bucket and the state CMK ARN to the [partial backend](backend.tf). Terraform treats `kms_key_id` as optional, so a successful initialization alone cannot confirm the intended key.

```bash
: "${TF_STATE_BUCKET_CMK_ARN:?Set the dev state CMK ARN}"
: "${TF_VAR_image_digest:?Set the published image digest}"
: "${TF_VAR_database_secret_arn:?Set the full application secret ARN}"
export TF_VAR_image_digest TF_VAR_database_secret_arn
account=$(aws sts get-caller-identity --region "$region" --query Account --output text)
[[ "$account" == "$DEV_ACCOUNT_ID" ]] || exit 1
bucket=tf-secure-baseline-dev-state
terraform -chdir="$app" init -input=false -lockfile=readonly \
  -backend-config="bucket=$bucket" \
  -backend-config="kms_key_id=$TF_STATE_BUCKET_CMK_ARN"
```

The [S3 backend](https://developer.hashicorp.com/terraform/language/backend/s3) uses `applications/synthetic/dev.tfstate` and its `.tflock` sibling. The foundation uses `baseline/dev.tfstate`. Stop if Terraform proposes a state migration. Separate keys let the two roots change independently. Existing broad bucket permissions can still allow access to both states.

The backend identity needs bucket listing for the relevant prefix, read/write access to the state, read/write/delete access to its lock and `kms:Encrypt`, `kms:Decrypt` and `kms:GenerateDataKey` on the state CMK. The provider account restriction applies separately from backend initialization.

## Deploy the application

The trusted deployer needs authority to manage the five application resources, pass the two roles to ECS and associate the logging key with the log group. Review the [logging key permissions](../../../modules/ecs_workload_iam/README.md#encrypted-cloudwatch-logs). Keep saved plans in a private directory. Terraform treats a [saved plan passed to apply](https://developer.hashicorp.com/terraform/cli/commands/apply) as approval to execute it.

```bash
plans=$(mktemp -d)
terraform -chdir="$app" plan -input=false -out="$plans/deploy.tfplan"
terraform -chdir="$app" show "$plans/deploy.tfplan"
```

For an empty application state, expect five additions and no changes or deletions. Confirm the image digest, role and secret scopes, log group key and retention. Check that the GuardDuty agent pull grant follows the optional repository ARN in the handoff. Stop if the plan includes foundation resources. After approval, apply that exact plan and verify the state object's encryption.

```bash
terraform -chdir="$app" apply "$plans/deploy.tfplan"
aws s3api head-object --region us-east-1 --bucket "$bucket" \
  --key applications/synthetic/dev.tfstate --output json |
  jq -e --arg key "$TF_STATE_BUCKET_CMK_ARN" '
    .ServerSideEncryption == "aws:kms" and .SSEKMSKeyId == $key
  '
```

## Review and launch one task

The launch operator needs `ecs:RunTask` scoped to the approved revision and cluster, `iam:PassRole` for the two task roles, `ecs:DescribeTasks` and access to inspect the job logs. [RunTask](https://docs.aws.amazon.com/AmazonECS/latest/APIReference/API_RunTask.html) accepts overrides. Trust the operator to submit the reviewed request unchanged. The launch output alone cannot prevent changes to commands, environment, roles or networking.

```bash
job=$(terraform -chdir="$app" output -json ecs_job_launch)
jq . <<<"$job"
```

Review the [launch output](outputs.tf) against the approved deployment. Confirm the cluster, exact revision ARN, one Fargate task, private subnets, dedicated security group and `assignPublicIp = DISABLED`. Linux Fargate `1.4.0` supports [JSON-key injection](https://docs.aws.amazon.com/AmazonECS/latest/developerguide/secrets-envvar-secrets-manager.html). Set `APPROVED_TASK_DEFINITION_ARN` from the reviewed revision and `RUN_TOKEN` to a fresh UUID for this execution. Retain the token and task ARN.

```bash
region=$(jq -er '.primary_region' <<<"$job")
request=$(jq -ec '.run_task' <<<"$job")
cluster=$(jq -er '.cluster' <<<"$request")
revision=$(jq -er '.taskDefinition' <<<"$request")
account=$(aws sts get-caller-identity --region "$region" --query Account --output text)
[[ "$account" == "$DEV_ACCOUNT_ID" && "$account" == "$(jq -er '.account_id' <<<"$job")" ]] || exit 1
[[ "$revision" == "${APPROVED_TASK_DEFINITION_ARN:?Set the reviewed revision ARN}" ]] || exit 1

run=$(aws ecs run-task --region "$region" --cli-input-json "$request" \
  --client-token "${RUN_TOKEN:?Set a unique token for this execution}" --output json)
jq '{failures, tasks: [.tasks[].taskArn]}' <<<"$run"
task=$(jq -er 'select(.failures == [] and (.tasks | length) == 1)
               | .tasks[0].taskArn' <<<"$run")
```

A successful API response can contain placement failures. Stop unless ECS returned exactly one task ARN and no failures. If the response is lost, investigate the original request before launching again. An [idempotent retry](https://docs.aws.amazon.com/AmazonECS/latest/developerguide/ECS_Idempotency.html) uses the same token, cluster and parameters within the token's lifetime.

### Check completion and logs

```bash
aws ecs wait tasks-stopped --region "$region" --cluster "$cluster" --tasks "$task"
result=$(aws ecs describe-tasks --region "$region" --cluster "$cluster" \
  --tasks "$task" --output json)
jq '{failures, tasks: [.tasks[] | {stopCode, stoppedReason,
     containers: [.containers[] | {name, exitCode, reason}]}]}' <<<"$result"
jq -e --arg task "$task" --arg revision "$revision" --argjson job "$job" '
  .failures == [] and (.tasks | length) == 1 and
  (.tasks[0] |
    .taskArn == $task and .taskDefinitionArn == $revision and
    .lastStatus == "STOPPED" and .stopCode == "EssentialContainerExited" and
    ([.containers[] | select(.name == $job.container_name) | .exitCode] == [0]))
' <<<"$result"
```

The [waiter](https://docs.aws.amazon.com/cli/latest/reference/ecs/wait/tasks-stopped.html) only checks for `STOPPED`. A timeout leaves the task's outcome unknown. Inspect the recorded ARN with `describe-tasks` before deciding what to do. Review the stop reason and the named primary container's exit code even if a GuardDuty agent appears first in the response.

```bash
group=$(jq -er '.log_group_name' <<<"$job")
container=$(jq -er '.container_name' <<<"$job")
aws logs describe-log-groups --region "$region" --log-group-name-prefix "$group" \
  --output json | jq -e --arg group "$group" --argjson f "$foundation" '
    [.logGroups[] | select(.logGroupName == $group)] |
    length == 1 and .[0].kmsKeyId == $f.logging.kms_key_arn and
    .[0].retentionInDays == $f.logging.retention_days
  '
aws logs get-log-events --region "$region" --log-group-name "$group" \
  --log-stream-name "ecs/$container/${task##*/}" --start-from-head \
  --query 'events[].message' --output json
```

Look for this exact line in the primary container's stream for the recorded task ID.

```text
synthetic: PostgreSQL query succeeded over verified TLS
```

Require both this message and exit code `0`. A connection or query failure produces a generic error to keep client diagnostics out of logs. Check the task's stop reason first, then review the secret references, network rules and CA bundle without printing credentials. The query confirms TLS for the session. Verify the server major version and restricted login grants separately. Preserve the approved revision, task ARN, stop reason, exit code and non-secret confirmation before removal.

## Remove only the application

Confirm there are no active executions. Deregistering a task definition does not stop an existing task. Retain the original inputs and use the same application backend. Removing the log group deletes its logs.

```bash
terraform -chdir="$app" plan -destroy -input=false -out="$plans/remove.tfplan"
terraform -chdir="$app" show "$plans/remove.tfplan"
```

Expect only the five application resources. Stop if any other resources appear. After separate removal approval, apply the reviewed plan.

```bash
terraform -chdir="$app" apply "$plans/remove.tfplan"
terraform -chdir="$app" state list
```

Expect an empty application resource list. Have the foundation operator confirm the original cluster, repository, network, keys and database remain available. The image, login and application secret have separate owners and cleanup decisions. Dispose of saved plans securely and close the dedicated shell. Leave the foundation state, its job network and the bootstrap backend intact.
