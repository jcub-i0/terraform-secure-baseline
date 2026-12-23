# Synthetic Fargate job on the dev foundation

Run this job when you want to check private PostgreSQL connectivity from Fargate. The container connects with a restricted login, verifies the RDS certificate and hostname, runs a read-only query against its own session and exits.

The [application root](main.tf) registers a task definition. Applying it starts no task and creates no service or schedule. Once the [foundation](#prepare-the-dev-foundation) and [application](#deploy-the-application) are in place, a trusted operator can [launch a task](#review-and-launch-one-task) on demand. [Removing the application](#remove-only-the-application) leaves the shared infrastructure running.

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

**The remaining sections cover live operations.** Obtain authorization for deployment, publication, launch and removal. Use Bash, AWS CLI v2 and `jq` from the repository root. The examples reuse shell variables across steps. Use a dedicated shell, select the appropriate AWS identity for each role and stop on errors. Keep credentials, plans and state out of source control and logs.

The [dev workload inventory](../../../environments/dev/container-workloads.auto.tfvars.json) already contains the following entries. If you maintain a customized inventory, merge these entries while preserving the other repositories, job networks and the entire `ecs_services` map. The sample `test` service can stay unreleased.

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

Check the selected job, repository, cluster and network against the approved deployment. If the operators differ, transfer only this JSON object through a trusted channel. The application operator sets `foundation` to the received JSON in place of the `terraform output` command and runs the same checks and exports. The application needs no access to the foundation state snapshot. Refresh the handoff after foundation changes and review the application plan again.

### Provision the restricted database credential

Have the database administrator connect privately to `database.database_name` using `psql`, the RDS CA bundle and `sslmode=verify-full`. If using [Session Manager remote host port forwarding](https://docs.aws.amazon.com/systems-manager/latest/userguide/session-manager-working-with-sessions-start.html), forward to `database.address` and `database.port`. Set `PGHOST` to the RDS hostname for certificate verification, `PGHOSTADDR=127.0.0.1` and `PGPORT` to the local forwarded port for this session only.

For a new login, confirm the target database with `\conninfo`, then run the following in [`psql`](https://www.postgresql.org/docs/16/app-psql.html). Enter the password at the hidden prompts. If the login already exists, review its permissions with the database owner before reusing it.

```sql
CREATE ROLE synthetic_db LOGIN NOINHERIT;
GRANT CONNECT ON DATABASE :"DBNAME" TO synthetic_db;
\password synthetic_db
```

The query needs no application table grants, write privileges or monitoring role. Review effective grants, including those inherited through `PUBLIC`. Never give the job the RDS master credential.

In the foundation account and Region, store the login as a Secrets Manager JSON object with string fields `username` and `password`. Use the name `<name_prefix>/applications/synthetic/database` and choose the exact key in `database.secrets_manager_cmk_arn`. Keep the value out of shell arguments, Terraform inputs and logs.

The secret owner can check the configured key and [current version](https://docs.aws.amazon.com/cli/latest/reference/secretsmanager/list-secret-version-ids.html) using metadata alone. The job's execution role can decrypt the secret only with the Secrets Manager key supplied in the handoff.

```bash
secret_name="$(jq -er '.name_prefix' <<<"$foundation")/applications/synthetic/database"
expected_key=$(jq -er '.database.secrets_manager_cmk_arn' <<<"$foundation")
metadata=$(aws secretsmanager describe-secret --region "$region" \
  --secret-id "$secret_name" --output json)
key_id=$(jq -er 'select(.DeletedDate == null) | .KmsKeyId' <<<"$metadata")
key_arn=$(aws kms describe-key --region "$region" --key-id "$key_id" \
  --query 'KeyMetadata.Arn' --output text)
[[ "$key_arn" == "$expected_key" ]] || exit 1
TF_VAR_database_secret_arn=$(jq -er '.ARN' <<<"$metadata")
aws secretsmanager list-secret-version-ids --region "$region" \
  --secret-id "$TF_VAR_database_secret_arn" --output json |
  jq -e --arg key "$expected_key" '
    [.Versions[] | select(.VersionStages | index("AWSCURRENT"))] |
    length == 1 and (.[0].KmsKeyIds | index($key) != null)
  '
export TF_VAR_database_secret_arn
```

If the configured key differs or the expected key is missing from `AWSCURRENT`, have the secret owner correct the [encryption key](https://docs.aws.amazon.com/secretsmanager/latest/userguide/manage_update-encryption-key.html) and verify the current version again. A version can list both old and new keys after a key change. Pass only the full secret ARN, including its generated suffix, to the deployer as `TF_VAR_database_secret_arn`. Omit JSON selectors.

The execution policy grants access to the selected secret and its declared key. ECS resolves `:username::` and `:password::` into `PGUSER` and `PGPASSWORD` at startup. The [task definition](main.tf) supplies `PGHOST`, `PGPORT`, `PGDATABASE`, `PGSSLMODE` and `PGSSLROOTCERT`. Keep the RDS hostname for certificate verification. The application role has no attached policies. Never copy credentials into Terraform or log connection strings or the container environment.

### Publish the reviewed image to ECR

Use a clean checkout of the reviewed source, an authorized dev image publisher and the Amazon ECR Docker credential helper (`docker-credential-ecr-login`). The [publication script](../../../scripts/deployment/deploy-application.sh) builds from source, pushes an immutable tag and resolves the digest from ECR. Its `--service` argument labels the publication metadata. Leave the service release workflow and service digests unchanged.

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

Review the repository and digest. Keep a tag on the chosen digest. If the tag already exists, verify the original publication before reusing it. The application root consumes only the digest and uses the image's own entry point with 256 CPU units and 512 MiB of memory. Switch to the authorized application deployment identity before initializing the backend.

## Initialize the application backend

Use the default Terraform workspace and the existing dev state bucket in `us-east-1`. Ask the bootstrap operator for the [dev state outputs](../../../bootstrap/dev/state/outputs.tf). Set `TF_STATE_BUCKET_NAME` from `tf_state_bucket_name` and `TF_STATE_BUCKET_CMK_ARN` from `tf_state_bucket_cmk_arn`. Supply both to the [partial backend](backend.tf). Terraform treats `kms_key_id` as optional, so a successful initialization alone cannot confirm the intended key.

```bash
: "${TF_STATE_BUCKET_CMK_ARN:?Set the dev state CMK ARN}"
: "${TF_VAR_image_digest:?Set the published image digest}"
: "${TF_VAR_database_secret_arn:?Set the full application secret ARN}"
export TF_VAR_image_digest TF_VAR_database_secret_arn
account=$(aws sts get-caller-identity --region "$region" --query Account --output text)
[[ "$account" == "$DEV_ACCOUNT_ID" ]] || exit 1
bucket=${TF_STATE_BUCKET_NAME:?Set the dev state bucket name}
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

The launch operator needs `ecs:RunTask` scoped to the approved revision and cluster, `iam:PassRole` for the two task roles, `ecs:DescribeTasks` and access to inspect the job logs. [RunTask](https://docs.aws.amazon.com/AmazonECS/latest/APIReference/API_RunTask.html) accepts overrides. Trust the operator to submit the reviewed request unchanged. The deployer can pass the following output to the operator through a trusted channel without granting state access.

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
if ! aws ecs wait tasks-stopped --region "$region" --cluster "$cluster" --tasks "$task"; then
  printf 'Waiter did not confirm completion. Inspect task %s before retrying.\n' "$task" >&2
fi
result=$(aws ecs describe-tasks --region "$region" --cluster "$cluster" \
  --tasks "$task" --output json)
jq '{failures, tasks: [.tasks[] | {lastStatus, stopCode, stoppedReason,
     containers: [.containers[] | {name, imageDigest, exitCode, reason}]}]}' <<<"$result"
jq -e --arg task "$task" --arg revision "$revision" --argjson job "$job" '
  .failures == [] and (.tasks | length) == 1 and
  (.tasks[0] |
    .taskArn == $task and .taskDefinitionArn == $revision and
    .lastStatus == "STOPPED" and .stopCode == "EssentialContainerExited" and
    ([.containers[] | select(.name == $job.container_name) | .exitCode] == [0]))
' <<<"$result"
```

The [waiter](https://docs.aws.amazon.com/cli/latest/reference/ecs/wait/tasks-stopped.html) checks only for `STOPPED`. If the task is still running, check the same task again before launching another. For this one-shot job, `EssentialContainerExited` is the expected stop code. Find the container named by `ecs_job_launch.container_name` and check its image digest and exit code. A GuardDuty agent may appear first and has its own exit code.

Use the task ID to read just this execution's log stream. Compare the log group's encryption key and retention with the foundation settings.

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

Require both this message and exit code `0` from the application container.

- **Task failed to start.** Review the stop reason, image availability, execution role, secret version and KMS key. Check connectivity to the private endpoints and S3.
- **Connection or query failed.** The job suppresses client diagnostics to protect credentials. Check the login, database name, RDS listener port, job security group rules and CA bundle. Keep `verify-full` enabled.
- **Log stream missing.** Confirm the task reached container startup, check the log group and task ID, then review the execution role's log permissions and the logging key policy.

## Remove only the application

Pause new launches and let active executions finish. Deregistering a task definition does not stop an existing task. An operator with `ecs:ListTasks` can check across all revisions of the job family. Expect an empty list. Confirm any recently launched or stopping tasks have reached `STOPPED` with `describe-tasks`.

```bash
cluster=$(jq -er '.cluster.arn' <<<"$foundation")
family=$(jq -er '.name_prefix + "-job-" + .job_name' <<<"$foundation")
aws ecs list-tasks --region "$region" --cluster "$cluster" --family "$family" \
  --desired-status RUNNING --query taskArns --output json
```

**Removing the job deletes its CloudWatch log group and streams.** Save any logs you need first. Use the same application backend, workspace and inputs as deployment. If you started a new shell, restore the inputs and create a fresh private plans directory with `plans=$(mktemp -d)`.

```bash
terraform -chdir="$app" plan -destroy -input=false -out="$plans/remove.tfplan"
terraform -chdir="$app" show "$plans/remove.tfplan"
```

Expect the task definition, log group, two roles and inline execution policy to be removed. Stop if any other resources appear. After separate removal approval, apply the reviewed plan.

```bash
terraform -chdir="$app" apply "$plans/remove.tfplan"
terraform -chdir="$app" state list
```

Expect an empty application resource list. The foundation still owns the cluster, repository, job network, keys and database. These resources can continue to incur charges. Leave the bootstrap backend intact. Dispose of saved plans securely and close the dedicated shell.

If you plan to redeploy the job, keep the image, login and secret available. Have the foundation operator refresh `ecs_job_foundation` before planning the next deployment.

## Retire the dev foundation separately

If you are retiring the job permanently, have the image, login and secret owners review other consumers before removing the image, revoking the login or scheduling secret deletion. Application Terraform manages none of these.

Before approving a [dev foundation destroy](../../../docs/quickstart.md#development-and-minimal-profiles), move any secret you need to retain to a key that will remain available and verify access. For a disposable secret, schedule deletion with a recovery window and confirm `DeletedDate` using `describe-secret`. A [KMS key pending deletion](https://docs.aws.amazon.com/kms/latest/developerguide/deleting-keys.html) cannot decrypt the secret, even during the secret's recovery window. Preserve required database data and images before approving the foundation plan.
