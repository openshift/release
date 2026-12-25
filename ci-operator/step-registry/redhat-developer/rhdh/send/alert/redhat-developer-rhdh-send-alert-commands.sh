#!/bin/bash

set -o errexit
set -o nounset
set -o pipefail

# The alert is written in TypeScript (RHDH ADR-008) and run by the Node.js of the rhdh-e2e-runner
# image, which strips the types natively. ci-operator runs this script without a file extension, so
# the TypeScript is written to a .mts file first.
script_dir=$(mktemp -d)
cat > "${script_dir}/send-alert.mts" <<'TYPESCRIPT'
import { existsSync, readFileSync } from "node:fs";
import { gunzipSync } from "node:zlib";

const GCSWEB_BASE_URL = "https://gcs.ci.openshift.org/gcs";
const GCS_API_URL = "https://storage.googleapis.com/storage/v1/b";
const GCS_DOWNLOAD_URL = "https://storage.googleapis.com";
const PROW_BASE_URL = "https://prow.ci.openshift.org/view/gs/test-platform-results-public";
const DEFAULT_BUCKET = "test-platform-results-public";
const ALERT_MENTION = "<@U08UP0REWG1>";
// Failing specs listed per deployment; the rest are summarized in one line.
const MAX_SPECS_PER_DEPLOYMENT = 15;
// The history is optional: when it is not ready in time, the alert is sent without it.
const HISTORY_TIMEOUT_MS = 120_000;
// Earlier runs scanned per history run, as aborted, unfinished and unreadable runs are skipped.
const CANDIDATES_PER_HISTORY_RUN = 3;

type Mode = "send" | "dry-run";

export type Cell = "pass" | "fail" | "notDeployed" | "noResults" | "notRun";

const CELLS: Cell[] = ["pass", "fail", "notDeployed", "noResults", "notRun"];
const CELL_ICONS: Record<Cell, string> = {
  pass: "🟢",
  fail: "🔴",
  notDeployed: "⛔",
  noResults: "🏗️",
  notRun: "⚪",
};
const CELL_LEGEND: Record<Cell, string> = {
  pass: "passed",
  fail: "failed",
  notDeployed: "not deployed",
  noResults: "no results (infra)",
  notRun: "not run",
};

export interface Deployment {
  label: string;
  failedToDeploy: boolean;
  testFailed: boolean;
  // False when the tests of a deployed instance left no result, e.g. because the step crashed.
  testResultKnown: boolean;
  failedCount: string;
}

// Result of one run as reported by the RHDH pipeline in the STATUS_*.txt files. A run without the
// files (null) produced no results, e.g. because the cluster was not provisioned.
export interface RunStatus {
  deployments: Deployment[];
  overallResult: string;
}

export type SpecStatus = "pass" | "fail" | "skipped";

export interface SpecResult {
  name: string;
  status: SpecStatus;
  seconds: number;
}

export type JunitResults = Map<string, SpecResult>;

export interface SpecHistory {
  name: string;
  seconds: number;
  cells: Cell[];
}

// Cells are ordered newest to oldest; the first cell is the current run.
export interface History {
  job: Cell[];
  deployments: Map<string, Cell[]>;
  specs: Map<string, SpecHistory[]>;
}

export interface AlertInput {
  jobName: string;
  jobUrl: string;
  status: RunStatus;
  artifactsUrls: string[];
  topArtifactsUrl: string;
  history: History | null;
}

const env = (name: string): string => process.env[name] ?? "";

const warn = (message: string): void => {
  console.error(`Warning: ${message}`);
};

// --- Status and results parsing ---

// Lines of a status file, like `mapfile -t`: a trailing newline does not add an empty line.
export function parseLines(text: string | null): string[] {
  if (text === null || text === "") {
    return [];
  }
  const lines = text.replace(/\r/g, "").split("\n");
  if (lines[lines.length - 1] === "") {
    lines.pop();
  }
  return lines;
}

export function parseStatus(files: {
  namespaces: string | null;
  failedToDeploy: string | null;
  testFailed: string | null;
  numberOfTestFailed: string | null;
  overallResult: string | null;
}): RunStatus {
  const failedToDeploy = parseLines(files.failedToDeploy);
  const testFailed = parseLines(files.testFailed);
  const numberOfTestFailed = parseLines(files.numberOfTestFailed);
  return {
    deployments: parseLines(files.namespaces).map((label, i) => ({
      label,
      failedToDeploy: failedToDeploy[i] === "true",
      testFailed: testFailed[i] === "true",
      testResultKnown: (testFailed[i] ?? "") !== "",
      failedCount: numberOfTestFailed[i] ?? "",
    })),
    overallResult: files.overallResult === null ? "1" : files.overallResult.trim(),
  };
}

