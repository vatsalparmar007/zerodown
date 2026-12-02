#!/usr/bin/env node
// Restores a ZeroDown database backup from S3 into a database (CLI, run in CloudShell).
// decisions.md #78
//   node ops/db-restore.mjs <YYYY-MM-DD> <target-database> [--drop-after-check]
// - Reads DATABASE_URL from SSM (the cluster), downloads the backup's files from S3, inserts the
//   documents into <target-database> and recreates the indexes from the manifest.
// - Compares document counts with the manifest and prints PASS or FAIL.
// - Refuses to write into the database the app uses (restoring over live data is a manual,
//   deliberate decision, not something a script should do by default).
// - --drop-after-check deletes <target-database> again (used for the restore test).
import mongodb from "mongodb"; // CommonJS package: named ESM imports of EJSON fail
const { MongoClient, EJSON } = mongodb;
import { S3Client, GetObjectCommand } from "@aws-sdk/client-s3";
import { SSMClient, GetParameterCommand } from "@aws-sdk/client-ssm";
import { gunzipSync } from "node:zlib";

const [day, target, flag] = process.argv.slice(2);
const region = process.env.AWS_REGION || "ap-south-1";
const bucket = process.env.BUCKET;
if (!day || !target || !bucket) {
  console.error("Usage: BUCKET=<bucket> node ops/db-restore.mjs <YYYY-MM-DD> <target-database> [--drop-after-check]");
  process.exit(2);
}
const s3 = new S3Client({ region });
const ssm = new SSMClient({ region });
const get = async (key) => {
  const r = await s3.send(new GetObjectCommand({ Bucket: bucket, Key: key }));
  return Buffer.from(await r.Body.transformToByteArray());
};

const url = (await ssm.send(new GetParameterCommand({ Name: "/zerodown/prod/DATABASE_URL", WithDecryption: true }))).Parameter.Value;
const manifest = JSON.parse((await get(`db-backups/${day}/manifest.json`)).toString());
if (target === manifest.database) {
  console.error(`Refusing to restore into "${target}", the database the app uses. Pick another name.`);
  process.exit(2);
}
const client = new MongoClient(url, { serverSelectionTimeoutMS: 15000, appName: "zerodown-restore" });
await client.connect();
let ok = true;
try {
  const db = client.db(target);
  if ((await db.listCollections({}, { nameOnly: true }).toArray()).length > 0) {
    throw new Error(`Target database "${target}" is not empty; refusing to mix data.`);
  }
  for (const [name, info] of Object.entries(manifest.collections)) {
    const text = gunzipSync(await get(`db-backups/${day}/${name}.ndjson.gz`)).toString();
    const docs = text.split("\n").filter(Boolean).map((l) => EJSON.parse(l, { relaxed: false }));
    const col = db.collection(name);
    if (docs.length) await col.insertMany(docs, { ordered: true });
    for (const ix of info.indexes.filter((i) => i.name !== "_id_")) {
      const { key, name: ixName, v, ns, ...options } = ix;
      await col.createIndex(key, { name: ixName, ...options });
    }
    const count = await col.countDocuments();
    const pass = count === info.documents;
    ok &&= pass;
    console.log(`${pass ? "PASS" : "FAIL"} ${name}: ${count}/${info.documents} documents, ${info.indexes.length} indexes`);
  }
  console.log(ok ? `Restore of ${manifest.database} (${day}) into ${target}: PASS` : "Restore: FAIL");
} finally {
  if (flag === "--drop-after-check") {
    await client.db(target).dropDatabase();
    console.log(`Dropped test database ${target}`);
  }
  await client.close();
}
process.exit(ok ? 0 : 1);
