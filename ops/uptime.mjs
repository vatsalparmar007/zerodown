// Uptime check (AWS Lambda, every 15 minutes). decisions.md #80
// 1. The always-on link (Lambda function URL) must answer /api/health with status "ok".
// 2. If the app server is running, https://<app name>/api/health must answer too.
// A failed check throws, so the Lambda "Errors" metric rises and the "site down" alarm emails.
import { EC2Client, DescribeInstancesCommand } from "@aws-sdk/client-ec2";

const { LIVE_URL, APP_URL, APP_SERVER = "zerodown-app" } = process.env;
const ec2 = new EC2Client({});

async function check(name, url) {
  const started = Date.now();
  // A cold start of the Lambda link can take a few seconds, so allow 25 s.
  const res = await fetch(url, { signal: AbortSignal.timeout(25000), headers: { "user-agent": "zerodown-uptime" } });
  const body = await res.json().catch(() => ({}));
  const ms = Date.now() - started;
  if (res.status !== 200 || body.status !== "ok") {
    throw new Error(`${name} is DOWN: ${url} answered HTTP ${res.status} (${ms} ms)`);
  }
  return { name, version: body.version, ms };
}

async function appServerRunning() {
  const r = await ec2.send(new DescribeInstancesCommand({
    Filters: [{ Name: "tag:Name", Values: [APP_SERVER] }, { Name: "instance-state-name", Values: ["running"] }],
  }));
  return r.Reservations.some((x) => x.Instances.length > 0);
}

export async function handler() {
  const results = [await check("Always-on link", `${LIVE_URL.replace(/\/$/, "")}/api/health`)];
  if (APP_URL && (await appServerRunning())) {
    results.push(await check("App server", `${APP_URL.replace(/\/$/, "")}/api/health`));
  }
  console.log(JSON.stringify(results));
  return results;
}