function findDeployment(status: RunStatus, label: string): Deployment | undefined {
  // A label reported more than once was re-marked; the last entry wins.
  return status.deployments.filter((d) => d.label === label).pop();
}

// Like the alert itself, the job result follows OVERALL_RESULT.
export function jobCell(status: RunStatus | null): Cell {
  if (status === null || status.deployments.length === 0) {
    return "noResults";
  }
  if (status.overallResult === "0") {
    return "pass";
  }
  return status.deployments.some((d) => d.failedToDeploy) ? "notDeployed" : "fail";
}

export function deploymentCell(status: RunStatus | null, label: string): Cell {
  if (status === null || status.deployments.length === 0) {
    return "noResults";
  }
  const deployment = findDeployment(status, label);
  if (!deployment) {
    return "notRun";
  }
  if (deployment.failedToDeploy) {
    return "notDeployed";
  }
  if (!deployment.testResultKnown) {
    return "noResults";
  }
  return deployment.testFailed ? "fail" : "pass";
}

export function specCell(
  status: RunStatus | null,
  label: string,
  junit: JunitResults | null,
  spec: string,
): Cell {
  const cell = deploymentCell(status, label);
  if (cell === "noResults" || cell === "notRun" || cell === "notDeployed") {
    return cell;
  }
  // Deployed, but the tests left no report, e.g. because the step timed out.
  if (junit === null) {
    return "noResults";
  }
  const result = junit.get(spec);
  if (!result || result.status === "skipped") {
    return "notRun";
  }
  return result.status;
}

function decodeXml(value: string): string {
  return value
    .replace(/&lt;/g, "<")
    .replace(/&gt;/g, ">")
    .replace(/&quot;/g, '"')
    .replace(/&apos;/g, "'")
    .replace(/&amp;/g, "&");
}

// Pass/fail per spec file from the Playwright JUnit report, in which every spec file of a
// Playwright project is one <testsuite>. A spec run by several projects is merged.
export function parseJunit(xml: string): JunitResults {
  const results: JunitResults = new Map();
  // Test output is kept in CDATA sections, which could contain text looking like a <testsuite>.
  const markup = xml.replace(/<!\[CDATA\[[\s\S]*?\]\]>/g, "");
  for (const match of markup.matchAll(/<testsuite\s([^>]*)>/g)) {
    const attributes: Record<string, string> = {};
    for (const attribute of match[1].matchAll(/([\w:-]+)="([^"]*)"/g)) {
      attributes[attribute[1]] = decodeXml(attribute[2]);
    }
    const name = attributes.name;
    if (!name) {
      continue;
    }
    const number = (key: string): number => Number(attributes[key] ?? 0) || 0;
    const status: SpecStatus =
      number("failures") + number("errors") > 0
        ? "fail"
        : number("tests") > 0 && number("skipped") >= number("tests")
          ? "skipped"
          : "pass";
    const previous = results.get(name);
    if (!previous) {
      results.set(name, { name, status, seconds: number("time") });
      continue;
    }
    const rank: Record<SpecStatus, number> = { skipped: 0, pass: 1, fail: 2 };
    results.set(name, {
      name,
      status: rank[status] > rank[previous.status] ? status : previous.status,
      seconds: previous.seconds + number("time"),
    });
  }
  return results;
}

// --- Message ---

export function formatDuration(seconds: number): string {
  const ms = Math.round(seconds * 1000);
  if (ms < 1000) {
    return `${ms}ms`;
  }
  const mins = Math.floor(ms / 60000);
  const secs = ((ms % 60000) / 1000).toFixed(1);
  return mins > 0 ? `${mins}m ${secs}s` : `${secs}s`;
}

const strip = (cells: Cell[]): string => cells.map((cell) => CELL_ICONS[cell]).join("");

const passRate = (cells: Cell[]): number => {
  const passed = cells.filter((cell) => cell === "pass").length;
  const failed = cells.filter((cell) => cell === "fail").length;
  return passed + failed > 0 ? passed / (passed + failed) : 1;
};

function historyLine(cells: Cell[]): string {
  const runs = cells.length === 1 ? "run" : "runs";
  return `Last ${cells.length} ${runs} (newest → oldest): ${strip(cells)}`;
}

