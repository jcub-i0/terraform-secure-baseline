# Run the synthetic Fargate jobs in dev

Use one digest-pinned image to check the PostgreSQL client or verify private database connectivity. You can register either job or both. The [application root](main.tf) creates no service or schedule and starts no tasks.

| Job | What runs | Database access | Expected log from the named container |
| --- | --- | --- | --- |
| `synthetic-version` | `psql --version` using a primary entry-point override | None. No database secret or secret-key grant. | PostgreSQL 16 client version, such as `psql (PostgreSQL) 16.x` |
| `synthetic-db` | The image's default `/usr/local/bin/synthetic-job` | Private RDS connection using a restricted login and verified TLS | `synthetic: PostgreSQL query succeeded over verified TLS` |

**Deployment selects the jobs Terraform keeps. Launch selects one execution.** To run one job from a two-job deployment, [select its launch request](#review-and-launch-one-task). Dropping a key from the deployment inputs can destroy that job's roles, task definition and logs.

1. [Prepare the foundation](#prepare-the-dev-foundation) and [select the handoff](#pass-only-the-selected-foundation-references). If deploying `synthetic-db`, [prepare its credential](#provision-the-restricted-database-credential).
2. [Publish one image](#publish-the-reviewed-image-to-ecr), [initialize the backend](#initialize-the-application-backend) and [review the application plan](#deploy-the-application).
3. [Launch one task](#review-and-launch-one-task), [check its result](#check-completion-and-logs) and [wait for active runs before removal](#remove-only-the-application).

| Owner | Resources |
| --- | --- |
| [Dev bootstrap](../../../bootstrap/dev/state/README.md) | Existing state bucket and state encryption key |
| [Dev foundation](../../../environments/dev/main.tf) | ECS cluster, private subnets, dedicated job security groups and rules, ECR repository, RDS, shared keys and logging settings |
| [Application](main.tf) | Per job, an execution role, inline execution policy, application task role, encrypted log group and task definition |
| Application and database operators | Published image, individual executions and, for the database job, the restricted login, grants and credential secret |

## Local validation

Run from the repository root with Terraform `1.17.1`. These commands use the [locked AWS provider](.terraform.lock.hcl) and skip backend initialization. Provider installation may require network access.

```bash
app=applications/synthetic/dev
terraform -chdir="$app" fmt -check -diff
terraform -chdir="$app" init -backend=false -lockfile=readonly
terraform -chdir="$app" validate
```

## Build and inspect the image locally

The [database job](../image/run.sh) uses the PostgreSQL 16 client to run one read-only query. It requires `PGSSLMODE=verify-full` and a readable CA bundle. It returns success only when [`pg_stat_ssl`](https://www.postgresql.org/docs/16/monitoring-stats.html#MONITORING-PG-STAT-SSL-VIEW) reports TLS for its own backend and the query returns exactly `1`. It needs no application tables or write privileges. The connection and SQL statement timeouts are each ten seconds.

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

Expect `amd64`, user `65534:65534`, entry point `/usr/local/bin/synthetic-job` and a PostgreSQL 16 client. To reproduce the version job's exact executable and argument locally, use the same image with networking disabled.

```bash
docker run --rm --network none --read-only --entrypoint psql synthetic-db:local --version
```

Expect a client version and exit code zero. This checks the client only. Refresh the certificate layer with a fresh build when the RDS trust bundle changes.

## Prepare the dev foundation

**The remaining sections cover live operations.** Obtain authorization for deployment, publication, launch and removal. Use Bash, AWS CLI v2 and `jq` from the repository root. The examples reuse shell variables across steps. Use a dedicated shell, select the appropriate AWS identity for each role and stop on errors. Keep credentials, plans and state out of source control and logs.

The [dev workload inventory](../../../environments/dev/container-workloads.auto.tfvars.json) already declares both networks and one shared repository. In a customized inventory, preserve the other repositories, job networks, handoffs and the entire `ecs_services` map. The sample `test` service can stay unreleased.

```json
{
  "repositories": {
    "synthetic": {}
  },
  "ecs_job_networks": {
    "synthetic-db": {
      "database_access": true
    },
    "synthetic-version": {}
  },
  "ecs_job_handoffs": {
    "synthetic-db": "synthetic",
    "synthetic-version": "synthetic"
  },
  "ecs_job_handoff": {
    "job_name": "synthetic-db",
    "repository_key": "synthetic"
  }
}
```

The [baseline](../../../baseline/locals.tf) maps job names to logical repository keys. The optional singular selector preserves the original database handoff. The two foundation selectors can coexist when they agree on the repository for any shared job. A selected job needs an existing network and repository. Keep job names distinct from service names because the IAM naming convention is shared. Renaming a job changes its Terraform addresses, role names, log group and task family.

For PostgreSQL 16, set the GitHub Environment variable `RDS_ENGINE_VERSION` to `16` in `dev-plan`, or use `rds_engine_version = "16"` for a local foundation deployment. The [database default](../../../modules/database/README.md#postgresql-version-selection) is `17.10`. Keep the [override](../../../docs/quickstart.md#postgresql-version-override) consistent through teardown. The image's client version does not select the RDS engine version.

Before the next live workload deployment, review [post-destroy workload key grants](https://github.com/jcub-i0/terraform-secure-baseline/issues/978). Follow the [foundation deployment process](../../../docs/quickstart.md#deployment-order-summary). Confirm separate security groups with private endpoint and S3 access. Of the two jobs, only `synthetic-db` should have egress to the RDS listener and matching ingress on the database security group. The empty `synthetic-version` network object defaults to `database_access = false`. Keep these foundation resources available while the jobs depend on them.

### Pass only the selected foundation references

Choose the desired deployment before reading the [foundation outputs](../../../environments/dev/outputs.tf). The shipped inventory supports all four choices below. For a first run without database credentials, choose `synthetic-version`.

| `selection` | Application input | Database secret ARN | Expected resources from empty application state |
| --- | --- | --- | --- |
| `both` | `TF_VAR_foundations` with both keys | Required | 10 |
| `synthetic-db` | `TF_VAR_foundations` with only `synthetic-db` | Required | 5 |
| `synthetic-version` | `TF_VAR_foundations` with only `synthetic-version` | Omit | 5 |
| `legacy` | `TF_VAR_foundation` from `ecs_job_foundation` | Required | 5 |

Set `DEV_ACCOUNT_ID` independently. The authorized foundation operator runs the following from the repository root after the approved foundation apply, using the initialized dev backend. Choose one value for `selection`. The filter stops if a requested key is absent and excludes unrelated jobs.

```bash
set -euo pipefail
export AWS_PAGER=""
export TF_WORKSPACE=default
app=applications/synthetic/dev
: "${DEV_ACCOUNT_ID:?Set the approved dev account ID}"
selection=both

case "$selection" in
  both|synthetic-db|synthetic-version)
    foundations=$(terraform -chdir=environments/dev output -json ecs_job_foundations |
      jq -ec --arg choice "$selection" '
        (if $choice == "both" then ["synthetic-db","synthetic-version"]
         else [$choice] end) as $wanted |
        with_entries(select(.key as $name | $wanted | index($name) != null)) |
        select(keys == $wanted)')
    ;;
  legacy)
    foundations=$(terraform -chdir=environments/dev output -json ecs_job_foundation |
      jq -ec 'select(.job_name == "synthetic-db") | {"synthetic-db": .}')
    ;;
  *) exit 1 ;;
esac
```

If operators differ, transfer only the selected `foundations` JSON and the choice through a trusted channel. The application operator sets the same shell options, workspace, `app`, independently verified `DEV_ACCOUNT_ID` and `selection`, then uses the received JSON. The application needs no foundation state access. Refresh the handoff after a foundation change.

Check the names, account, cluster, subnets, security groups, repository and keys against the approved deployment. Both jobs must share the Region, prefix, cluster ARN, ordered private subnets, repository, logging settings and optional GuardDuty agent repository. Each needs its own security group.

The [application inputs](variables.tf) accept either a single database `foundation` or a nonempty `foundations` map. Set exactly one. Remove conflicting values from variable files and command-line arguments too.

```bash
jq -e --arg account "$DEV_ACCOUNT_ID" --arg choice "$selection" '
  (if $choice == "both" then ["synthetic-db","synthetic-version"]
   elif $choice == "legacy" then ["synthetic-db"] else [$choice] end) as $wanted |
  keys == $wanted and
  all(to_entries[];
    .key == .value.job_name and .value.account_id == $account and
    .value.environment == "dev" and
    (.value.network.compute_private_subnet_ids | length) > 0 and
    (.value.network.security_group_id | length) > 0 and
    ((.key == "synthetic-db" and .value.database != null) or
     (.key == "synthetic-version" and .value.database == null))) and
  ([.[].network.security_group_id] | unique | length) == length
' <<<"$foundations"

unset TF_VAR_foundation TF_VAR_foundations
if [[ "$selection" == legacy ]]; then
  TF_VAR_foundation=$(jq -ec '.["synthetic-db"]' <<<"$foundations")
  export TF_VAR_foundation
else
  export TF_VAR_foundations="$foundations"
fi
db=$(jq -c '.["synthetic-db"]' <<<"$foundations")
if [[ "$db" == null ]]; then unset TF_VAR_database_secret_arn; fi
shared=$(jq -ec '[.[] | {primary_region, name_prefix, repository, logging,
  cluster_arn: .cluster.arn, subnets: .network.compute_private_subnet_ids,
  guardduty_agent_ecr_repository_arn}] | unique | select(length == 1) | .[0]' <<<"$foundations")
region=$(jq -er '.primary_region' <<<"$shared")
prefix=$(jq -er '.name_prefix' <<<"$shared")
```

A missing output, unexpected key or disagreement between shared values calls for a fresh handoff. Stop before publishing or planning. **For version-only deployment, skip the credential section and [publish the image](#publish-the-reviewed-image-to-ecr).**

### Provision the restricted database credential

**Only for deployments that include the database job.** Use the `database` fields from the selected `synthetic-db` entry (`$db` below). If the secret owner works separately, pass just that entry and have them derive `region` and `prefix` from its `primary_region` and `name_prefix`.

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
secret_name="$prefix/applications/synthetic/database"
expected_key=$(jq -er '.database.secrets_manager_cmk_arn' <<<"$db")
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

Publish once for both jobs. If you already have an approved digest in the same repository, verify it there and export it as `TF_VAR_image_digest` instead of publishing again. The following example uses the `synthetic` repository key.

```bash
repository=$(jq -er '.repository.repository_url' <<<"$shared")
[[ "$prefix" == *-dev && "${repository##*/}" == "$prefix-synthetic" ]] || exit 1
publication=$(mktemp -d)

scripts/deployment/deploy-application.sh publish \
  --environment dev --service synthetic --repository-name synthetic \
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

Review the repository and digest. Keep a tag on the chosen digest. If a tag already exists, verify the original publication before reusing it. Both jobs use `repository_url@sha256:…`, 256 CPU units and 512 MiB of memory. Switch to the authorized application deployment identity before initializing the backend.

## Initialize the application backend

Use the default workspace and the existing dev state bucket in `us-east-1`, even if the jobs run in another Region. Set `TF_STATE_BUCKET_NAME` and `TF_VAR_tf_state_bucket_cmk_arn` from the verified [dev state outputs](../../../bootstrap/dev/state/outputs.tf) `tf_state_bucket_name` and `tf_state_bucket_cmk_arn`. Pass the full key ARN explicitly to the [partial backend](backend.tf). The GitHub Environment variable for the same key is `TF_STATE_BUCKET_CMK_ARN`.

```bash
state_cmk=${TF_VAR_tf_state_bucket_cmk_arn:?Set the dev state CMK ARN}
: "${TF_VAR_image_digest:?Set the published image digest}"
export TF_VAR_image_digest
if [[ "$db" != null ]]; then
  : "${TF_VAR_database_secret_arn:?Set the full application secret ARN}"
  export TF_VAR_database_secret_arn
else
  unset TF_VAR_database_secret_arn
fi
account=$(aws sts get-caller-identity --region "$region" --query Account --output text)
[[ "$account" == "$DEV_ACCOUNT_ID" ]] || exit 1
bucket=${TF_STATE_BUCKET_NAME:?Set the dev state bucket name}
terraform -chdir="$app" init -input=false -lockfile=readonly \
  -backend-config="bucket=$bucket" \
  -backend-config="kms_key_id=$state_cmk"
```

The [S3 backend](https://developer.hashicorp.com/terraform/language/backend/s3) uses `applications/synthetic/dev.tfstate` and its `.tflock` sibling for **all selections**. The foundation uses `baseline/dev.tfstate`. If only the key setting changed in an existing checkout, [verify the backend and reconfigure it](../../../docs/terraform-state-encryption.md) with `-reconfigure`. Stop if Terraform proposes a state migration. Separate keys let the two roots change independently. Existing broad bucket permissions can still allow access to both states.

The backend identity needs bucket listing for the relevant prefix, read/write access to the state, read/write/delete access to its lock and `kms:Encrypt`, `kms:Decrypt` and `kms:GenerateDataKey` on the state CMK. The provider account restriction applies separately from backend initialization.

## Deploy the application

The trusted deployer needs authority to manage five resources per job, pass each pair of roles to ECS and associate the logging key with each log group. Review the [logging key permissions](../../../modules/ecs_workload_iam/README.md#encrypted-cloudwatch-logs). Keep saved plans in a private directory. Terraform treats a [saved plan passed to apply](https://developer.hashicorp.com/terraform/cli/commands/apply) as approval to execute it.

```bash
plans=$(mktemp -d)
terraform -chdir="$app" plan -input=false -out="$plans/deploy.tfplan"
terraform -chdir="$app" show "$plans/deploy.tfplan"
```

From empty state expect five additions per job, with no changes or deletions. To expand the original database deployment, switch from `foundation` to `foundations` with both keys. Keep the existing `synthetic-db` references, digest and secret ARN unchanged. Expect five additions for `synthetic-version` and the same resource addresses for `synthetic-db`. Investigate any unexpected replacement, deletion or foundation change before proceeding.

- Check the shared image digest, separate role pairs, per-job log groups, logging key and retention. Verify each execution policy scopes log delivery to its own group and any GuardDuty agent pull grant to the supplied repository.
- For `synthetic-version`, expect `entryPoint = ["psql"]` and `command = ["--version"]`. Check that it has no database environment, injected credentials, secret read permission or database secret key grant. Logging still needs its own KMS access.
- For `synthetic-db`, expect both overrides to be omitted. Check the TLS settings, two secret selectors and execution-role access to only the intended credential and its key. Neither application task role needs attached policies.

After approval, apply that exact plan and verify the state object's encryption.

```bash
terraform -chdir="$app" apply "$plans/deploy.tfplan"
aws s3api head-object --region us-east-1 --bucket "$bucket" \
  --key applications/synthetic/dev.tfstate --output json |
  jq -e --arg key "$state_cmk" '
    .ServerSideEncryption == "aws:kms" and .SSEKMSKeyId == $key
  '
```

## Review and launch one task

Read the [application outputs](outputs.tf) after the approved apply. Set `JOB_NAME` to one deployed key, `synthetic-version` or `synthetic-db`. Keep the deployment inputs unchanged. Use the matching entry from the handoff you deployed.

```bash
JOB_NAME=synthetic-version
launches=$(terraform -chdir="$app" output -json ecs_job_launches)
job=$(jq -ec --arg name "$JOB_NAME" '.[$name] | select(.container_name == $name)' <<<"$launches")
foundation=$(jq -ec --arg name "$JOB_NAME" '.[$name] | select(.job_name == $name)' <<<"$foundations")
jq . <<<"$job"
```

`ecs_job_launches` contains every registered job, including a job deployed with the singular input. The compatibility output `ecs_job_launch` refers only to the database job. It is null and can be absent from Terraform output for a version-only deployment. If a key is missing, stop and check the deployed selection.

Pass only the selected `job` and matching `foundation` JSON to the launch operator through a trusted channel. The operator needs no state access. Use a trusted identity with `ecs:RunTask` scoped to the approved revision and cluster, `iam:PassRole` for that job's execution and task roles to `ecs-tasks.amazonaws.com`, `ecs:DescribeTasks` and log inspection permissions. [RunTask](https://docs.aws.amazon.com/AmazonECS/latest/APIReference/API_RunTask.html) permits overrides. Submit the reviewed `run_task` object unchanged.

Review the account, Region, cluster, exact task definition revision, private subnets and job security group. Linux Fargate `1.4.0` supports [JSON-key injection](https://docs.aws.amazon.com/AmazonECS/latest/developerguide/secrets-envvar-secrets-manager.html). Set `DEV_ACCOUNT_ID` and `APPROVED_TASK_DEFINITION_ARN` from the approved deployment. Set `RUN_TOKEN` to a fresh UUID for each new execution and retain it with the task ARN.

```bash
set -euo pipefail
jq -e --argjson f "$foundation" '
  .account_id == $f.account_id and .primary_region == $f.primary_region and
  .container_name == $f.job_name and
  .log_group_name == ("/aws/ecs/" + $f.name_prefix + "/jobs/" + $f.job_name) and
  (.run_task |
    .cluster == $f.cluster.arn and .launchType == "FARGATE" and
    .platformVersion == "1.4.0" and .count == 1 and .overrides == null and
    (.networkConfiguration.awsvpcConfiguration |
      .subnets == $f.network.compute_private_subnet_ids and
      .securityGroups == [$f.network.security_group_id] and .assignPublicIp == "DISABLED"))
' <<<"$job"
region=$(jq -er '.primary_region' <<<"$job")
request=$(jq -ec '.run_task' <<<"$job")
cluster=$(jq -er '.cluster' <<<"$request")
revision=$(jq -er '.taskDefinition' <<<"$request")
account=$(aws sts get-caller-identity --region "$region" --query Account --output text)
[[ "$account" == "$DEV_ACCOUNT_ID" && "$account" == "$(jq -er '.account_id' <<<"$job")" ]] || exit 1
[[ "$revision" == "${APPROVED_TASK_DEFINITION_ARN:?Set the reviewed revision ARN}" ]] || exit 1
```

After launch approval, submit the selected request once.

```bash
run=$(aws ecs run-task --region "$region" --cli-input-json "$request" \
  --client-token "${RUN_TOKEN:?Set a unique token for this execution}" --output json)
jq '{failures, tasks: [.tasks[]?.taskArn]}' <<<"$run"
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

The [waiter](https://docs.aws.amazon.com/cli/latest/reference/ecs/wait/tasks-stopped.html) checks only for `STOPPED`. If the task is still running, check the same task again. For either job, expect `EssentialContainerExited` and exit code `0` from the container named by `job.container_name`. A GuardDuty agent may appear first. Record the application container's `imageDigest` and verify it against the reviewed image. If the pinned digest identifies an image index, check its `linux/amd64` manifest digest.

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

Require exit code `0` **and** the expected message in that task's stream. Record the job name, revision, task ARN, container result and log evidence separately for each run.

| Job | Required evidence | What it proves |
| --- | --- | --- |
| `synthetic-version` | A `psql (PostgreSQL) 16.` version line | The image started the client through the override. It made no database check. |
| `synthetic-db` | `synthetic: PostgreSQL query succeeded over verified TLS` | The default entry point connected to the selected database and completed the read-only check over verified TLS. |

To check the other deployed job, [repeat the launch review](#review-and-launch-one-task) with its `JOB_NAME`, approved revision and a new token. No new publication or Terraform apply is needed.

If a run fails, identify where it stopped before retrying.

- **Invocation or placement failed.** Inspect the CLI error or `failures` array. Check the approved revision, cluster, launch permissions and capacity. Resolve any uncertain request outcome before submitting another.
- **Task failed to start.** For `TaskFailedToStart`, review the stop reason, image availability, execution role, log configuration, private endpoints and S3. Check secret access, the current version and its key only for `synthetic-db`.
- **Application exited unsuccessfully.** For `synthetic-version`, check the executable, arguments and image. For `synthetic-db`, check the login, database name, listener port, security group rules and CA bundle. The script suppresses client diagnostics to protect credentials. Keep `verify-full` enabled.
- **Log stream missing.** Confirm container startup, group, container name and task ID. Check log delivery permissions and the logging key policy. A stopped task alone does not establish success.

## Remove only the application

Pause new launches and save required logs before removing either job. **Removal deletes that job's log group and streams.** Deregistering a revision does not stop running tasks.

Use the original application backend, default workspace and deployed inputs. If resuming in a new shell, restore the [selected handoff](#pass-only-the-selected-foundation-references), digest, applicable secret ARN and [backend settings](#initialize-the-application-backend). Read the current launch map **before** changing any inputs. An operator with `ecs:ListTasks` can check every deployed family across revisions. The example checks both families when both jobs are registered.

```bash
set -euo pipefail
launches=$(terraform -chdir="$app" output -json ecs_job_launches)
jq -e 'length > 0' <<<"$launches"
names=$(jq -r 'keys[]' <<<"$launches")
while IFS= read -r name; do
  job=$(jq -ec --arg name "$name" '.[$name]' <<<"$launches")
  region=$(jq -er '.primary_region' <<<"$job")
  cluster=$(jq -er '.run_task.cluster' <<<"$job")
  revision=$(jq -er '.run_task.taskDefinition' <<<"$job")
  family=${revision##*/}
  family=${family%:*}
  account=$(aws sts get-caller-identity --region "$region" --query Account --output text)
  [[ "$account" == "$DEV_ACCOUNT_ID" && "$account" == "$(jq -er '.account_id' <<<"$job")" ]] || exit 1
  printf 'Checking %s on %s\n' "$family" "$cluster"
  aws ecs list-tasks --region "$region" --cluster "$cluster" --family "$family" \
    --desired-status RUNNING --output json | jq -e '.taskArns == []'
done <<<"$names"
```

If the plural output is missing on a pre-upgrade deployment, verify the original `ecs_job_launch` and check its family before removal. Never interpret a missing output as an empty cluster. [ListTasks](https://docs.aws.amazon.com/cli/latest/reference/ecs/list-tasks.html) filters on desired status. Confirm that recently submitted and stopping tasks have actually reached `STOPPED` with `describe-tasks`. Wait for outstanding runs and repeat the check before proceeding.

### Retire one of two jobs

[Select only the job to keep](#pass-only-the-selected-foundation-references) in `TF_VAR_foundations`. Preserve the image digest and retain `TF_VAR_database_secret_arn` only if keeping `synthetic-db`. Follow the [normal application plan and approval process](#deploy-the-application). Expect five deletions for the retired key and no changes to the retained resources. After applying, confirm `ecs_job_launches` has only the retained key. Keep the shared image and foundation available.

### Retire all deployed jobs

Keep the original inputs for the complete deployment. Create a fresh private plans directory with `plans=$(mktemp -d)` if needed.

```bash
terraform -chdir="$app" plan -destroy -input=false -out="$plans/remove.tfplan"
terraform -chdir="$app" show "$plans/remove.tfplan"
```

Expect five deletions per deployed job (ten for both). Check the task definitions, log groups, role pairs and inline execution policies. Stop if any other resources appear. After separate removal approval, apply the reviewed plan.

```bash
terraform -chdir="$app" apply "$plans/remove.tfplan"
terraform -chdir="$app" state list
```

Expect an empty application resource list. The foundation still owns the cluster, repository, job networks, keys and database. These resources can continue to incur charges. Leave the bootstrap backend intact. Dispose of saved plans securely and close the dedicated shell.

If you plan to redeploy, keep the image and any required login and secret available. Refresh the selected foundation references before planning again.

## Retire the dev foundation separately

Confirm all dependent workloads have been removed. Have the image, login and secret owners review other consumers before removing the shared image, revoking the login or scheduling secret deletion. Application Terraform manages none of these.

Before approving a [dev foundation destroy](../../../docs/quickstart.md#development-and-minimal-profiles), move any secret you need to retain to a key that will remain available and verify access. For a disposable secret, schedule deletion with a recovery window and confirm `DeletedDate` using `describe-secret`. A [KMS key pending deletion](https://docs.aws.amazon.com/kms/latest/developerguide/deleting-keys.html) cannot decrypt the secret, even during the secret's recovery window. Preserve required database data and images before approving the foundation plan.
