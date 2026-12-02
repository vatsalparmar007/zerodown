// Nightly auto-stop (AWS Lambda, 01:00 IST). decisions.md #81
// Stops every running instance tagged Project=zerodown (never terminates anything) and emails a
// short note through SNS when it had to stop something, so a forgotten server costs one evening
// at most.
import { EC2Client, DescribeInstancesCommand, StopInstancesCommand } from "@aws-sdk/client-ec2";
import { SNSClient, PublishCommand } from "@aws-sdk/client-sns";

const { PROJECT = "zerodown", TOPIC_ARN } = process.env;
const ec2 = new EC2Client({});
const sns = new SNSClient({});

export async function handler() {
  const r = await ec2.send(new DescribeInstancesCommand({
    Filters: [{ Name: `tag:Project`, Values: [PROJECT] }, { Name: "instance-state-name", Values: ["running"] }],
  }));
  const running = r.Reservations.flatMap((x) => x.Instances).map((i) => ({
    id: i.InstanceId, name: (i.Tags || []).find((t) => t.Key === "Name")?.Value || i.InstanceId,
  }));
  if (running.length === 0) {
    console.log("Nothing running.");
    return { stopped: [] };
  }
  await ec2.send(new StopInstancesCommand({ InstanceIds: running.map((i) => i.id) }));
  const names = running.map((i) => i.name).join(", ");
  console.log(`Stopped: ${names}`);
  if (TOPIC_ARN) {
    await sns.send(new PublishCommand({
      TopicArn: TOPIC_ARN,
      Subject: `ZeroDown: auto-stopped ${running.length} server(s) at night`,
      Message: `These ZeroDown servers were still running at 01:00 IST and have been stopped (not deleted):\n\n${names}\n\nStart them again with: bash infra/start-all.sh`,
    }));
  }
  return { stopped: running };
}