function legendLine(used: Set<Cell>): string {
  return CELLS.filter((cell) => used.has(cell))
    .map((cell) => `${CELL_ICONS[cell]} ${CELL_LEGEND[cell]}`)
    .join(" · ");
}

// The original alert, extended with the history: on one line for a passed run, as a history line,
// per-deployment strips, failing specs and a legend for a failed run.
export function buildMessage(input: AlertInput): { text: string; fineGrained: boolean } {
  const { jobName, jobUrl, status, history } = input;
  const logs = `📜 <${jobUrl}|logs>`;
  const used = new Set<Cell>();
  const use = (cells: Cell[]): string => {
    cells.forEach((cell) => used.add(cell));
    return strip(cells);
  };

  if (status.deployments.length === 0) {
    const lines = [`:failed: \`${jobName}\`, ${logs}, 📦 <${input.topArtifactsUrl}|artifacts>, ${ALERT_MENTION}.`];
    if (history) {
      use(history.job);
      lines.push(historyLine(history.job), legendLine(used));
    }
    return { text: lines.join("\n"), fineGrained: false };
  }

  if (status.overallResult === "0") {
    const suffix = history ? ` ${historyLine(history.job)}` : "";
    return { text: `:done-circle-check: \`${jobName}\`, ${logs}.${suffix}`, fineGrained: true };
  }

  const lines = [`:failed: \`${jobName}\`, ${logs}, ${ALERT_MENTION}.`];
  if (history) {
    use(history.job);
    lines.push(historyLine(history.job));
  }
  const labelWidth = Math.max(...status.deployments.map((d) => d.label.length));
  status.deployments.forEach((deployment, i) => {
    const artifacts = input.artifactsUrls[i];
    const cells = history?.deployments.get(deployment.label);
    const label = cells ? deployment.label.padEnd(labelWidth) : deployment.label;
    let line = `• \`${label}\` `;
    if (cells) {
      line += `${use(cells)} `;
    }
    if (deployment.failedToDeploy) {
      line += ":circleci-fail: failed to deploy, ";
    } else {
      line += ":deployments: deployed, ";
      line += deployment.testFailed
        ? `:circleci-fail: ${deployment.failedCount} tests failed, `
        : ":circleci-pass: tests passed, ";
      line += `:playwright: <${artifacts}/index.html|Playwright>, `;
    }
    line += `📦 <${artifacts}|artifacts>.`;
    lines.push(line);

    const specs = history?.specs.get(deployment.label) ?? [];
    const shown = specs.slice(0, MAX_SPECS_PER_DEPLOYMENT);
    const specLabel = (spec: SpecHistory): string => `${spec.name} (${formatDuration(spec.seconds)})`;
    const specWidth = Math.max(0, ...shown.map((spec) => specLabel(spec).length));
    for (const spec of shown) {
      lines.push(`    ◦ \`${specLabel(spec).padEnd(specWidth)}\` ${use(spec.cells)}`);
    }
    if (specs.length > shown.length) {
      lines.push(`    ◦ … and ${specs.length - shown.length} more failing specs`);
    }
  });
  if (used.size > 0) {
    lines.push(legendLine(used));
  }
  return { text: lines.join("\n"), fineGrained: true };
}

// --- GCS ---

// Fetch the body with a timeout, retrying transport errors, including a body cut off in transit,
// and transient HTTP errors. Returns null when every attempt failed without a complete response.
async function fetchWithRetry(
  url: string,
  retries = 2,
  timeoutMs = 20_000,
): Promise<{ status: number; body: string } | null> {
  for (let attempt = 0; attempt <= retries; attempt++) {
    try {
      const response = await fetch(url, { signal: AbortSignal.timeout(timeoutMs) });
      const body = await response.text();
      if (![429, 500, 502, 503, 504].includes(response.status) || attempt === retries) {
        return { status: response.status, body };
      }
    } catch (error) {
      if (attempt === retries) {
        warn(`fetching ${url} failed: ${error}`);
        return null;
      }
    }
    await new Promise((resolve) => setTimeout(resolve, 2000));
  }
  return null;
}

// Text of a GCS object, null when it does not exist. Other failures throw.
async function fetchObject(bucket: string, path: string): Promise<string | null> {
  const url = `${GCS_DOWNLOAD_URL}/${bucket}/${path}`;
  const response = await fetchWithRetry(url);
  if (response === null) {
    throw new Error(`no response from ${url}`);
  }
  if (response.status === 404) {
    return null;
  }
  if (response.status !== 200) {
    throw new Error(`HTTP ${response.status} from ${url}`);
  }
  return response.body;
}

