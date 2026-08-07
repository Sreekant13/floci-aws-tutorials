/**
 * The same walkthrough as ../python/deploy.py, using AWS SDK v3.
 *
 *   npm install
 *   node deploy.mjs
 */

import { readFileSync } from "node:fs";
import { fileURLToPath } from "node:url";
import { dirname, join } from "node:path";

import {
  CloudFormationClient,
  CreateStackCommand,
  UpdateStackCommand,
  DeleteStackCommand,
  DescribeStacksCommand,
  DescribeStackResourcesCommand,
} from "@aws-sdk/client-cloudformation";
import { S3Client, HeadBucketCommand } from "@aws-sdk/client-s3";
import { DynamoDBClient, DescribeTableCommand } from "@aws-sdk/client-dynamodb";
import { SQSClient, GetQueueUrlCommand } from "@aws-sdk/client-sqs";
import { SNSClient, ListTopicsCommand } from "@aws-sdk/client-sns";

// ---------------------------------------------------------------------------
// The ONLY Floci-specific lines. Drop `endpoint` and this runs on real AWS.
// ---------------------------------------------------------------------------
const config = {
  endpoint: process.env.AWS_ENDPOINT_URL ?? "http://localhost:4566",
  region: process.env.AWS_DEFAULT_REGION ?? "us-east-1",
  credentials: {
    accessKeyId: process.env.AWS_ACCESS_KEY_ID ?? "test",
    secretAccessKey: process.env.AWS_SECRET_ACCESS_KEY ?? "test",
  },
};

const cfn = new CloudFormationClient(config);
const s3 = new S3Client({ ...config, forcePathStyle: true });
const ddb = new DynamoDBClient(config);
const sqs = new SQSClient(config);
const sns = new SNSClient(config);

const HERE = dirname(fileURLToPath(import.meta.url));
const TEMPLATES = join(HERE, "..", "templates");
const STACK = "order-platform-demo-node";
const BAD_STACK = "order-platform-broken-demo-node";
const ENV = "demonode";

const BAD_TEMPLATE = `
Resources:
  BadTable:
    Type: AWS::DynamoDB::Table
    Properties:
      TableName: broken-table-demo-node
      KeySchema:
        - AttributeName: undeclared
          KeyType: HASH
`;

const step = (msg) => console.log(`\n==> ${msg}`);
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

const readTemplate = (name) => readFileSync(join(TEMPLATES, name), "utf8");

/** Poll until the stack leaves an IN_PROGRESS state. */
async function awaitStack(StackName, limit = 60) {
  let status = "UNKNOWN";
  for (let i = 0; i < limit; i++) {
    try {
      const { Stacks } = await cfn.send(new DescribeStacksCommand({ StackName }));
      status = Stacks[0].StackStatus;
    } catch {
      return "DELETED";
    }
    if (!status.endsWith("IN_PROGRESS")) return status;
    await sleep(1000);
  }
  return status;
}

async function deleteStack(StackName) {
  try {
    await cfn.send(new DeleteStackCommand({ StackName }));
    await awaitStack(StackName);
  } catch {
    // Stack did not exist, which is fine.
  }
}

async function main() {
  await deleteStack(STACK);
  await deleteStack(BAD_STACK);

  step(`Creating stack ${STACK}`);
  await cfn.send(new CreateStackCommand({
    StackName: STACK,
    TemplateBody: readTemplate("order-platform.yaml"),
    Parameters: [{ ParameterKey: "EnvName", ParameterValue: ENV }],
  }));
  console.log(`    ${await awaitStack(STACK)}`);

  step("What the stack says it built");
  let { StackResources } = await cfn.send(
    new DescribeStackResourcesCommand({ StackName: STACK })
  );
  for (const r of StackResources) {
    console.log(
      `    ${r.LogicalResourceId.padEnd(20)} ${r.ResourceType.padEnd(28)} ${r.ResourceStatus}`
    );
  }

  step("Confirming the resources genuinely exist");
  // A stack reporting success is not the same as the resources being there.
  const bucket = `orders-${ENV}-receipts`;
  const table = `orders-${ENV}`;
  const queue = `orders-${ENV}-queue`;
  try {
    await s3.send(new HeadBucketCommand({ Bucket: bucket }));
    console.log(`    bucket ${bucket}: exists`);
  } catch {
    console.log(`    bucket ${bucket}: MISSING`);
  }
  const t = await ddb.send(new DescribeTableCommand({ TableName: table }));
  console.log(`    table  ${table}: ${t.Table.TableStatus}`);
  const q = await sqs.send(new GetQueueUrlCommand({ QueueName: queue }));
  console.log(`    queue  ${queue}: ${q.QueueUrl}`);

  step("Outputs, which is how a pipeline learns these names");
  let { Stacks } = await cfn.send(new DescribeStacksCommand({ StackName: STACK }));
  for (const o of Stacks[0].Outputs ?? []) {
    console.log(`    ${o.OutputKey.padEnd(14)} ${o.OutputValue}`);
  }

  step("Updating the stack to add a notification topic");
  await cfn.send(new UpdateStackCommand({
    StackName: STACK,
    TemplateBody: readTemplate("order-platform-v2.yaml"),
    Parameters: [{ ParameterKey: "EnvName", ParameterValue: ENV }],
  }));
  console.log(`    ${await awaitStack(STACK)}`);
  ({ StackResources } = await cfn.send(
    new DescribeStackResourcesCommand({ StackName: STACK })
  ));
  console.log(`    resources now: ${StackResources.map((r) => r.LogicalResourceId).join(", ")}`);
  const topic = `orders-${ENV}-notifications`;
  const { Topics = [] } = await sns.send(new ListTopicsCommand({}));
  console.log(`    topic really created: ${Topics.some((x) => x.TopicArn.includes(topic))}`);
  const t2 = await ddb.send(new DescribeTableCommand({ TableName: table }));
  console.log(`    table untouched:      ${t2.Table.TableStatus}`);

  step("The validation gap: a template real AWS would reject");
  await cfn.send(new CreateStackCommand({
    StackName: BAD_STACK, TemplateBody: BAD_TEMPLATE,
  }));
  console.log(`    stack status: ${await awaitStack(BAD_STACK)}`);
  console.log("    real AWS would report CREATE_FAILED then ROLLBACK_COMPLETE");
  try {
    const bad = await ddb.send(
      new DescribeTableCommand({ TableName: "broken-table-demo-node" })
    );
    const defs = bad.Table.AttributeDefinitions ?? [];
    console.log(`    the table exists, with AttributeDefinitions = ${JSON.stringify(defs)}`);
    if (defs.length === 0) {
      console.log("    that is a state real AWS would never allow to exist");
    }
  } catch {
    console.log("    the table was not created; Floci behaviour may have changed");
  }

  step("Deleting both stacks, which removes the real resources");
  await deleteStack(BAD_STACK);
  await deleteStack(STACK);
  try {
    await s3.send(new HeadBucketCommand({ Bucket: bucket }));
    console.log(`    bucket ${bucket}: STILL EXISTS`);
  } catch {
    console.log(`    bucket ${bucket}: gone`);
  }
  try {
    await ddb.send(new DescribeTableCommand({ TableName: table }));
    console.log(`    table  ${table}: STILL EXISTS`);
  } catch {
    console.log(`    table  ${table}: gone`);
  }
  console.log("    done");
}

main().catch((err) => {
  console.error("\nFailed:", err.message);
  process.exit(1);
});
