# Synthetic Fargate application in dev

Deploy standalone jobs, a private HTTP service or both on the [dev foundation](../../../environments/README.md). Each workload uses the `synthetic` ECR repository. The jobs share one image digest and the service has its own.

| Workload | What to verify |
| --- | --- |
| `synthetic-version` | `psql --version` prints a PostgreSQL 16 client version. This is the simplest first run and needs no database credential. |
| `synthetic-db` | The [default entry point](../image/run.sh) confirms its own PostgreSQL connection uses TLS and logs `synthetic: PostgreSQL query succeeded over verified TLS`. |
| [`synthetic-http`](SERVICE.md) | A long-running service checks `/health` on port 8080 inside its container. Follow the [service runbook](SERVICE.md#obtain-the-foundation-references) for its inputs and verification. |

**All three workloads share one application state.** Restore every job, schedule and service you intend to keep before each plan. Omitting an entry can delete it. A manual run selects one deployed job without changing Terraform inputs.

- **Deploy jobs** — [Prepare dev](#prepare-the-dev-foundation), [select jobs](#pass-only-the-selected-foundation-references), [publish the image](#publish-the-reviewed-image-to-ecr), [initialize the backend](#initialize-the-application-backend) and [review the plan](#deploy-the-application).
- **Operate** — [Launch one task](#review-and-launch-one-task), [check the result](#check-completion-and-logs) or [verify a schedule](#inspect-a-provisioned-schedule).
- **Retire** — [Drain tasks](#disable-schedules-and-drain-tasks) before [removing application resources](#remove-only-the-application).

## Local validation

From the repository root, use Terraform `1.17.3` and the committed lockfile. The [job image](../image/Dockerfile) runs as `65534:65534` and includes the RDS CA bundle. Building it needs network access. The local version check runs offline.

```bash
app=applications/synthetic/dev
terraform -chdir="$app" fmt -check -diff
terraform -chdir="$app" init -backend=false -lockfile=readonly
terraform -chdir="$app" validate
image_dir=applications/synthetic/image
sh -n "$image_dir/run.sh"
shellcheck "$image_dir/run.sh"
docker build --pull --platform linux/amd64 --tag synthetic-db:local "$image_dir"
docker run --rm --network none --read-only --entrypoint psql synthetic-db:local --version
```

## Prepare the dev foundation

The following steps use live resources. Obtain approval for each operation. Use a dedicated Bash shell, AWS CLI v2 and `jq` from the repository root. Verify the caller whenever you switch roles. Keep state, credentials and saved plans private.

```bash
set -euo pipefail
umask 077
export AWS_PAGER="" TF_WORKSPACE=default
app=applications/synthetic/dev
: "${DEV_ACCOUNT_ID:?Set the independently verified dev account ID}"
```

The [dev inventory](../../../environments/dev/container-workloads.auto.tfvars.json) already declares both job networks and the shared repository. Keep the sample `test` service unreleased unless deploying it separately. Use distinct job and service names to avoid IAM collisions.

- Follow the [foundation deployment order](../../../docs/quickstart.md#deployment-order-summary) and [reconcile key grants](../../../bootstrap/README.md#reconciliation-and-evidence) after a rebuild. Keep the cluster, networks, repository, database and logging keys available.
- Verify that both job groups can reach the private endpoints and S3. Only `synthetic-db` needs the RDS listener and matching database ingress. The HTTP service has [its own network rules](service_network/README.md).
- Choose the RDS engine independently of the client. If PostgreSQL 16 is required, keep the [engine override](../../../docs/quickstart.md#postgresql-version-override) through teardown.

### Pass only the selected foundation references

For a service alone, use the [service handoff](SERVICE.md#obtain-the-foundation-references). For jobs, the foundation operator selects `synthetic-version`, `synthetic-db` or `both` from the initialized dev root. Use `legacy` only for the original single database handoff. The example selects the version job alone. Change it to match the complete deployment.

<details>
<summary>Foundation operator — select the job references</summary>

```bash
selection=synthetic-version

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

</details>

Transfer only `foundations` and `selection` through a trusted channel. The application operator needs the [same shell setup](#prepare-the-dev-foundation) and no foundation state access. Refresh the handoff after foundation changes. Confirm the shared account, Region, cluster, ordered subnets, repository, logging and GuardDuty settings against the approved deployment.

<details>
<summary>Application operator — verify the handoff and export job inputs</summary>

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
  cluster, subnets: .network.compute_private_subnet_ids,
  guardduty_agent_ecr_repository_arn}] | unique | select(length == 1) | .[0]' <<<"$foundations")
region=$(jq -er '.primary_region' <<<"$shared")
prefix=$(jq -er '.name_prefix' <<<"$shared")
```

</details>

Use exactly one of `foundations` or the legacy `foundation` input for jobs. Check variable files and command-line overrides too. For version-only runs, [skip to publication](#publish-the-reviewed-image-to-ecr).

### Provision the restricted database credential

For `synthetic-db` only, have the database owner connect privately to `database.database_name` using the RDS hostname, CA bundle and `sslmode=verify-full`. Confirm the target with `\conninfo`. For a new login, run in `psql` and enter the password at the hidden prompts.

```sql
CREATE ROLE synthetic_db LOGIN NOINHERIT;
GRANT CONNECT ON DATABASE :"DBNAME" TO synthetic_db;
\password synthetic_db
```

For an existing login, confirm ownership before reuse. Review effective grants, including `PUBLIC`. The query needs no table access or writes. Never use the RDS master credential.

Store `username` and `password` as JSON strings in Secrets Manager under `<name_prefix>/applications/synthetic/database` in the dev account and Region. Use `database.secrets_manager_cmk_arn`. Check the configured key and current version using metadata alone.

<details>
<summary>Secret owner — verify the key and AWSCURRENT version</summary>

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

</details>

Only `synthetic-db` requires `database_secret_arn`. Export the full ARN, including its generated suffix, as `TF_VAR_database_secret_arn`. ECS uses the execution role to inject `PGUSER` and `PGPASSWORD` at startup. Keep credential values out of Terraform, shell arguments and logs.

### Publish the reviewed image to ECR

Use an approved digest already tagged in the selected repository or publish once for both jobs. Use a clean, reviewed checkout, the dev publisher identity, Docker and `docker-credential-ecr-login`. The [publisher](../../../scripts/deployment/deploy-application.sh) defaults to `sha-<commit>`. Reserve `http-<commit>` for the [HTTP image](SERVICE.md#publish-the-http-image).

<details>
<summary>Publisher — publish the job image and verify its digest</summary>

```bash
repository=$(jq -er '.repository.repository_url' <<<"$shared")
[[ "$prefix" == *-dev && "${repository##*/}" == "$prefix-synthetic" ]] || exit 1
commit=$(git rev-parse HEAD)
[[ "$commit" == "${APPROVED_COMMIT:?Set the reviewed source commit}" ]] || exit 1
changes=$(git status --porcelain --untracked-files=all)
[[ -z "$changes" ]] || exit 1
publication=$(mktemp -d)

scripts/deployment/deploy-application.sh publish \
  --environment dev --service synthetic --repository-name synthetic \
  --cloud-name "${prefix%-dev}" --region "$region" \
  --expected-account-id "$DEV_ACCOUNT_ID" \
  --build-context applications/synthetic/image --platform linux/amd64 \
  --metadata-file "$publication/image.json"

TF_VAR_image_digest=$(jq -er --arg uri "$repository" --arg commit "$commit" '
  select(.repository_uri == $uri and .source_commit == $commit and
         .source_dirty == false and .platform == "linux/amd64") |
  .image_digest | select(test("^sha256:[0-9a-f]{64}$"))
' "$publication/image.json")
export TF_VAR_image_digest
printf 'Review image %s@%s\n' "$repository" "$TF_VAR_image_digest"
```

</details>

Keep the tag and export the reviewed digest as `TF_VAR_image_digest` for jobs only. Switch to the approved application deployer. Leave the foundation service inventory unchanged.

## Initialize the application backend

Set `TF_STATE_BUCKET_NAME` and `TF_VAR_tf_state_bucket_cmk_arn` from the verified [dev state outputs](../../../bootstrap/dev/state/outputs.tf) `tf_state_bucket_name` and `tf_state_bucket_cmk_arn`. The [backend](backend.tf) uses `applications/synthetic.tfstate` in `us-east-1` with its own lock. The foundation uses `foundation.tfstate` in the same bucket.

[Verify existing state](../../../docs/terraform-state-encryption.md#verify-an-existing-backend) before initialization. Stop on an unexpected bucket, key or migration prompt. The [provider account restriction](providers.tf) applies separately from backend access.

```bash
state_cmk=${TF_VAR_tf_state_bucket_cmk_arn:?Set the dev state CMK ARN}
account=$(aws sts get-caller-identity --region "$region" --query Account --output text)
[[ "$account" == "$DEV_ACCOUNT_ID" ]] || exit 1
bucket=${TF_STATE_BUCKET_NAME:?Set the dev state bucket name}
terraform -chdir="$app" init -input=false -lockfile=readonly \
  -backend-config="bucket=$bucket" \
  -backend-config="kms_key_id=$state_cmk"
```

Scope backend access to bucket listing, state reads and writes, lock reads, writes and deletes, and `kms:Encrypt`, `kms:Decrypt` and `kms:GenerateDataKey` on the state key. Separate state files alone do not restrict IAM access.

## Choose schedules for deployed jobs

The [`job_schedules` map](variables.tf) accepts only selected job names. Omit it for a new on-demand deployment. To schedule both jobs, start with both disabled.

```bash
export TF_VAR_job_schedules='{
  "synthetic-version": {"schedule_expression": "rate(15 minutes)"},
  "synthetic-db":      {"schedule_expression": "cron(0 6 * * ? *)", "enabled": false}
}'
```

Each key creates a schedule and its supporting resources. `enabled` defaults to `false`. Setting it to `true` can start invocations immediately. **Removing a key deletes its queue.** Preserve the entire map, including disabled entries, on every subsequent plan.

## Deploy the application

Restore the complete [application inputs](variables.tf). Terraform replaces a map when you supply it again. Check for conflicting assignments in variable files and command-line arguments.

| Deploying or keeping | Required inputs |
| --- | --- |
| One or both jobs | `foundations` or legacy `foundation`, plus the shared `image_digest`. Include `database_secret_arn` only for `synthetic-db`. |
| Schedules | All `job_schedules` entries, including disabled ones |
| HTTP service | The complete [`service` object](SERVICE.md#configure-the-application) with its own handoff, digest and desired count |

[Drain affected jobs](#disable-schedules-and-drain-tasks) before changing revisions, permissions or networks. Changing the shared digest updates both deployed jobs.

```bash
plans=$(mktemp -d)
terraform -chdir="$app" plan -input=false -out="$plans/deploy.tfplan"
terraform -chdir="$app" show "$plans/deploy.tfplan"
```

Check the expected additions from empty state. Stop on unexpected replacements, deletions or changes to retained workloads.

| Selection | Added | Review |
| --- | ---: | --- |
| Each job | 5 | Execution role and policy, task role, encrypted log group and task definition. Only the database job gets the credential and its decryption grant. The version job overrides the entry point with `psql` and command with `--version`. |
| Each [schedule](../../../modules/ecs_schedule/README.md) | 5 | Schedule, dedicated group, Scheduler role, invocation policy and encrypted dead-letter queue (DLQ). Check the exact revision, cluster, role pair and queue. |
| [HTTP service](SERVICE.md#review-the-service-plan) | 12 | Verify its own digest, roles, private networking, health check and desired count. |

Scope `iam:PassRole` to the selected workload roles for `ecs-tasks.amazonaws.com` and Scheduler roles for `scheduler.amazonaws.com`. Review [logging key access](../../../modules/ecs_workload_iam/README.md#encrypted-cloudwatch-logs). After approval, apply the exact saved plan and confirm state encryption.

```bash
terraform -chdir="$app" apply "$plans/deploy.tfplan"
aws s3api head-object --region us-east-1 --bucket "$bucket" \
  --key applications/synthetic.tfstate --output json |
  jq -e --arg key "$state_cmk" '
    .ServerSideEncryption == "aws:kms" and .SSEKMSKeyId == $key
  '
```

Check the [application outputs](outputs.tf). For the service, use `ecs_service_runtime` to [verify the running deployment](SERVICE.md#verify-the-running-service) and [shared cluster inventory](SERVICE.md#verify-the-shared-cluster).

## Review and launch one task

Choose one deployed `JOB_NAME` and set `APPROVED_TASK_DEFINITION_ARN` from the approved deployment. Use `ecs_job_launches` for either job. The legacy `ecs_job_launch` output covers only the database job.

```bash
JOB_NAME=synthetic-version
launches=$(terraform -chdir="$app" output -json ecs_job_launches)
job=$(jq -ec --arg name "$JOB_NAME" '.[$name] | select(.container_name == $name)' <<<"$launches")
foundation=$(jq -ec --arg name "$JOB_NAME" '.[$name] | select(.job_name == $name)' <<<"$foundations")
jq . <<<"$job"
```

If operators differ, pass only the selected `job` and matching `foundation` JSON through a trusted channel. The launch operator needs no state access. Scope `ecs:RunTask` to the approved revision and cluster, and `iam:PassRole` to its two ECS roles. Check the account and private network before submitting the request unchanged.

<details>
<summary>Check the account, revision, cluster and network</summary>

```bash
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

</details>

### Submit one manual request

For scheduled execution, [inspect the schedule](#inspect-a-provisioned-schedule) instead. For an approved manual run, use a fresh UUID as `RUN_TOKEN` and record it with the task ARN.

```bash
run=$(aws ecs run-task --region "$region" --cli-input-json "$request" \
  --client-token "${RUN_TOKEN:?Set a unique token for this execution}" --output json)
jq '{failures, tasks: [.tasks[]?.taskArn]}' <<<"$run"
task=$(jq -er 'select(.failures == [] and (.tasks | length) == 1)
               | .tasks[0].taskArn' <<<"$run")
```

Require one task and no placement failures. If the outcome is uncertain, investigate before retrying. An idempotent retry uses the same token, cluster and parameters within the token lifetime.

### Check completion and logs

For a scheduled run, set `task` to its own ARN. Verify the revision, stop reason and exit code of the **named application container**. A GuardDuty agent may appear first.

<details>
<summary>Wait for the task and check the named container</summary>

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

</details>

Compare `imageDigest` with the approved image or its `linux/amd64` manifest for a multi-platform index. Check encryption and retention, then read only this task's stream.

<details>
<summary>Verify the log group and read this task’s stream</summary>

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

</details>

Require **exit code zero and the [expected message](#synthetic-fargate-application-in-dev)**. Record the job, revision, task ARN, container result and log evidence. If a task fails to start, inspect the stop reason, image, execution role and endpoints. For a failed query, check the secret version, login, network and CA bundle. Keep TLS verification enabled.

## Inspect a provisioned schedule

[Review the job](#review-and-launch-one-task) through the revision check. Skip the manual request. Read the deployed schedule and compare it with the live target.

```bash
schedules=$(terraform -chdir="$app" output -json ecs_job_schedules)
schedule=$(jq -ec --arg name "$JOB_NAME" '.[$name] | select(. != null)' <<<"$schedules")
jq . <<<"$schedule"
aws scheduler get-schedule --region "$region" \
  --group-name "$(jq -er '.group_name' <<<"$schedule")" \
  --name "$(jq -er '.name' <<<"$schedule")" --output json |
  jq '{Arn, State, ScheduleExpression, ScheduleExpressionTimezone, FlexibleTimeWindow,
       target: (.Target | {Arn, RoleArn, EcsParameters, RetryPolicy, DeadLetterConfig,
                           has_input: (.Input != null)})}'
```

- Check the ARN, group, UTC expression, `DISABLED` state before activation and flexible window `OFF`.
- Match the cluster, exact revision, Scheduler role and DLQ. Expect one Fargate `1.4.0` task with the job's private subnets and security group, no public IP and no input overrides.
- Confirm zero retries and a 300-second maximum event age. Task duration is independent of the delivery window.

## Activate and verify one schedule

First verify a successful manual run at the same revision. Allow for duplicate or overlapping invocations. Update one key in the complete schedule map.

```bash
next=$(jq -ec --arg name "$JOB_NAME" '
  select(has($name)) | .[$name].enabled = true
' <<<"$TF_VAR_job_schedules")
export TF_VAR_job_schedules="$next"
```

[Review and apply](#deploy-the-application) only the intended in-place change. [Confirm `ENABLED`](#inspect-a-provisioned-schedule). Use the dedicated role and expected UTC window to find the scheduled event in CloudTrail without launching another task.

<details>
<summary>Find scheduled RunTask events by role and time window</summary>

```bash
unset task
role=$(jq -er '.scheduler_role_arn' <<<"$schedule")
aws cloudtrail lookup-events --region "$region" \
  --start-time "${WINDOW_START:?Set the UTC start time}" \
  --end-time "${WINDOW_END:?Set the UTC end time}" \
  --lookup-attributes AttributeKey=EventName,AttributeValue=RunTask --output json |
  jq --arg role "$role" '
    .Events[].CloudTrailEvent | fromjson |
    select(.eventSource == "ecs.amazonaws.com" and
           .userIdentity.sessionContext.sessionIssuer.arn == $role) |
    {eventTime, eventID, errorCode, cluster: .requestParameters.cluster,
     revision: .requestParameters.taskDefinition,
     failures: [.responseElements.failures[]?.reason],
     tasks: [.responseElements.tasks[]?.taskArn]}'
```

</details>

Match the cluster and revision. Allow for delivery delay and correlate each returned task ARN with ECS. Set `task` to the scheduled task ARN and repeat the [completion and log checks](#check-completion-and-logs). Keep manual and scheduled evidence separate.

### Diagnose a missed or failed run

Check `AWS/Scheduler` metrics for the dedicated `ScheduleGroup`. Delivery alone does not establish application success.

| Observation | Check |
| --- | --- |
| No `InvocationAttemptCount` | Live state, UTC expression, observation window and metric delay |
| `TargetErrorCount` or `InvocationDroppedCount` | Role trust, `RunTask`, `PassRole`, cluster, revision and DLQ delivery metrics |
| ECS response without a task | Placement failures and capacity, even after HTTP 200 |
| Task returned | Startup, stop reason, application exit code and log stream |

```bash
aws sqs get-queue-attributes --region "$region" \
  --queue-url "$(jq -er '.dlq_url' <<<"$schedule")" \
  --attribute-names ApproximateNumberOfMessages ApproximateNumberOfMessagesNotVisible \
    ApproximateNumberOfMessagesDelayed --output json
```

Queue counts can lag. Keep message bodies private. Resolve the original outcome before rerunning and preserve required messages before the 14-day retention limit or queue removal.

## Disable schedules and drain tasks

Pause manual launches. Restore all deployed inputs and the original backend. For each affected schedule, set `JOB_NAME` and change only its enabled flag.

```bash
next=$(jq -ec --arg name "$JOB_NAME" '
  select(has($name)) | .[$name].enabled = false
' <<<"$TF_VAR_job_schedules")
export TF_VAR_job_schedules="$next"
```

[Review and apply](#deploy-the-application) the changes, then [confirm `DISABLED`](#inspect-a-provisioned-schedule) for each. In-flight requests and tasks can continue. Check each affected family across revisions. For a single job, replace the `names=` assignment below with `names=$JOB_NAME`.

<details>
<summary>Check all deployed job families for outstanding work</summary>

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

</details>

If the launch map is missing, recover the deployed family from the original `ecs_job_launch` or the approved inventory. `list-tasks` filters on desired status. Use `describe-tasks` to confirm recent and stopping tasks reached `STOPPED`. Recheck for late launches. For upgrades, verify the new revision, permissions and manual run before restoring previously enabled schedules.

## Remove only the application

[Drain jobs](#disable-schedules-and-drain-tasks) and [scale down the HTTP service](SERVICE.md#retire-the-service) as applicable. Preserve required logs, service metadata and DLQ evidence first. Removing a workload deletes its log group. Removing a schedule deletes its queue.

For partial removal, use a [normal plan](#deploy-the-application). Require retained resources to stay unchanged and verify the output maps after applying.

| Remove | Change |
| --- | --- |
| One schedule | Drop its disabled key from `job_schedules`. Expect five deletions. The job remains available on demand. |
| One of two jobs | Keep the other job in `foundations`. Remove the retiring job's schedule and omit the credential if retiring `synthetic-db`. Expect five deletions per job and five per schedule. |
| HTTP service only | [Remove the drained service and retain jobs](SERVICE.md#remove-the-service-and-retain-jobs). Verify its [network rules are gone](SERVICE.md#verify-service-removal). |

### Retire all jobs and retain the service

Keep the complete service object and clear competing job inputs in variable files or command-line arguments.

```bash
: "${TF_VAR_service:?Restore the service configuration to retain}"
export TF_VAR_service
unset TF_VAR_foundation TF_VAR_foundations
unset TF_VAR_image_digest TF_VAR_database_secret_arn
export TF_VAR_job_schedules='{}'
```

After the approved change, confirm `ecs_job_launches` and `ecs_job_schedules` are empty and [verify the retained service](SERVICE.md#verify-the-running-service).

### Remove the complete application

**A destroy plan covers every workload in this state.** Keep the deployed inputs, including disabled schedules and any service at zero desired count. Terraform requires at least one workload selection.

```bash
plans=$(mktemp -d)
terraform -chdir="$app" plan -destroy -input=false -out="$plans/remove.tfplan"
terraform -chdir="$app" show "$plans/remove.tfplan"
```

Expect five deletions per job, five per remaining schedule and twelve for the HTTP service if configured. Stop if the plan includes shared foundation resources. After separate approval, apply the reviewed plan.

```bash
terraform -chdir="$app" apply "$plans/remove.tfplan"
terraform -chdir="$app" state list
```

Require an empty state list. [Verify service removal](SERVICE.md#verify-service-removal) before removing its ARN from shared-cluster validation. Dispose of plans securely. The foundation and bootstrap resources remain deployed and can incur charges.

## Retire the dev foundation separately

Check all other consumers before removing images, revoking the login or deleting the secret. Move retained secrets to a surviving key and verify access first. For disposable secrets, confirm the deletion date and recovery window. A key pending deletion cannot decrypt a secret during recovery.

Preserve required images and database data. Follow the [foundation retirement procedure](../../../environments/README.md#retire-a-foundation) for the applied profile and [reconcile account permissions](../../../bootstrap/README.md#reconciliation-and-evidence) after confirmed destruction.