async function listObjects(
  bucket: string,
  params: Record<string, string>,
): Promise<{ prefixes: string[]; nextPageToken: string }> {
  const query = new URLSearchParams({ ...params, fields: "prefixes,nextPageToken" });
  const url = `${GCS_API_URL}/${bucket}/o?${query}`;
  const response = await fetchWithRetry(url);
  if (response === null || response.status !== 200) {
    throw new Error(`listing ${url} failed: ${response ? `HTTP ${response.status}` : "no response"}`);
  }
  const body = JSON.parse(response.body) as { prefixes?: string[]; nextPageToken?: string };
  return { prefixes: body.prefixes ?? [], nextPageToken: body.nextPageToken ?? "" };
}

async function mapLimit<T, R>(items: T[], limit: number, fn: (item: T) => Promise<R>): Promise<R[]> {
  const results: R[] = new Array(items.length);
  let next = 0;
  const worker = async (): Promise<void> => {
    while (next < items.length) {
      const index = next++;
      results[index] = await fn(items[index]);
    }
  };
  await Promise.all(Array.from({ length: Math.min(limit, items.length) }, worker));
  return results;
}

// --- Artifacts links ---

// Path of the job directory inside the artifacts bucket, e.g. "logs/<job>/<build>" or
// "pr-logs/pull/<org>_<repo>/<pr>/<job>/<build>".
function artifactsJobPath(): string {
  if (env("PULL_NUMBER")) {
    return `pr-logs/pull/${env("REPO_OWNER")}_${env("REPO_NAME")}/${env("PULL_NUMBER")}/${env("JOB_NAME")}/${env("BUILD_ID")}`;
  }
  return `logs/${env("JOB_NAME")}/${env("BUILD_ID")}`;
}

// Bucket the job uploads its artifacts to. Prow reports it in JOB_SPEC; fall back to the public
// test results bucket when a job spec without decoration configuration is provided.
function artifactsBucket(): string {
  try {
    const spec = JSON.parse(env("JOB_SPEC") || "{}") as {
      decoration_config?: { gcs_configuration?: { bucket?: string } };
    };
    return spec.decoration_config?.gcs_configuration?.bucket || DEFAULT_BUCKET;
  } catch {
    return DEFAULT_BUCKET;
  }
}

function jobUrl(): string {
  return `${PROW_BASE_URL}/${artifactsJobPath()}`;
}

// ci-operator names the per-test artifacts directory after the `steps.test` ref, not after the
// job, and several jobs share one ref (OSD variants, per-OCP-version variants, ARM64 variants).
// The job cannot reveal that name, but the bucket can: RHDH publishes the results of every
// attempted deployment under <test step directory>/artifacts/<label>, where <label> is the value
// reported in STATUS_DEPLOYMENT_NAMESPACE.
async function testArtifactsPathFromBucket(jobPath: string, bucket: string, label: string): Promise<string> {
  const testPath = `${jobPath}/artifacts/${env("JOB_NAME_SAFE")}`;
  const labelSuffix = `/artifacts/${label}/`;
  let pageToken = "";

  // The gather steps publish thousands of objects before the test step directory, so start the
  // scan at the first RHDH step directory and use the deployment label as the delimiter. Objects
  // without the delimiter still consume a page, so follow the page tokens; the cap (50 pages of
  // 1000 objects) keeps the alert step short if the listing never yields a match.
  for (let page = 0; page < 50; page++) {
    let listing: { prefixes: string[]; nextPageToken: string };
    try {
      listing = await listObjects(bucket, {
        prefix: `${testPath}/`,
        startOffset: `${testPath}/redhat-developer-rhdh-`,
        delimiter: labelSuffix,
        ...(pageToken ? { pageToken } : {}),
      });
    } catch {
      warn(`listing the artifacts of ${label} in ${bucket} failed.`);
      return "";
    }
    // Ignore steps that publish per-deployment artifacts after the test, such as a reporting step.
    const labelPath = listing.prefixes.find(
      (prefix) => !/\/artifacts\/[^/]+\/redhat-developer-rhdh-send-[^/]+\/artifacts\//.test(prefix),
    );
    if (labelPath) {
      const stepDir = labelPath.slice(0, -labelSuffix.length);
      console.error(`Resolved the test step directory for ${label} from the bucket: ${stepDir}`);
      return stepDir;
    }
    pageToken = listing.nextPageToken;
    if (!pageToken) {
      break;
    }
  }
  warn(`could not resolve the test step directory for ${label} from the bucket.`);
  return "";
}

