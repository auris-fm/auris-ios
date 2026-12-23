import {test} from 'node:test';
import assert from 'node:assert/strict';
import {prepare, requested, eligible, trusted, completed, completion, skippedNotice, api} from './claude-review.mjs';
import {mkdtemp, writeFile, chmod, rm} from 'node:fs/promises';
import os from 'node:os';
import path from 'node:path';
const pr = {number: 9, state: 'open', draft: false, user: {login: 'author'},
  head: {sha: 'a'.repeat(40), repo: {full_name: 'owner/repo'}}, base: {sha: 'b'.repeat(40)}};
test('only ready conversion or exact new PR command requests review', () => {
  for (const action of ['opened', 'synchronize', 'reopened']) assert.equal(requested({action}, 'pull_request'), false);
  assert.equal(requested({action: 'ready_for_review'}, 'pull_request'), true);
  for (const body of ['/review please', '@claude', '/review\nextra', ' /review', '/review '] )
    assert.equal(requested({action: 'created', issue: {pull_request: {}}, comment: {body}}, 'issue_comment'), false);
  assert.equal(requested({action: 'created', issue: {pull_request: {}}, comment: {body: '/review'}}, 'issue_comment'), true);
  assert.equal(requested({action: 'edited', issue: {pull_request: {}}, comment: {body: '/review'}}, 'issue_comment'), false);
});
test('draft, closed, fork and dependabot guards', () => {
  assert.equal(eligible(pr, 'owner/repo'), true);
  for (const changed of [{draft: true}, {state: 'closed'}, {head: {...pr.head, repo: null}}, {user: {login: 'dependabot[bot]'}}])
    assert.equal(eligible({...pr, ...changed}, 'owner/repo'), false);
});
test('permission and newest status are load bearing', () => {
  for (const p of ['read', 'triage', 'none']) assert.equal(trusted(p), false);
  for (const p of ['write', 'maintain', 'admin']) assert.equal(trusted(p), true);
  assert.equal(completed([{context: 'Claude review', state: 'error'}, {context: 'Claude review', state: 'success'}]), false);
  assert.equal(completed([{context: 'Claude review', state: 'success'}]), true);
});
test('current permission is checked before PR access; ready pins head; workflow edits skip', async () => {
  const event = {action: 'created', issue: {number: 9, pull_request: {}}, comment: {body: '/review', user: {login: 'reader'}}};
  let calls = [];
  const api = async path => {calls.push(path); if (path.endsWith('/permission')) return {permission: 'read'}; throw Error('Unauthorized PR access');};
  assert.equal((await prepare({event, name: 'issue_comment', repo: 'owner/repo', api})).run, false);
  assert.equal(calls.length, 1);
  const run = async (event, files = [], statuses = []) => prepare({event, name: 'pull_request', repo: 'owner/repo', api: async path =>
    path.includes('/statuses') ? statuses : path.includes('/files') ? files : pr});
  assert.equal((await run({action: 'ready_for_review', pull_request: {...pr, head: {...pr.head, sha: 'old'}}})).run, false);
  const ready = {action: 'ready_for_review', pull_request: pr};
  // prepare() consumes FILENAMES (a --jq projection), not the files payload:
  // the paginated payload carries every file's full patch and overflowed
  // execFileSync's buffer (spawnSync gh ENOBUFS) on a large-diff PR.
  assert.equal((await run(ready, ['.github/scripts/claude-review.mjs'])).run, false);
  assert.equal((await run(ready, [], [{context: 'Claude review', state: 'success'}])).run, false);
  assert.deepEqual(await run(ready), {run: true, number: 9, head: pr.head.sha, base: pr.base.sha});
});

