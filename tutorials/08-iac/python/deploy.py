"""
Deploy the platform stack, update it, prove the validation gap, tear it down.

    pip install -r requirements.txt
    python deploy.py

Same sequence as the CLI walkthrough in ../README.md, using boto3.
"""

import os
import time

import boto3
from botocore.exceptions import ClientError

# ---------------------------------------------------------------------------
# The ONLY Floci-specific lines. Delete endpoint_url and this runs on real AWS.
# ---------------------------------------------------------------------------
ENDPOINT = os.environ.get("AWS_ENDPOINT_URL", "http://localhost:4566")
COMMON = dict(
    endpoint_url=ENDPOINT,
    region_name=os.environ.get("AWS_DEFAULT_REGION", "us-east-1"),
    aws_access_key_id=os.environ.get("AWS_ACCESS_KEY_ID", "test"),
    aws_secret_access_key=os.environ.get("AWS_SECRET_ACCESS_KEY", "test"),
)

cfn = boto3.client("cloudformation", **COMMON)
s3 = boto3.client("s3", **COMMON)
ddb = boto3.client("dynamodb", **COMMON)
sqs = boto3.client("sqs", **COMMON)
sns = boto3.client("sns", **COMMON)

HERE = os.path.dirname(__file__)
TEMPLATES = os.path.join(HERE, "..", "templates")
STACK = "order-platform-demo"
BAD_STACK = "order-platform-broken-demo"
ENV = "demo"

BAD_TEMPLATE = """
Resources:
  BadTable:
    Type: AWS::DynamoDB::Table
    Properties:
      TableName: broken-table-demo
      KeySchema:
        - AttributeName: undeclared
          KeyType: HASH
"""


def step(msg):
    print(f"\n==> {msg}")


def read_template(name):
    with open(os.path.join(TEMPLATES, name), encoding="utf-8") as f:
        return f.read()


def await_stack(name, limit=60):
    """Poll until the stack leaves an IN_PROGRESS state."""
    for _ in range(limit):
        try:
            status = cfn.describe_stacks(StackName=name)["Stacks"][0]["StackStatus"]
        except ClientError:
            return "DELETED"
        if not status.endswith("IN_PROGRESS"):
            return status
        time.sleep(1)
    return status


def delete_stack(name):
    try:
        cfn.delete_stack(StackName=name)
        await_stack(name)
    except ClientError:
        pass


def main():
    delete_stack(STACK)
    delete_stack(BAD_STACK)

    step(f"Creating stack {STACK}")
    cfn.create_stack(
        StackName=STACK,
        TemplateBody=read_template("order-platform.yaml"),
        Parameters=[{"ParameterKey": "EnvName", "ParameterValue": ENV}],
    )
    print(f"    {await_stack(STACK)}")

    step("What the stack says it built")
    for r in cfn.describe_stack_resources(StackName=STACK)["StackResources"]:
        print(f"    {r['LogicalResourceId']:<20} {r['ResourceType']:<28} {r['ResourceStatus']}")

    step("Confirming the resources genuinely exist")
    # A stack reporting success is not the same as the resources being there.
    bucket = f"orders-{ENV}-receipts"
    table = f"orders-{ENV}"
    queue = f"orders-{ENV}-queue"
    try:
        s3.head_bucket(Bucket=bucket)
        print(f"    bucket {bucket}: exists")
    except ClientError:
        print(f"    bucket {bucket}: MISSING")
    print(f"    table  {table}: "
          f"{ddb.describe_table(TableName=table)['Table']['TableStatus']}")
    print(f"    queue  {queue}: {sqs.get_queue_url(QueueName=queue)['QueueUrl']}")

    step("Outputs, which is how a pipeline learns these names")
    for o in cfn.describe_stacks(StackName=STACK)["Stacks"][0].get("Outputs", []):
        print(f"    {o['OutputKey']:<14} {o['OutputValue']}")

    step("Updating the stack to add a notification topic")
    cfn.update_stack(
        StackName=STACK,
        TemplateBody=read_template("order-platform-v2.yaml"),
        Parameters=[{"ParameterKey": "EnvName", "ParameterValue": ENV}],
    )
    print(f"    {await_stack(STACK)}")
    names = [
        r["LogicalResourceId"]
        for r in cfn.describe_stack_resources(StackName=STACK)["StackResources"]
    ]
    print(f"    resources now: {', '.join(names)}")
    topic = f"orders-{ENV}-notifications"
    found = [t for t in sns.list_topics()["Topics"] if topic in t["TopicArn"]]
    print(f"    topic really created: {bool(found)}")
    print(f"    table untouched:      "
          f"{ddb.describe_table(TableName=table)['Table']['TableStatus']}")

    step("The validation gap: a template real AWS would reject")
    cfn.create_stack(StackName=BAD_STACK, TemplateBody=BAD_TEMPLATE)
    bad_status = await_stack(BAD_STACK)
    print(f"    stack status: {bad_status}")
    print("    real AWS would report CREATE_FAILED then ROLLBACK_COMPLETE")
    try:
        defs = ddb.describe_table(TableName="broken-table-demo")["Table"]["AttributeDefinitions"]
        print(f"    the table exists, with AttributeDefinitions = {defs}")
        if not defs:
            print("    that is a state real AWS would never allow to exist")
    except ClientError:
        print("    the table was not created; Floci behaviour may have changed")

    step("Deleting both stacks, which removes the real resources")
    delete_stack(BAD_STACK)
    delete_stack(STACK)
    try:
        s3.head_bucket(Bucket=bucket)
        print(f"    bucket {bucket}: STILL EXISTS")
    except ClientError:
        print(f"    bucket {bucket}: gone")
    try:
        ddb.describe_table(TableName=table)
        print(f"    table  {table}: STILL EXISTS")
    except ClientError:
        print(f"    table  {table}: gone")
    print("    done")


if __name__ == "__main__":
    main()