// Path of the test step artifacts derived from the job name, used when the bucket lookup does not
// return a directory. ci-operator takes the second component from the `steps.test` ref, so jobs
// that do not follow the naming convention need an explicit mapping here.
export function testArtifactsPathFromJobName(jobPath: string, jobNameSafe: string): string {
  const suiteName = jobNameSafe.replace(/^e2e-/, "");
  let stepRef = `redhat-developer-rhdh-${suiteName}`; // e.g. "redhat-developer-rhdh-aks-helm-nightly"

  if (/^e2e-osd-gcp/.test(jobNameSafe)) {
    stepRef = "redhat-developer-rhdh-osd-gcp-helm-nightly";
  } else if (/^e2e-ocp-v.*helm.*-nightly/.test(jobNameSafe)) {
    stepRef = "redhat-developer-rhdh-ocp-helm-nightly";
  } else if (jobNameSafe === "e2e-ocp-helm-localization-nightly") {
    stepRef = "redhat-developer-rhdh-ocp-helm-nightly";
  } else if (jobNameSafe === "e2e-ocp-disconnected-helm-nightly") {
    stepRef = "redhat-developer-rhdh-ocp-helm-disconnected-nightly";
  } else if (jobNameSafe === "e2e-ocp-disconnected-operator-nightly") {
    stepRef = "redhat-developer-rhdh-ocp-operator-disconnected-nightly";
  } else if (/arm64.*-nightly/.test(jobNameSafe)) {
    // ARM64 jobs reuse the amd64 test refs, so drop the -arm64 suffix.
    stepRef = stepRef.replace(/-arm64/g, "");
  }
  return `${jobPath}/artifacts/${jobNameSafe}/${stepRef}`;
}

// Bucket path of the test step directory of the current run for a deployment label.
async function testArtifactsPath(label: string): Promise<string> {
  const jobPath = artifactsJobPath();
  let testPath = "";
  if (env("JOB_NAME_SAFE")) {
    testPath = await testArtifactsPathFromBucket(jobPath, artifactsBucket(), label);
  }
  // Fall back to the job name convention when the lookup is not possible or found nothing.
  return testPath || testArtifactsPathFromJobName(jobPath, env("JOB_NAME_SAFE"));
}

const gcswebUrl = (path: string): string => `${GCSWEB_BASE_URL}/${artifactsBucket()}/${path}`;

// --- History ---

// Periodic job whose earlier runs make up the history. Rehearsals of a nightly report the history
// of the nightly itself.
export function periodicJobName(jobName: string): string {
  const name = jobName.replace(/^rehearse-\d+-/, "");
  return name.startsWith("periodic-") ? name : "";
}

interface EarlierRun {
  status: RunStatus | null;
  stepPath: string;
}

async function readReporting(bucket: string, stepPath: string): Promise<RunStatus | null> {
  const reporting = `${stepPath}/artifacts/reporting`;
  const namespaces = await fetchObject(bucket, `${reporting}/STATUS_DEPLOYMENT_NAMESPACE.txt`);
  if (namespaces === null) {
    return null;
  }
  const [failedToDeploy, testFailed, overallResult] = await Promise.all(
    ["STATUS_FAILED_TO_DEPLOY.txt", "STATUS_TEST_FAILED.txt", "OVERALL_RESULT.txt"].map((file) =>
      fetchObject(bucket, `${reporting}/${file}`),
    ),
  );
  return parseStatus({ namespaces, failedToDeploy, testFailed, numberOfTestFailed: null, overallResult });
}

// Status of an earlier run, or null when the run is skipped: still running, aborted, or unreadable.
async function loadEarlierRun(
  bucket: string,
  runPath: string,
  jobNameSafe: string,
  stepRef: string,
): Promise<EarlierRun | null> {
  try {
    return await readEarlierRun(bucket, runPath, jobNameSafe, stepRef);
  } catch (error) {
    warn(`skipping ${runPath} in the history: ${error}`);
    return null;
  }
}

