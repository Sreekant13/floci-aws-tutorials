#!/usr/bin/env bash
# Verifies every claim made in tutorials/08-iac/README.md.
source "$(cd "$(dirname "$0")" && pwd)/../../scripts/lib.sh"

HERE="$(cd "$(dirname "$0")" && pwd)"
S=$$
ENVNAME="v$S"
STACK="verify-platform-$S"
BAD_STACK="verify-bad-$S"
BUCKET="orders-${ENVNAME}-receipts"
TABLE="orders-${ENVNAME}"
QUEUE="orders-${ENVNAME}-queue"
TOPIC="orders-${ENVNAME}-notifications"
WORK="$(mktemp -d)"

cleanup() {
  # set -e is inherited by the EXIT trap. Without this, a single failing
  # teardown call aborts the trap and the script exits with that error,
  # reporting a failure even when every check passed.
  set +e
  aws cloudformation delete-stack --stack-name "$STACK" >/dev/null 2>&1
  aws cloudformation delete-stack --stack-name "$BAD_STACK" >/dev/null 2>&1
  sleep 3
  aws s3 rb "s3://$BUCKET" --force >/dev/null 2>&1
  aws dynamodb delete-table --table-name "$TABLE" >/dev/null 2>&1
  QU="$(aws sqs get-queue-url --queue-name "$QUEUE" --query QueueUrl --output text 2>/dev/null)"
  [ -n "$QU" ] && aws sqs delete-queue --queue-url "$QU" >/dev/null 2>&1
  rm -rf "$WORK"
  return 0
}
trap cleanup EXIT

require_cmd aws
require_floci

# Poll until the stack leaves an IN_PROGRESS state.
await_stack() {
  local name="$1" i st
  for i in $(seq 1 40); do
    st="$(aws cloudformation describe-stacks --stack-name "$name" \
          --query 'Stacks[0].StackStatus' --output text 2>/dev/null || true)"
    case "$st" in
      *IN_PROGRESS) sleep 1 ;;
      "") sleep 1 ;;
      *) break ;;
    esac
  done
  printf '%s' "$st"
}

section "Create a stack from a template"
assert_ok "create-stack accepted" -- aws cloudformation create-stack \
  --stack-name "$STACK" \
  --template-body "file://$(native_path "$HERE/templates/order-platform.yaml")" \
  --parameters "ParameterKey=EnvName,ParameterValue=$ENVNAME"

assert_eq "CREATE_COMPLETE" "$(await_stack "$STACK")" "stack reaches CREATE_COMPLETE"

RES="$(aws cloudformation describe-stack-resources --stack-name "$STACK" \
       --query 'StackResources[].LogicalResourceId' --output text 2>/dev/null)"
assert_contains "$RES" "ReceiptsBucket" "bucket is listed as a stack resource"
assert_contains "$RES" "OrdersTable" "table is listed as a stack resource"
assert_contains "$RES" "OrderQueue" "queue is listed as a stack resource"

section "The resources genuinely exist"
if aws s3api head-bucket --bucket "$BUCKET" >/dev/null 2>&1; then
  pass "the S3 bucket was really created"
else
  fail "the S3 bucket was really created" "head-bucket could not find $BUCKET"
fi

TSTATUS="$(aws dynamodb describe-table --table-name "$TABLE" \
           --query 'Table.TableStatus' --output text 2>/dev/null || true)"
assert_eq "ACTIVE" "$TSTATUS" "the DynamoDB table was really created"

QURL="$(aws sqs get-queue-url --queue-name "$QUEUE" --query QueueUrl --output text 2>/dev/null || true)"
assert_contains "$QURL" "$QUEUE" "the SQS queue was really created"

section "Parameters and intrinsic functions"
# Every resource name came from !Sub with the EnvName parameter.
assert_contains "$BUCKET" "$ENVNAME" "!Sub substituted the parameter into resource names"

OUT_BUCKET="$(aws cloudformation describe-stacks --stack-name "$STACK" \
              --query "Stacks[0].Outputs[?OutputKey=='BucketName'].OutputValue" --output text 2>/dev/null)"
assert_eq "$BUCKET" "$OUT_BUCKET" "!Ref in an Output returned the bucket name"

OUT_ARN="$(aws cloudformation describe-stacks --stack-name "$STACK" \
           --query "Stacks[0].Outputs[?OutputKey=='TableArn'].OutputValue" --output text 2>/dev/null)"
assert_contains "$OUT_ARN" "arn:aws:dynamodb" "!GetAtt in an Output returned the table ARN"
assert_contains "$OUT_ARN" "$TABLE" "the ARN refers to the right table"

section "Stack events record the sequence"
EVENTS="$(aws cloudformation describe-stack-events --stack-name "$STACK" \
          --query 'StackEvents[].ResourceStatus' --output text 2>/dev/null)"
