// Daily MongoDB backup (AWS Lambda, started by EventBridge Scheduler). decisions.md #77-#79
// Reads DATABASE_URL from SSM, exports every collection of the app's database as gzipped
// Extended JSON lines (one document per line, types such as ObjectId and Date preserved) to
//   s3://<bucket>/db-backups/<YYYY-MM-DD>/<collection>.ndjson.gz
// plus manifest.json (document counts and index definitions). Only reads from the database.
// The S3 lifecycle rule deletes backups after 30 days. Any error fails the invocation, which
// raises the "db-backup failed" CloudWatch alarm.
import mongodb from "mongodb"; // CommonJS package: named ESM imports of EJSON fail
const { MongoClient, EJSON } = mongodb;
import { S3Client, PutObjectCommand } from "@aws-sdk/client-s3";
import { SSMClient, GetParameterCommand } from "@aws-sdk/client-ssm";
import { gzipSync } from "node:zlib";

const { BUCKET, DB_URL_PARAM = "/zerodown/prod/DATABASE_URL" } = process.env;
const s3 = new S3Client({});
const ssm = new SSMClient({});

async function databaseUrl() {
  const r = await ssm.send(new GetParameterCommand({ Name: DB_URL_PARAM, WithDecryption: true }));
  return r.Parameter.Value;
}

async function put(key, body, contentType) {
  await s3.send(new PutObjectCommand({
    Bucket: BUCKET, Key: key, Body: body, ContentType: contentType,
    ServerSideEncryption: "AES256",
  }));
}

export async function handler() {
  if (!BUCKET) throw new Error("BUCKET is not set");
  const day = new Date().toISOString().slice(0, 10);
  const prefix = `db-backups/${day}/`;
  const client = new MongoClient(await databaseUrl(), { serverSelectionTimeoutMS: 15000, appName: "zerodown-backup" });
  await client.connect();
  try {
    const db = client.db(); // the database named in DATABASE_URL (the one the app uses)
    const manifest = { database: db.databaseName, startedAt: new Date().toISOString(), collections: {} };
    const collections = await db.listCollections({ type: "collection" }, { nameOnly: true }).toArray();
    for (const { name } of collections) {
      const col = db.collection(name);
      const lines = [];
      for await (const doc of col.find({})) lines.push(EJSON.stringify(doc, { relaxed: false }));
      const body = gzipSync(lines.join("\n") + (lines.length ? "\n" : ""));
      await put(`${prefix}${name}.ndjson.gz`, body, "application/gzip");
      manifest.collections[name] = { documents: lines.length, bytesGzipped: body.length, indexes: await col.indexes() };
    }
    manifest.finishedAt = new Date().toISOString();
    await put(`${prefix}manifest.json`, JSON.stringify(manifest, null, 2), "application/json");
    const summary = Object.fromEntries(Object.entries(manifest.collections).map(([k, v]) => [k, v.documents]));
    console.log(`Backup of ${db.databaseName} written to s3://${BUCKET}/${prefix}`, JSON.stringify(summary));
    return { prefix, database: db.databaseName, documents: summary };
  } finally {
    await client.close();
  }
}