async function readEarlierRun(
  bucket: string,
  runPath: string,
  jobNameSafe: string,
  stepRef: string,
): Promise<EarlierRun | null> {
  const finished = await fetchObject(bucket, `${runPath}/finished.json`);
  if (finished === null) {
    return null;
  }
  const { result } = JSON.parse(finished) as { result?: string };
  if (result === "ABORTED") {
    return null;
  }

  const testPath = `${runPath}/artifacts/${jobNameSafe}`;
  let stepPath = `${testPath}/${stepRef}`;
  let status = await readReporting(bucket, stepPath);
  if (status === null) {
    // The test ref may have been renamed since that run; look for another RHDH step with results.
    const { prefixes } = await listObjects(bucket, { prefix: `${testPath}/`, delimiter: "/" });
    for (const prefix of prefixes) {
      const step = prefix.slice(testPath.length + 1, -1);
      if (step === stepRef || !step.startsWith("redhat-developer-rhdh-") || step.includes("-send-")) {
        continue;
      }
      status = await readReporting(bucket, `${testPath}/${step}`);
      if (status !== null) {
        stepPath = `${testPath}/${step}`;
        break;
      }
    }
  }
  return { status, stepPath };
}

// JUnit results of a deployment, null when the run left none or they cannot be read.
async function readJunit(bucket: string, stepPath: string, label: string): Promise<JunitResults | null> {
  try {
    const xml = await fetchObject(bucket, `${stepPath}/artifacts/${label}/junit-results.xml`);
    return xml === null ? null : parseJunit(xml);
  } catch (error) {
    warn(`reading the JUnit results of ${label} in ${stepPath} failed: ${error}`);
    return null;
  }
}

// JUnit results of the current run, saved by the test step to SHARED_DIR (gzipped since 2.1), or
// read from the bucket.
async function readCurrentJunit(bucket: string, stepPath: string, label: string): Promise<JunitResults | null> {
  const sharedDir = env("SHARED_DIR");
  const gzipped = `${sharedDir}/junit-results-${label}.xml.gz`;
  const plain = `${sharedDir}/junit-results-${label}.xml`;
  try {
    if (sharedDir && existsSync(gzipped)) {
      return parseJunit(gunzipSync(readFileSync(gzipped)).toString("utf8"));
    }
    if (sharedDir && existsSync(plain)) {
      return parseJunit(readFileSync(plain, "utf8"));
    }
  } catch (error) {
    warn(`reading the JUnit results of ${label} from SHARED_DIR failed, reading them from the bucket: ${error}`);
  }
  return readJunit(bucket, stepPath, label);
}

export async function buildHistory(options: {
  bucket: string;
  periodicJob: string;
  buildId: string;
  jobNameSafe: string;
  current: RunStatus;
  // Test step directory of the current run per deployment label, and for a run without deployments.
  currentStepPaths: Map<string, string>;
  defaultStepPath: string;
  runs: number;
}): Promise<History> {
  const { bucket, periodicJob, buildId, jobNameSafe, current, currentStepPaths, defaultStepPath, runs } = options;
  const stepPathOf = (label: string): string => currentStepPaths.get(label) ?? defaultStepPath;
  const stepRef = (currentStepPaths.values().next().value ?? defaultStepPath).split("/").pop() ?? "";

  // Earlier runs, newest first. Prow build IDs grow over time across all jobs, so rehearsals and
  // local dry runs of an older build also see only the runs before them.
  const ids: string[] = [];
  let pageToken = "";
  for (let page = 0; page < 10; page++) {
    const listing = await listObjects(bucket, {
      prefix: `logs/${periodicJob}/`,
      delimiter: "/",
      ...(pageToken ? { pageToken } : {}),
    });
    for (const prefix of listing.prefixes) {
      const id = prefix.match(/\/(\d+)\/$/)?.[1];
      if (id && (!/^\d+$/.test(buildId) || BigInt(id) < BigInt(buildId))) {
        ids.push(id);
      }
    }
    pageToken = listing.nextPageToken;
    if (!pageToken) {
      break;
    }
  }
  if (pageToken) {
    warn(`listing the runs of ${periodicJob} stopped after 10 pages, the history may miss recent runs.`);
  }
  ids.sort((a, b) => (BigInt(b) > BigInt(a) ? 1 : BigInt(b) < BigInt(a) ? -1 : 0));

  const earlier: EarlierRun[] = [];
  const candidates = ids.slice(0, runs * CANDIDATES_PER_HISTORY_RUN);
  for (let start = 0; start < candidates.length && earlier.length < runs - 1; start += 4) {
    const batch = await mapLimit(candidates.slice(start, start + 4), 4, (id) =>
      loadEarlierRun(bucket, `logs/${periodicJob}/${id}`, jobNameSafe, stepRef),
    );
    for (const run of batch) {
      if (run !== null && earlier.length < runs - 1) {
        earlier.push(run);
      }
    }
  }
  const statuses = [current, ...earlier.map((run) => run.status)];

  const deployments = new Map<string, Cell[]>();
  for (const { label } of current.deployments) {
    deployments.set(label, statuses.map((status) => deploymentCell(status, label)));
  }

  const specs = new Map<string, SpecHistory[]>();
  const failingLabels = [
    ...new Set(current.deployments.filter((d) => d.testFailed && !d.failedToDeploy).map((d) => d.label)),
  ];
  for (const label of failingLabels) {
    const currentJunit = await readCurrentJunit(bucket, stepPathOf(label), label);
    if (currentJunit === null) {
      warn(`no JUnit results of ${label} in the current run, the failing specs are not listed.`);
      continue;
    }
    const earlierJunit = await mapLimit(earlier, 4, (run) =>
      deploymentCell(run.status, label) === "pass" || deploymentCell(run.status, label) === "fail"
        ? readJunit(bucket, run.stepPath, label)
        : Promise.resolve(null),
    );
    const failing = [...currentJunit.values()]
      .filter((spec) => spec.status === "fail")
      .map((spec) => ({
        name: spec.name,
        seconds: spec.seconds,
        cells: [
          specCell(current, label, currentJunit, spec.name),
          ...earlier.map((run, i) => specCell(run.status, label, earlierJunit[i], spec.name)),
        ],
      }))
      .sort((a, b) => passRate(a.cells) - passRate(b.cells) || a.name.localeCompare(b.name));
    specs.set(label, failing);
  }

  return { job: statuses.map(jobCell), deployments, specs };
}