assert_contains "$EVENTS" "CREATE_IN_PROGRESS" "events include CREATE_IN_PROGRESS"
assert_contains "$EVENTS" "CREATE_COMPLETE" "events include CREATE_COMPLETE"

section "Update the stack"
assert_ok "update-stack accepted" -- aws cloudformation update-stack \
  --stack-name "$STACK" \
  --template-body "file://$(native_path "$HERE/templates/order-platform-v2.yaml")" \
  --parameters "ParameterKey=EnvName,ParameterValue=$ENVNAME"

assert_eq "UPDATE_COMPLETE" "$(await_stack "$STACK")" "stack reaches UPDATE_COMPLETE"

RES2="$(aws cloudformation describe-stack-resources --stack-name "$STACK" \
        --query 'StackResources[].LogicalResourceId' --output text 2>/dev/null)"
assert_contains "$RES2" "NotificationTopic" "the new topic joined the stack"
assert_contains "$RES2" "OrdersTable" "the existing table is still in the stack"

TOPIC_ARN="$(aws sns list-topics --query "Topics[?contains(TopicArn,'$TOPIC')].TopicArn" --output text 2>/dev/null || true)"
assert_contains "$TOPIC_ARN" "$TOPIC" "the topic was really created by the update"

# The untouched resources must survive an update.
TSTATUS2="$(aws dynamodb describe-table --table-name "$TABLE" \
            --query 'Table.TableStatus' --output text 2>/dev/null || true)"
assert_eq "ACTIVE" "$TSTATUS2" "the table survived the update untouched"

section "Documented divergence: resource properties are not validated"
# This DynamoDB table has a KeySchema naming an attribute that is never
# declared in AttributeDefinitions. Real AWS rejects the template outright and
# rolls the whole stack back. Floci accepts it, reports CREATE_COMPLETE, and
# builds the table with an empty AttributeDefinitions list, which is a state
# real AWS would never allow to exist.
cat > "$WORK/bad.yaml" <<'YAML'
Resources:
  GoodBucket:
    Type: AWS::S3::Bucket
    Properties:
      BucketName: BADBUCKETNAME
  BadTable:
    Type: AWS::DynamoDB::Table
    Properties:
      TableName: BADTABLENAME
      KeySchema:
        - AttributeName: undeclared
          KeyType: HASH
YAML
BADBUCKET="verify-bad-bucket-$S"
BADTABLE="verify-bad-table-$S"
sed -i "s/BADBUCKETNAME/$BADBUCKET/; s/BADTABLENAME/$BADTABLE/" "$WORK/bad.yaml"

aws cloudformation create-stack --stack-name "$BAD_STACK" \
  --template-body "file://$(native_path "$WORK/bad.yaml")" >/dev/null 2>&1
BADSTATUS="$(await_stack "$BAD_STACK")"

if [ "$BADSTATUS" = "CREATE_COMPLETE" ]; then
  pass "an invalid template still reports CREATE_COMPLETE, as documented"
else
  fail "an invalid template still reports CREATE_COMPLETE, as documented" \
       "got $BADSTATUS; Floci may now validate resources, rewrite section 8"
fi

# The sharp part: the resource is built in a shape real AWS forbids.
BADDEFS="$(aws dynamodb describe-table --table-name "$BADTABLE" \
           --query 'length(Table.AttributeDefinitions)' --output text 2>/dev/null || true)"
if [ "$BADDEFS" = "0" ]; then
  pass "the invalid table was created with empty AttributeDefinitions, as documented"
elif [ -z "$BADDEFS" ]; then
  fail "the invalid table was created with empty AttributeDefinitions, as documented" \
       "the table does not exist at all; Floci behaviour changed, rewrite section 8"
else
  fail "the invalid table was created with empty AttributeDefinitions, as documented" \
       "found $BADDEFS definitions; Floci may now validate properly, rewrite section 8"
fi

# And no rollback, so the valid resource from the same stack survives.
if aws s3api head-bucket --bucket "$BADBUCKET" >/dev/null 2>&1; then
  pass "no rollback occurred, the valid resource remains, as documented"
else
  fail "no rollback occurred, the valid resource remains, as documented" \
       "the bucket is gone; Floci may now roll back, rewrite section 8"
fi
aws s3 rb "s3://$BADBUCKET" --force >/dev/null 2>&1

section "Delete the stack"
assert_ok "delete-stack accepted" -- aws cloudformation delete-stack --stack-name "$STACK"
sleep 5

if aws s3api head-bucket --bucket "$BUCKET" >/dev/null 2>&1; then
  fail "deleting the stack removed the bucket" "$BUCKET still exists"
else
  pass "deleting the stack removed the bucket"
fi

if aws dynamodb describe-table --table-name "$TABLE" >/dev/null 2>&1; then
  fail "deleting the stack removed the table" "$TABLE still exists"
else
  pass "deleting the stack removed the table"
fi

summary
