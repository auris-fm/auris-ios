// Structural checks on the workflow file itself.
//
// These read the workflow back and assert properties that a shell guard cannot see and
// that a green run does not reveal, because each of the failures below looks exactly
// like success from the outside.
import {readFileSync} from 'node:fs';
import assert from 'node:assert/strict';

const path = new URL('../../.github/workflows/claude-code-review.yml', import.meta.url);
const src = readFileSync(path, 'utf8');

// A consumed job header leaves valid YAML that declares one job while the review can
// never run — the failure GitHub reports only as "a workflow file issue".
function jobNames(text) {
  const jobs = text.split(/\njobs:\n/)[1] ?? '';
  return [...jobs.matchAll(/^  ([A-Za-z0-9_-]+):\s*$/gm)].map(m => m[1]);
}

export function check(text) {
  const jobs = jobNames(text);
  assert.deepEqual(jobs, ['claude-review'], `expected exactly one job, got ${jobs.join(', ')}`);

  const body = text.split(/\njobs:\n/)[1];
  assert.match(body, /^    runs-on:/m, 'claude-review has no runs-on');
  assert.match(body, /^    steps:/m, 'claude-review has no steps');

  // Every job that writes a status must declare the permission for it.
  //
  // This is a cross-artifact requirement: it is visible only by relating a step's API call
  // to the job's own permission block, and neither half shows the defect on its own, which
  // is why no shell guard or single-file scan catches it.
  //
  // The failure is a 403 from the statuses call, which throws out of the script's
  // `execFileSync` and fails the step — so the job goes red. That is loud rather than
  // silent. An earlier note here claimed the job stays green with no status; that was a
  // plausible mechanism offered without checking the exit path, which is the exact error
  // this workflow exists to reduce. What the check buys is that the defect is caught
  // before a run at all, rather than by reading a red job's logs.
  // Extracted by OWNING JOB, not by first match. The first `permissions:` block in the
  // file belongs to whichever job appears first, so reading it by position reports the
  // wrong job's block as soon as a second job exists — and the requirement is the
  // relationship between a job and its own permissions, not the presence of a block.
  const jobBlock = text.split(/\n  claude-review:\n/)[1]?.split(/\n  [a-zA-Z0-9_-]+:\s*$/m)[0] ?? '';
  const permissions = jobBlock.split(/\n    permissions:\n/)[1]?.split(/\n    [a-z]/)[0] ?? '';
  // Which shapes write a status: an inline statuses call, or invoking the review-control
  // script's `finish` phase. **Both are needed and neither covers the other** — Android and
  // core call `gh api .../statuses/` inline while iOS and core invoke the script, and I
  // measured this detector against Android's workflow: keying on the script alone silently
  // skipped the file it exists to guard.
  //
  // **Commands, not comments.** An earlier version matched the text anywhere in the job, so
  // commenting out the invocation and removing the permission still demanded `statuses: write`
  // — the guard was satisfied by a call that would never run, which is the shape of the defect
  // it exists to catch. Only lines that would execute count, so a commented `# run:` line is not
  // a writer while a live `run:` line is.
  const commandLines = body.split('\n')
    .filter(line => !/^\s*#/.test(line))
    .join('\n');
  const writesAStatus = /statuses\//.test(commandLines) || /claude-review\.mjs"?\s+finish/.test(commandLines);

  // **The detector must prove it matched.** A text-keyed detector is exactly as strong as
  // the stability of the text it keys on, so a workflow whose invocation is reflowed or
  // renamed would skip the assertion below and report OK — which is how the first version
  // of this check became inert. Failing closed here turns an unmatched pattern into a loud
  // failure rather than a silent pass.
  assert.ok(writesAStatus,
    'the detector did not match: no status-writing job detected, so this check proved nothing');

  assert.match(permissions, /^      statuses: write$/m,
    'the job writes a status but does not declare statuses: write');

  // Within the job, a duplicate `permissions:` key silently overrides, so assert one.
  const blocks = [...jobBlock.matchAll(/^    permissions:/gm)].length;
  assert.equal(blocks, 1, `expected one permissions block in claude-review, found ${blocks}`);
  assert.ok(permissions.includes('contents:'),
    'claude-review declares no permissions block (defaults apply — verify)');


  // The reviewed-head checkout must not leave its own credential in a PR-supplied tree.
  // That flag is a second layer, not the control: the review action rewrites the origin URL
  // with the job token afterwards, so the token is in `.git/config` while the model runs
  // regardless, and the deny rules asserted further down are what cover it. Steps are split
  // at their `name:` lines, then the guard keys on the step's NAME and on the reviewed ref
  // inside it — and BOTH detectors must match, so a rename or a reflow turns into a loud
  // failure rather than a skipped check.
  // Split at every 6-space-indented list item (a `- name:` OR a `- uses:`), so a
  // `- uses:` duplicate checkout starts its own block instead of hiding in the one above.
  // The claude_args prompt body is indented deeper, so its own `- ` bullets don't split.
  const stepBlocks = commandLines.split(/\n(?=      - )/).filter(b => b.startsWith('      - '));
  const nameMatches = stepBlocks.filter(b => /name:\s*Checkout reviewed head\b/.test(b));
  const refMatches = stepBlocks.filter(b => /ref:\s*\$\{\{\s*steps\.review\.outputs\.head\s*\}\}/.test(b));
  assert.ok(nameMatches.length >= 1 && refMatches.length >= 1,
    'reviewed-head checkout step not found — the credential guard matched nothing');
  assert.equal(nameMatches.length, 1, `expected one checkout named "Checkout reviewed head", found ${nameMatches.length}`);
  assert.equal(refMatches.length, 1, `expected one checkout of the reviewed ref, found ${refMatches.length}`);
  // The review model must have no tool that reads arbitrary paths: the action writes the
  // job token into the checkout's `.git/config` (its git-config replaces the remote URL
  // unless credential-helper conditions apply), so a `cat` or a wildcard `Read` can print
  // it. Reads at the pinned head go through `git show`; `.git/**` and `/proc/**` are denied
  // explicitly. Both detectors (allow and deny) must match — a reflow of the claude_args
  // block fails loud instead of skipping the check.
  const claudeArgsBlocks = stepBlocks.filter(b => /--allowedTools\b/.test(b));
  assert.equal(claudeArgsBlocks.length, 1, `expected exactly one allowedTools declaration, found ${claudeArgsBlocks.length}`);
  // The ALLOW list alone: the deny list legitimately names Bash(cat:*), so the cat/Read
  // prohibition is read from the --allowedTools line only.
  const allowLine = claudeArgsBlocks[0].split('\n').find(l => l.includes('--allowedTools'));
  assert.ok(!/Bash\(cat:\s*\*?\)/.test(allowLine),
    'the review model still has Bash(cat:*) allowed — it can print the token the action writes into .git/config');
  // Only `gh pr view` may be allowed: it takes no file argument. Every git shape has been
  // shown to reach a path — `git diff --no-index <path> /dev/null` prints any file, and
  // `git show --output=<path>` writes one the next step runs with the job token.
  const bashAllows = (allowLine.match(/Bash\(([^)]*)\)/g) || []);
  for (const allow of bashAllows) {
    assert.equal(allow, 'Bash(gh pr view:*)',
      `the review model has ${allow} allowed; only Bash(gh pr view:*) takes no file argument`);
  }
  assert.ok(!/Bash\(git[ )]/.test(allowLine), 'the review model has a git Bash allow; every git command can reach a path');
  assert.ok(!/\bRead\(/.test(allowLine),
    'the review model has a Read allow — Read reaches arbitrary paths including .git/**');
  // No Write allow at all. The model needs nothing written, and any write scope in the
  // runner temp dir lets it overwrite claude-review.mjs, which the next step runs with the
  // job token in its environment. Scoping to a subdirectory would be the fallback.
  assert.ok(!/\bWrite\(/.test(allowLine),
    'the review model has a Write allow — the runner temp dir holds claude-review.mjs, which a later step executes with the job token');
  // A Read/Write rule's single leading `/` is relative to the settings root, so a
  // filesystem path needs `//`: `Read(/proc/**)` denies nothing outside the checkout.
  const denyLine = claudeArgsBlocks[0].split('\n').find(l => l.includes('--disallowedTools'));
  assert.ok(Boolean(denyLine), 'the explicit deny list (Read(.git/**), Read(//proc/**), Write(.git/**), Edit(.git/**), Bash(cat:*)) is missing');
  for (const rule of ['Read(.git/**)', 'Read(//proc/**)', 'Write(.git/**)', 'Edit(.git/**)', 'Bash(cat:*)', 'Bash(git show:*)']) {
    assert.ok(denyLine.includes(rule), `the deny list does not contain ${rule}`);
  }
  assert.ok(!/Read\(\/proc\/\*\*\)/.test(denyLine),
    'a single-slash /proc rule denies nothing: it is anchored at the project root, not the filesystem root');
  // git is denied outright, so a prompt that tells the model to use it asks for a
  // command that cannot succeed.
  assert.ok(!/git show/.test(claudeArgsBlocks[0].split('--allowedTools')[0]),
    'the prompt tells the model to use git show, which is denied');
  // The model has no shell to expand a runner variable, so the prompt must name the file
  // with the template form the workflow itself resolves.
  assert.ok(!/\$RUNNER_TEMP/.test(claudeArgsBlocks[0]),
    'the prompt names $RUNNER_TEMP; the model cannot expand it — use ${{ runner.temp }}');
  assert.match(claudeArgsBlocks[0], /\$\{\{ runner\.temp \}\}\/claude-review\.diff/,
    'the prompt does not point the model at the saved diff file');
  // The prompt asks the model to stop if the live head moved, so it has to say how. `gh pr
  // view` is the only allow that reaches the API and reads no file; git is denied, so a
  // prompt that says "check the live head" without naming it asks for the impossible.
  assert.match(claudeArgsBlocks[0], /gh pr view[^\n]*headRefOid/,
    'the prompt does not name `gh pr view --json headRefOid`, so the live-head check it asks for cannot be done with the tools the model has');

  assert.equal(nameMatches[0], refMatches[0],
    'the reviewed ref is checked out by a differently named step — the guard cannot attribute the credential requirement');
  assert.match(nameMatches[0], /^          persist-credentials: false$/m,
    'the reviewed-head checkout does not set persist-credentials: false — the second layer is gone, and the action writes the token into .git/config anyway, so the denies are carrying it alone');
  return true;
}

if (process.argv[1] && import.meta.url === new URL(process.argv[1], 'file:').href) {
  check(src);
  console.log('workflow structure OK');
}