async function withTimeout<T>(promise: Promise<T>, ms: number): Promise<T> {
  let timer: NodeJS.Timeout | undefined;
  const timeout = new Promise<never>((_, reject) => {
    timer = setTimeout(() => reject(new Error(`timed out after ${ms / 1000}s`)), ms);
  });
  try {
    return await Promise.race([promise, timeout]);
  } finally {
    clearTimeout(timer);
  }
}

// --- Slack ---

// Webhook the alert is sent to, loaded only when the alert is actually sent.
function loadSlackWebhookUrl(): string {
  let webhookFile = "/tmp/secrets/SLACK_ALERTS_WEBHOOK_URL";
  const release = env("JOB_NAME").match(/release-([0-9]+\.[0-9]+)/);
  if (release) {
    const versionedFile = `/tmp/secrets/SLACK_ALERTS_WEBHOOK_URL_${release[1].replace(/\./g, "_")}`;
    if (existsSync(versionedFile)) {
      console.log(`Using release-specific webhook URL from ${versionedFile}`);
      webhookFile = versionedFile;
    } else {
      console.log(`Versioned webhook file ${versionedFile} not found, falling back to default.`);
    }
  }
  return readFileSync(webhookFile, "utf8").trim();
}

function readSharedFile(name: string): string | null {
  const path = `${env("SHARED_DIR")}/${name}`;
  if (existsSync(path)) {
    console.log(`Reading ${path}`);
    return readFileSync(path, "utf8");
  }
  console.error(`Notice: ${path} not found.`);
  return null;
}

function historyRuns(): number {
  const value = env("SEND_ALERT_HISTORY_RUNS");
  const runs = value === "" ? 7 : Number(value);
  if (!Number.isInteger(runs) || runs < 0) {
    warn(`SEND_ALERT_HISTORY_RUNS="${value}" is not a number of runs, sending the alert without the history.`);
    return 0;
  }
  return runs > 1 ? runs : 0;
}