// A declined review request must carry the skip reason on its return, so the caller can
// post it: a declined run records no status and no failure, so without the comment the
// run is indistinguishable from a PR that was never requested for review. This was
// observed live: a `/review` on a draft PR showed a green run that reviewed nothing.
test('every declined review request carries its skip reason as a comment', async () => {
  // `serverPr` is what the PR fetch returns; `event.pull_request` is what the event
  // carried. The stale case needs them to differ, exactly as on a live run.
  const run = async (event, {files = [], statuses = [], permission = 'write', serverPr = pr} = {}) =>
    prepare({event, name: event.action === 'created' ? 'issue_comment' : 'pull_request', repo: 'owner/repo',
      api: async path => path.endsWith('/permission') ? {permission}
        : path.includes('/statuses') ? statuses : path.includes('/files') ? files
        : path.includes('/pulls/') ? serverPr : null});
  const caseList = [
    ['untrusted commenter', {action: 'created', issue: {number: 9, pull_request: {}}, comment: {body: '/review', user: {login: 'reader'}}}, {permission: 'read'}, /`reader`/],
    ['draft', {action: 'ready_for_review', pull_request: pr}, {serverPr: {...pr, draft: true}}, /is a draft/],
    ['closed', {action: 'ready_for_review', pull_request: pr}, {serverPr: {...pr, state: 'closed'}}, /is closed/],
    ['fork', {action: 'ready_for_review', pull_request: pr}, {serverPr: {...pr, head: {...pr.head, repo: null}}}, /from a fork/],
    ['dependabot', {action: 'ready_for_review', pull_request: pr}, {serverPr: {...pr, user: {login: 'dependabot[bot]'}}}, /dependabot/],
    ['stale head', {action: 'ready_for_review', pull_request: {...pr, head: {...pr.head, sha: 'old'}}}, {}, /no longer the PR's head/],
    ['workflow edit', {action: 'ready_for_review', pull_request: pr}, {files: ['.github/scripts/claude-review.mjs']}, /workflow or its script/],
    ['already reviewed', {action: 'ready_for_review', pull_request: pr}, {statuses: [{context: 'Claude review', state: 'success'}]}, /already has a completed review/],
  ];
  for (const [label, event, options, reason] of caseList) {
    const result = await run(event, options);
    assert.equal(result.run, false, `${label} must decline`);
    assert.match(String(result.comment), reason, `${label} must name its own reason`);
    assert.match(String(result.comment), /No review was performed/);
  }
  // A non-request event stays silent: nothing was asked, so nothing is declined.
  const silent = await prepare({event: {action: 'synchronize', pull_request: pr}, name: 'pull_request',
    repo: 'owner/repo', api: async () => null});
  assert.equal(silent.run, false);
  assert.equal(silent.comment, undefined);
});

test('only successful action and model conclusion on the unchanged head records completion', () => {
  assert.equal(completion(pr, pr.head.sha, 'success', 'success').state, 'success');
  for (const [outcome, conclusion] of [['failure','success'], ['success','failure'], ['cancelled','success'], ['success','']])
    assert.equal(completion(pr, pr.head.sha, outcome, conclusion).state, 'error');
  assert.equal(completion(pr, 'old', 'success', 'success').state, 'error');
  assert.equal(completion({...pr, draft:true}, pr.head.sha, 'success', 'success').state, 'error');
});

// A review that completed but was discarded as stale writes no status (correct, since
// the head moved) AND fires no "did not complete" path (also correct, since it did
// complete). Without a comment it therefore reaches nobody, and a reader cannot tell it
// from "not reviewed yet" — the two states are indistinguishable on the PR.
test('a review discarded as stale comments on the PR with both heads', () => {
  const stale = completion(pr, 'old', 'success', 'success');
  assert.equal(stale.state, 'error');
  assert.match(stale.comment, /old/);
  assert.match(stale.comment, new RegExp(pr.head.sha));
});

// A failure and a skip must both comment, so the reason is visible rather than implied
// by a red or absent check.
test('a failed or skipped review comments with the reason', () => {
  // The wording says "did not complete" rather than "failed", because it covers both an
  // action failure and a model failure and the distinction is not the reader's to make.
  assert.match(completion(pr, pr.head.sha, 'failure', '').comment, /did not complete/i);
  const skipped = skippedNotice(pr);
  assert.match(skipped.comment, /skipped/i);
});

// The workflow's own structure: a consumed job header, a duplicate permissions block, or
// a status-writing job without the permission. Each is caught before a run rather than by
// reading a red job — the permission failure throws out of the script and fails the step,
// which is loud, but only after a run that spends a review to discover it.
test('the workflow declares one job, and every status writer declares the permission', async () => {
  const {check} = await import('./check-workflow-structure.mjs');
  const {readFileSync} = await import('node:fs');
  const src = readFileSync(new URL('../../.github/workflows/claude-code-review.yml', import.meta.url), 'utf8');
  assert.equal(check(src), true);
  // A consumed job header leaves valid YAML with no job at all.
  assert.throws(() => check(src.replace('  claude-review:', '')), /exactly one job/);
  // A second permissions block silently overrides.
  assert.throws(() => check(src.replace('    steps:', '    permissions:\n      contents: read\n    steps:')), /one permissions block/);
  // A status writer without the permission fails the step, so the job goes red.
  assert.throws(() => check(src.replace('      statuses: write\n', '')), /statuses: write/);
  // And the permission must belong to the job that writes the status. Extracting the
  // first `permissions:` block in the file reads a different job's block as soon as one
  // exists, so removing the real job's permission would still pass. The check relates the
  // job to its own block rather than matching the nearest one.
  // The masking case keeps one job (so the job-set assertion is satisfied) and puts an
  // earlier `permissions:` block in the file, which a first-match extractor would read.
  const withEarlierBlock = src.replace(/^    steps:\n/m,
    '    permissions:\n      statuses: write\n    steps:\n');
  const permissionRemoved = withEarlierBlock.replace('      statuses: write\n      # Unused', '      # Unused');
  assert.throws(() => check(permissionRemoved), /statuses: write/,
    "a preceding permissions block masked the defect");
});

// The reviewed-head checkout carries no credential of its own, but the review action
// rewrites the origin URL with the job token afterwards, so the token is in `.git/config`
// while the model runs either way: the deny rules asserted below are the control, and the
// flag is the second layer this test pins. What the test refuses is a second copy of the
// PR-controlled tree, or a silent loss of the flag. The check keys on the step's name and
// its ref, so a rename or a duplicate checkout turns into a loud failure instead of a
// silently unguarded checkout.
test('the reviewed-head checkout does not persist credentials, and is the only checkout of that ref', async () => {
  const {check} = await import('./check-workflow-structure.mjs');
  const {readFileSync} = await import('node:fs');
  const src = readFileSync(new URL('../../.github/workflows/claude-code-review.yml', import.meta.url), 'utf8');
  assert.equal(check(src), true);
  // The guard's load-bearing case: flag stripped from the reviewed-head checkout.
  assert.throws(() => check(src.replace('          persist-credentials: false\n', '')), /persist-credentials/,
    'the reviewed-head checkout lost its flag and the guard stayed green');
  // A second checkout of the reviewed ref splits what the guard can see: one copy guarded,
  // one not. Both occurrences must carry the flag, and a duplicate at all is refused.
  const flagAt = src.indexOf('          persist-credentials: false');
  assert.ok(flagAt >= 0, 'the flag itself is missing from the workflow source');
  const duplicated = src.slice(0, flagAt)
    + '          persist-credentials: false\n      - name: Checkout reviewed head mirror\n        uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 # v7.0.1\n        with:\n          ref: ${{ steps.review.outputs.head }}\n          fetch-depth: 0\n          persist-credentials: false'
    + src.slice(flagAt + '          persist-credentials: false\n'.length);
  assert.notEqual(duplicated, src, 'the duplicate-checkout mutation matched nothing');
  assert.throws(() => check(duplicated), /one checkout named/);
  // The detector must not go inert when the step is renamed or removed: an unmatched
  // checkout step is a loud failure, not a pass.
  assert.throws(() => check(src.replace('Checkout reviewed head', 'Checkout something else')), /reviewed-head checkout/);
});

// The action writes the job token into the checkout's .git/config, so the review model's
// tool list is the control that matters: no cat, no wildcard Read, and the explicit deny
// list present. Each mutation here is a way the protection silently disappears.
test('the review model has no arbitrary-path reader, and the deny list is pinned', async () => {
  const {check} = await import('./check-workflow-structure.mjs');
  const {readFileSync} = await import('node:fs');
  const src = readFileSync(new URL('../../.github/workflows/claude-code-review.yml', import.meta.url), 'utf8');
  assert.equal(check(src), true);
  // cat back on the allow list (the exact regression this control exists for).
  const catBack = src.replace('--allowedTools "mcp__github_inline_comment__create_inline_comment,',
                              '--allowedTools "mcp__github_inline_comment__create_inline_comment,Bash(cat:*),');
  assert.notEqual(catBack, src, 'the cat mutation matched nothing');
  assert.throws(() => check(catBack), /Bash\(cat:\*\) allowed/);
  // A Write allow: the runner temp dir holds the control script the next step runs.
  const writeAllowed = src.replace('--allowedTools "mcp__', '--allowedTools "Write(//${{ runner.temp }}/**),mcp__');
  assert.notEqual(writeAllowed, src, 'the Write mutation matched nothing');
  assert.throws(() => check(writeAllowed), /Write allow/);
  // A wildcard Read allowed.
  const readAllowed = src.replace('--allowedTools "mcp__', '--allowedTools "Read(**),mcp__');
  assert.throws(() => check(readAllowed), /Read allow/);
  // Deny list dropped entirely.
  const denyDropped = src.replace(/\n            --disallowedTools .*/, '');
  assert.notEqual(denyDropped, src, 'the deny-drop mutation matched nothing');
  assert.throws(() => check(denyDropped), /deny list/);
  // A no-space `${{steps...}}` duplicate checkout gets past a spacing-sensitive ref regex.
  const noSpaceDup = src.slice(0, src.indexOf('          persist-credentials: false'))
    + '          persist-credentials: false\n      - name: Checkout reviewed head mirror\n        uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 # v7.0.1\n        with:\n          ref: ${{steps.review.outputs.head}}\n          fetch-depth: 0\n          persist-credentials: false'
    + src.slice(src.indexOf('          persist-credentials: false') + '          persist-credentials: false\n'.length);
  assert.throws(() => check(noSpaceDup), /one checkout/);

  // Any git command back on the allow list: `git diff --no-index <path> /dev/null` prints
  // any file, and `git show --output=<path>` writes one the next step runs.
  for (const gitAllow of ['Bash(git diff:*)', 'Bash(git show:*)']) {
    const back = src.replace('Bash(gh pr view:*)', `${gitAllow},Bash(gh pr view:*)`);
    assert.notEqual(back, src, `the ${gitAllow} mutation matched nothing`);
    assert.throws(() => check(back), /only Bash\(gh pr view:\*\) takes no file argument/);
  }
  // No second Bash allow beyond `gh pr view`, whatever it is.
  const stray = src.replace('Bash(gh pr view:*)', 'Bash(gh pr view:*),Bash(gh pr diff:*)');
  assert.throws(() => check(stray), /only Bash\(gh pr view:\*\) takes no file argument/);
  // The prompt asks for a live-head check; without the command it cannot be done.
  const noLiveHead = src.replace('gh pr view <number> --json headRefOid', 'check the live head');
  assert.notEqual(noLiveHead, src, 'the live-head mutation matched nothing');
  assert.throws(() => check(noLiveHead), /headRefOid/);
  // The prompt must not tell the model to run git it cannot run.
  const promptGit = src.replace('read the diff from that file', 'read the diff with git show');
  assert.notEqual(promptGit, src, 'the prompt mutation matched nothing');
  assert.throws(() => check(promptGit), /prompt tells the model to use git show/);

  // A single-slash /proc rule is anchored at the project root and denies nothing.
  const singleSlashProc = src.replace('Read(//proc/**)', 'Read(/proc/**)');
  assert.notEqual(singleSlashProc, src, 'the /proc mutation matched nothing');
  assert.throws(() => check(singleSlashProc), /Read\(\/\/proc/);

  // Writes to .git: a planted fsmonitor or hook runs on the job's next git command, with
  // the token in its environment.
  for (const rule of ['Write(.git/**)', 'Edit(.git/**)']) {
    const dropped = src.replace(rule + ',', '');
    assert.notEqual(dropped, src, `the ${rule} mutation matched nothing`);
    assert.throws(() => check(dropped), /the deny list does not contain/);
  }

  // The model has no shell, so a runner variable in the prompt is literal text.
  const runnerTemp = src.replace('${{ runner.temp }}/claude-review.diff', '$RUNNER_TEMP/claude-review.diff');
  assert.notEqual(runnerTemp, src, 'the runner.temp mutation matched nothing');
  assert.throws(() => check(runnerTemp), /\$RUNNER_TEMP/);

  // The prompt must point at the saved diff, since the model cannot produce one itself.
  const noDiffPointer = src.replace('${{ runner.temp }}/claude-review.diff', '${{ runner.temp }}/other.diff');
  assert.throws(() => check(noDiffPointer), /saved diff file/);
});


// The status payload must carry only fields the statuses API documents. `completion`
// also returns `comment` for the issue-comment channel, and spreading the whole object
// sent it to the statuses endpoint too — harmless only because the API tolerates the
// extra field, which is not something to depend on.
test('the status payload carries only documented fields', async () => {
  const {readFileSync} = await import('node:fs');
  const src = readFileSync(new URL('./claude-review.mjs', import.meta.url), 'utf8');
  // The LAST statuses call, which is the `finish` phase's. Slicing from the FIRST
  // occurrence inspected `prepare`'s pending call instead — a different site with
  // different fields — so the case passed while the `finish` payload still spread an
  // object. The search has to name the call it means.
  const call = src.slice(src.lastIndexOf('repos/${repo}/statuses/'));
  const payload = call.slice(call.indexOf('{'), call.indexOf('});') + 1);
  assert.ok(!payload.includes('...'), 'the status payload spreads an object rather than naming fields');
  for (const field of ['state', 'description', 'context', 'target_url']) assert.ok(payload.includes(field), `missing ${field}`);
});

// The status `description` is the text a reader sees in the checks tab, so it is a real
// output and not just a diagnostic. It had no assertion while the comment — the channel
// added second — was pinned for both SHAs, which is the wrong way round: the channel that
// existed first should not be the one nothing checks.
test('the status description names the state that produced it', () => {
  assert.equal(completion(pr, pr.head.sha, 'success', 'success').description,
    'Review completed; findings still require disposition');
  assert.match(completion(pr, 'old', 'success', 'success').description, /head changed/i);
  assert.match(completion(pr, pr.head.sha, 'failure', '').description, /failed/i);
  // A draft PR is not fresh either, and its description must send the reader to /review
  // rather than reporting a completed review on a head nobody will merge.
  assert.match(completion({...pr, draft: true}, pr.head.sha, 'success', 'success').description, /head changed/i);
});

// The pending description is written before any model call, so it must exist for every
// state — including one where the review later fails — and must not claim a result.
test('the pending description claims no outcome', async () => {
  const {readFileSync} = await import('node:fs');
  const src = readFileSync(new URL('./claude-review.mjs', import.meta.url), 'utf8');
  const pending = src.slice(src.indexOf("description: 'Reviewing"));
  assert.match(pending.slice(0, 60), /Reviewing this head/);
});

// The detector keys on text, so it is only as strong as the stability of that text. If a
// rename or reflow stops it matching, the assertion below it would be skipped and the
// check would report OK having proved nothing. It must fail closed instead.
test('the detector fails loudly when it matches nothing', async () => {
  const {check} = await import('./check-workflow-structure.mjs');
  const {readFileSync} = await import('node:fs');
  const src = readFileSync(new URL('../../.github/workflows/claude-code-review.yml', import.meta.url), 'utf8');
  assert.throws(() => check(src.replace(/claude-review\.mjs/g, 'renamed-review.mjs')),
    /detector did not match/);
});

// Both shapes count, and neither covers the other: Android and core call
// `gh api .../statuses/` inline, iOS and core invoke the script. Keying on the script alone
// silently skipped Android's file, which is a live shape rather than a hypothetical one.
test('an inline status call is detected, not skipped', async () => {
  const {check} = await import('./check-workflow-structure.mjs');
  const {readFileSync} = await import('node:fs');
  const src = readFileSync(new URL('../../.github/workflows/claude-code-review.yml', import.meta.url), 'utf8');
  const inline = src
    .replace('        run: node "$RUNNER_TEMP/claude-review.mjs" finish',
      '        run: gh api "repos/x/statuses/y" -f state=success')
    .replace('      statuses: write\n      # Unused', '      # Unused');
  assert.throws(() => check(inline), /statuses: write/,
    'an inline status writer without the permission was not caught');
});

// **A guard must not be satisfiable by disabled code.** Both clauses of the detector match
// text anywhere in the job body, and a commented-out line is text: commenting out the
// invocation and removing the permission still demanded `statuses: write`, so the guard
// was satisfied by a call that would never run. That is the shape of the defect the guard
// exists to catch, one level down — a declaration whose justification has been switched off
// reads exactly like one whose justification is live.
//
// The requirement is to key on the step that would EXECUTE, not on matching text anywhere.
test('a commented-out status call does not count as a status writer', async () => {
  const {check} = await import('./check-workflow-structure.mjs');
  const {readFileSync} = await import('node:fs');
  const src = readFileSync(new URL('../../.github/workflows/claude-code-review.yml', import.meta.url), 'utf8');

  // The line that runs the script, prefixed so it is a comment rather than a command.
  const commented = src.replace(
    '        run: node "$RUNNER_TEMP/claude-review.mjs" finish',
    '        # run: node "$RUNNER_TEMP/claude-review.mjs" finish'
  );
  assert.notEqual(commented, src, 'the fixture did not apply — the invocation line was not found');

  // With the permission removed there is nothing left that writes a status, so the check
  // must fail on the missing writer rather than demanding the permission.
  const withoutPermission = commented.replace('      statuses: write\n      # Unused', '      # Unused');
  assert.throws(() => check(withoutPermission), /detector did not match/,
    'a commented-out call was treated as a live status writer');

  // And the live form must still be recognised, or the fix would be a narrower detector
  // rather than a correct one.
  const liveWithoutPermission = src.replace('      statuses: write\n      # Unused', '      # Unused');
  assert.throws(() => check(liveWithoutPermission), /does not declare statuses: write/,
    'a live call without the permission was not caught');
});

// **The over-scoping guard, in the form that actually exercises the difference.**
//
// An earlier version of this case put a comment ABOVE the live call. That does not
// distinguish the right filter from a wrong one: the invocation line itself contains no
// `#`, so `^\s*#` and a looser `#` both keep it and the case passes either way — verified
// by loosening the anchor and watching the suite still report 15/15. A case that cannot
// fail on the defect it names is not evidence about that defect.
//
// The discriminating input is a command that CONTAINS a `#`, because the two filters
// disagree only there: a trailing comment belongs to a live command, so the line must be
// kept, while a loose filter drops it and the writer disappears.
//
// This fixture is NOT portable to a checker that parses YAML. This check reads raw bytes,
// so the `#` reaches the filter; a parser treats the trailing comment as YAML syntax and
// removes it first, leaving a run body with no `#` for either filter to disagree about.
//
// The cost is that it stops DISCRIMINATING, which is milder than it sounds and worth stating
// exactly. In a parsing checker with a plain scalar, this case still passes; nothing goes
// red. The two results below are identical, and that pair is the whole argument:
//   plain scalar, correct filter   ->  suite passes
//   plain scalar, loose filter     ->  suite passes     <- cannot tell the filters apart
// The harm runs ONE WAY, and the direction is worth getting right because it decides which
// file a reader should not edit. This fixture is already plain and belongs to a raw reader,
// so making it a block scalar changes nothing: measured, the suite is 16/16 either way. The
// cost falls on a PARSING checker that harmonises its BLOCK fixture down to a plain scalar
// to match this one — there the '#' is stripped, the case loses its power, and the suite
// stays green. In that checker the block form is REQUIRED; here it is merely sufficient:
//   raw bytes   run: cmd # note  -> contains '#': true
//   parsed      run: cmd # note  -> contains '#': false   (plain scalar, comment stripped)
//   parsed      run: |           -> contains '#': true     (block scalar, survives as text)
test('a live call with a trailing comment is still a writer', async () => {
  const {check} = await import('./check-workflow-structure.mjs');
  const {readFileSync} = await import('node:fs');
  const src = readFileSync(new URL('../../.github/workflows/claude-code-review.yml', import.meta.url), 'utf8');

  const withTrailingComment = src.replace(
    '        run: node "$RUNNER_TEMP/claude-review.mjs" finish',
    '        run: node "$RUNNER_TEMP/claude-review.mjs" finish # records the reviewed head'
  );
  assert.notEqual(withTrailingComment, src, 'the fixture did not apply');

  // The line is a command, so the writer is found: with the permission present the check
  // passes, and without it the check complains about the permission rather than about
  // finding no writer — the same "found, then judged" discriminator as the other cases.
  assert.equal(check(withTrailingComment), true, 'a live call with a trailing comment was not recognised');

  const withoutPermission = withTrailingComment.replace('      statuses: write\n      # Unused', '      # Unused');
  assert.throws(() => check(withoutPermission), /does not declare statuses: write/,
    'the writer was dropped because its line contained a #, so the check reported no writer');
});

// And the comment-only case from the other direction, so both filters are pinned by input
// rather than by the shape of one line: a `#`-prefixed line IS a comment and must be dropped.
test('a comment line containing the invocation is not a writer', async () => {
  const {check} = await import('./check-workflow-structure.mjs');
  const {readFileSync} = await import('node:fs');
  const src = readFileSync(new URL('../../.github/workflows/claude-code-review.yml', import.meta.url), 'utf8');

  const commented = src.replace(
    '        run: node "$RUNNER_TEMP/claude-review.mjs" finish',
    '        # run: node "$RUNNER_TEMP/claude-review.mjs" finish'
  ).replace('      statuses: write\n      # Unused', '      # Unused');
  assert.throws(() => check(commented), /detector did not match/,
    'a commented line was treated as a live writer');
});

test('files projection parses gh --jq PLAIN-LINE output (transport shape)', async () => {
  // gh --paginate --jq emits newline-separated strings, NOT JSON. The real
  // ENOBUFS command returned exactly this shape; JSON.parse on it is the
  // failure class this guard must not have.
  const dir = await mkdtemp(path.join(os.tmpdir(), 'gh-stub-'));
  const stub = path.join(dir, 'gh');
  await writeFile(stub, '#!/bin/sh\nprintf "Podcasts/VoiceControl/Audio/CloudAudioPlayer.swift\\n.guarded.yml\\n"\n');
  await chmod(stub, 0o755);
  const prevPath = process.env.PATH;
  process.env.PATH = dir + path.delimiter + prevPath;
  let out;
  try {
    out = api('repos/owner/repo/pulls/9/files?per_page=100', true, null, '.[].filename');
  } finally {
    process.env.PATH = prevPath;
  }
  assert.deepEqual(out, ['Podcasts/VoiceControl/Audio/CloudAudioPlayer.swift', '.guarded.yml']);
  await rm(dir, {recursive: true, force: true});
});
