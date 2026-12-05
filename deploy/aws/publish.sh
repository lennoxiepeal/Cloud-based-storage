#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/../.."
if [[ $# != 3 ]]; then
  echo "Usage: $0 <region> <stack-name> <environment-file>" >&2
  exit 2
fi
region="$1"
stack="$2"
environment_file="$3"
jar=target/demo-0.0.1-SNAPSHOT.jar
[[ -s "$jar" && -r "$environment_file" ]]

outputs="$(aws cloudformation describe-stacks --region "$region" --stack-name "$stack" \
  --query 'Stacks[0].Outputs' --output json)"
read -r instance bucket public_ip < <(python3 -c '
import json, sys
outputs = {item["OutputKey"]: item["OutputValue"] for item in json.load(sys.stdin)}
print(outputs["InstanceId"], outputs["FileBucketName"], outputs["PublicIp"])
' <<< "$outputs")

for attempt in {1..60}; do
  connection="$(aws ssm get-connection-status --region "$region" --target "$instance" \
    --query Status --output text)"
  if [[ "$connection" == connected ]]; then
    break
  fi
  sleep 5
done
if [[ "$connection" != connected ]]; then
  echo "EC2 instance did not connect to Systems Manager." >&2
  exit 1
fi

release="$(python3 -c 'import uuid; print(uuid.uuid4())')"
release_uri="s3://$bucket/deploy/$release"
cleanup_release=true
cleanup() {
  if [[ "$cleanup_release" == true ]]; then
    aws s3 rm "$release_uri/" --region "$region" --recursive --only-show-errors
  fi
}
trap cleanup EXIT
aws s3 cp "$jar" "$release_uri/app.jar" --region "$region" --only-show-errors
aws s3 cp "$environment_file" "$release_uri/app.env" --region "$region" --only-show-errors
aws s3 cp deploy/aws/install.sh "$release_uri/install.sh" --region "$region" --only-show-errors

parameters="$(python3 - "$region" "$bucket" "$public_ip" "$release" <<'PY'
import json, shlex, sys
region, bucket, address, release = sys.argv[1:]
download = shlex.join(["aws", "s3", "cp", f"s3://{bucket}/deploy/{release}/install.sh",
                       "-", "--region", region, "--only-show-errors"])
install = shlex.join(["bash", "-s", "--", region, bucket, address, release])
print(json.dumps({"commands": [f"set -o pipefail; {download} | {install}"], "executionTimeout": ["900"]}))
PY
)"
command_id="$(aws ssm send-command --region "$region" --instance-ids "$instance" \
  --document-name AWS-RunShellScript --parameters "$parameters" \
  --query Command.CommandId --output text)"
cleanup_release=false
printf 'Sent Systems Manager command %s\n' "$command_id"

for attempt in {1..190}; do
  status="$(aws ssm list-command-invocations --region "$region" --command-id "$command_id" \
    --instance-id "$instance" --query 'CommandInvocations[0].Status' --output text)"
  case "$status" in
    Success)
      cleanup_release=true
      printf 'Demo URL: https://%s/\n' "$public_ip"
      exit 0
      ;;
    Pending|InProgress|Delayed|None)
      sleep 5
      ;;
    *)
      cleanup_release=true
      aws ssm get-command-invocation --region "$region" --instance-id "$instance" \
        --command-id "$command_id" --query '[Status,StandardOutputContent,StandardErrorContent]' --output text >&2
      exit 1
      ;;
  esac
done
echo "Timed out waiting for the Systems Manager command." >&2
exit 1