export async function main(): Promise<number> {
  if (env("MULTISTAGE_PARAM_OVERRIDE_SKIP_SEND_ALERT") === "true") {
    console.log("SKIP_SEND_ALERT override is set to true, skipping alert.");
    return 0;
  }

  // Mode of this run: "send" for the nightly, "dry-run" for a rehearsal or a local test, in which
  // the artifacts links are resolved and the alert text is logged but nothing is sent to Slack.
  let mode: Mode = "send";
  if (env("SEND_ALERT_DRY_RUN") === "true") {
    mode = "dry-run";
    console.log("SEND_ALERT_DRY_RUN is set to true, running in dry-run mode.");
  } else if (env("JOB_TYPE") !== "periodic") {
    // Rehearsals are presubmits named "rehearse-<pr>-<job>"; they exercise this step so that its
    // links and message can be checked before a nightly runs.
    if (/^rehearse-[0-9]+-/.test(env("JOB_NAME"))) {
      mode = "dry-run";
      console.log("This job is a rehearsal, running in dry-run mode.");
    } else {
      console.log("This job is not a nightly job, skipping alert.");
      return 0;
    }
  }

  console.log(`Reading status from ${env("SHARED_DIR")}`);
  const namespaces = readSharedFile("STATUS_DEPLOYMENT_NAMESPACE.txt");
  const failedToDeploy = readSharedFile("STATUS_FAILED_TO_DEPLOY.txt");
  const testFailed = readSharedFile("STATUS_TEST_FAILED.txt");
  const numberOfTestFailed = readSharedFile("STATUS_NUMBER_OF_TEST_FAILED.txt");
  const overallResult = readSharedFile("OVERALL_RESULT.txt");
  if (overallResult === null) {
    console.error("Notice: setting OVERALL_RESULT to 1.");
  }
  const status = parseStatus({ namespaces, failedToDeploy, testFailed, numberOfTestFailed, overallResult });

  const bucket = artifactsBucket();
  const stepPaths = await Promise.all(status.deployments.map((d) => testArtifactsPath(d.label)));
  const artifactsUrls = status.deployments.map((d, i) => gcswebUrl(`${stepPaths[i]}/artifacts/${d.label}`));
  const topStepPath = testArtifactsPathFromJobName(artifactsJobPath(), env("JOB_NAME_SAFE"));
  const topArtifactsUrl = `${gcswebUrl(topStepPath)}/artifacts/`;

  // Dry runs log the artifacts links the alert would use.
  if (mode === "dry-run") {
    if (artifactsUrls.length === 0) {
      console.log(`Test step artifacts: ${topArtifactsUrl}`);
    }
    for (const url of artifactsUrls) {
      console.log(`Test step artifacts: ${url}`);
    }
  }

  let history: History | null = null;
  const runs = historyRuns();
  const periodicJob = periodicJobName(env("JOB_NAME"));
  if (runs > 0 && periodicJob) {
    console.log(`Building the history of the last ${runs} runs of ${periodicJob}`);
    try {
      history = await withTimeout(
        buildHistory({
          bucket,
          periodicJob,
          buildId: env("BUILD_ID"),
          jobNameSafe: env("JOB_NAME_SAFE"),
          current: status,
          currentStepPaths: new Map(status.deployments.map((d, i) => [d.label, stepPaths[i]])),
          defaultStepPath: topStepPath,
          runs,
        }),
        HISTORY_TIMEOUT_MS,
      );
    } catch (error) {
      warn(`building the history failed, sending the alert without it: ${error}`);
    }
  }

  console.log("Getting Slack alert message");
  const { text, fineGrained } = buildMessage({
    jobName: env("JOB_NAME"),
    jobUrl: jobUrl(),
    status,
    artifactsUrls,
    topArtifactsUrl,
    history,
  });

  const separator = "===================================================";
  if (mode === "dry-run") {
    console.log("Dry run: not sending the alert. The message would be:");
    console.log(`${separator}\n${text}\n${separator}`);
    return 0;
  }

  const webhookUrl = loadSlackWebhookUrl();
  console.log("Sending Slack notification with the following text:");
  console.log(`${separator}\n${text}\n${separator}`);
  try {
    const response = await fetch(webhookUrl, {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ text }),
      signal: AbortSignal.timeout(30_000),
    });
    if (!response.ok) {
      throw new Error(`HTTP ${response.status}`);
    }
    console.log("Alert message successfully sent to Slack.");
  } catch (error) {
    // Only the error name: a malformed webhook URL would be echoed in the message.
    const reason =
      error instanceof Error && error.message.startsWith("HTTP ") ? error.message : String((error as Error)?.name);
    console.log(`Failed to send alert message to Slack, error: ${reason}`);
    return 1;
  }

  if (!fineGrained) {
    console.log("No fine-grained results available.");
    return 1;
  }
  return 0;
}

// import.meta.main needs Node.js 24.3 or later; fail loudly rather than skip the alert silently.
if (import.meta.main === undefined) {
  console.error("Node.js 24.3 or later is required to send the alert.");
  process.exit(1);
}
// Exit once the output is written; requests still pending after the history timeout get 5 seconds.
const exit = (code: number): void => {
  process.exitCode = code;
  setTimeout(() => process.exit(code), 5000).unref();
};
if (import.meta.main) {
  main().then(exit, (error) => {
    console.error(error);
    exit(1);
  });
}
TYPESCRIPT

exec node --disable-warning=ExperimentalWarning "${script_dir}/send-alert.mts"
