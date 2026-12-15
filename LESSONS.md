# Lessons this harness learned the hard way

Each entry is a measurement mistake that produced a plausible number. They are written down so a
later change does not quietly reintroduce one.

## 1. Shards that share one database are not a measurement

A suite split into shards and pointed at a single database is not a smaller version of the same
measurement. Rows seeded with fixed keys leak from one shard to the next, and the second shard sees
`Duplicate entry` and foreign-key errors that belong to the harness, not to the product.

SQLite hid this completely: each process got its own `:memory:` database, so the leak could not
happen and every run looked clean. The first run on a real server (MariaDB) produced 12x the
failures of the SQLite run on the same code, almost all of them duplicate-key and child-row errors.

**Rule:** every shard creates and uses its own database (`<name>_<shard index>`), dropped before the
shard starts. A run whose shards shared a database is reported as no result, and any number taken
from it is discarded rather than compared.

## 2. A crashed report step is not a failed suite

Twice the step that prints the summary crashed after the tests had finished: once on an undefined
variable reached by a passing test, once on a list that was only built when something failed. Both
times the run went red and the redness read like a failing product.

**Rule:** the report step is wrapped so an exception prints `verdict: NO RESULT` and says the report
script crashed. Exit code alone never means "the tests failed". The verdict line is the verdict.

## 3. A short commit id is not a commit id

`ls-remote` resolves branch names and full 40-character ids only. An 8-character id is accepted by
the dispatch form and then fails 40 seconds later with "could not read from the private repo".

**Rule:** resolve a short id to the full 40 characters before dispatching, and reject a short id
with a message that says so.

## 4. Concurrency groups must be keyed by what is being measured

A five-minute cron and a manually dispatched run on a different branch shared one concurrency group,
so the cron cancelled the dispatch. With `cancel-in-progress: false` the same collision cancels the
*queued* run instead, which is quieter and worse: the run simply never happens.

**Rule:** the group key includes the requested ref, so a scheduled run and a dispatched run never
cancel each other.

## 5. A job that hits its cap every time is not a gate

The MariaDB job for the storefront repo has no verdict: its shard step ran 67 minutes against a
50-minute worst case (a 25-minute cap per shard plus one retry), and an earlier run sat past 20
minutes the same way. The SQLite suite finishes the same work in about six minutes.

That is repeated cap-hitting, not slowness, and it means the job cannot be used to certify anything.
It is recorded here rather than quietly deleted, so nobody reads a green php-suite and assumes the
MariaDB side was measured too.

**Rule:** the reference check on MariaDB is a local run against a clean clone. A CI job that never
reaches a verdict is not evidence of either outcome, and it is not counted as one.

## 6. Test logs and APKs need different delivery rules

The "zero artifacts" rule was written for test suites, where a log is a leak with no upside. An APK
is the opposite: it is the thing the build exists to produce, so it has to leave the runner.

**Rule:** the test workflows upload nothing. The APK build uploads artifacts and never creates a
release asset - an artifact needs a signed-in GitHub account to download, while a release asset is a
plain public link. Artifacts are kept for seven days.

## 7. Laravel reads DB_* from $_SERVER before $_ENV, so job env beats phpunit.xml

Two rounds were lost to this. `phpunit.mysql.xml` declares `<env name="DB_PASSWORD" value="" force="true"/>`,
which is supposed to win. It does not win against the job's `env:` block: Laravel's env repository
puts `ServerConstAdapter` (`$_SERVER`) ahead of `EnvConstAdapter` (`$_ENV`), and a job-level
`DB_PASSWORD: root` lands in `$_SERVER`. The run then connects as `root` with a password the server
does not have: 3468 tests, 0 failures, 3136 errors, every one of them
`SQLSTATE[HY000] [1045] Access denied for user 'root' (using password: YES)`, finished in 6 seconds.

**Rule (2026-12-15, replaces the earlier `env -u` rule):** the phpunit process and the config file
must not be two places that can disagree. Each shard writes the connection INTO its own copy of the
config, from the same job env that everything else reads: `DB_HOST`, `DB_PORT`, `DB_USERNAME`,
`DB_PASSWORD`, `DB_DATABASE`. Then `force="true"` is harmless, because the config says what the job
says. The `env -u` form that stood here was the fix for the mysql case and the cause of the next
failure: stripping the env sent phpunit back to `phpunit.mariadb.xml`'s `erp/erp`, an account the
service grants on `erp_test` only, and all eight shards died in setup (`Access denied for user
'erp'@'%' to database 'erp_test_7'`, 8/8 `exit=2` in 9.2s, `tables=0`).
Read a run with thousands of connection errors as NO RESULT, never as a red suite.

## 8. force="true" on DB_DATABASE puts every shard on one database

`phpunit.mysql.xml` marks `DB_DATABASE` as `force="true"`, which overrides the `export DB_DATABASE`
the shard loop sets for isolation. All eight shards then share `erp_test`, and fixed fixture keys
collide across shards: duplicate-key and foreign-key errors that look like product failures and are
not. This is where the earlier "312 errors" came from.

**Rule:** each shard writes a runner-local copy of the chosen config with `DB_DATABASE` set to its
own database and runs `-c phpunit.shard$i.xml`. Since the connection is written from the job env
anyway (section 7), the `force` attribute no longer needs to be stripped: the value it forces is
the value the job wants. Nothing is committed to the project tree.

## 9. In GitHub expressions an empty string is falsy, so `a && '' || b` returns b

The one-credential-set fix needs mysql to connect as `root` with an EMPTY password and mariadb as
`root`/`root`. The obvious expression is `engine == 'mysql' && '' || 'root'`, and it is wrong:
GitHub's `&&`/`||` are value-returning, `''` counts as false, so the `||` branch wins and mysql is
handed the password `root` - the same class of break as section 7, in the other direction.

**Rule:** put the truthy value on the `&&` side: `(engine || 'mariadb') == 'mariadb' && 'root' || ''`.
Then assert the result where it is used, before the test suite starts: mysql must see an empty
`DB_PASSWORD` and mariadb must see a non-empty one, and the shard fails loudly if not. The guard is
tested in `tests/erp-suite-verdict-test.sh`, which also proves PASS is impossible when a shard
writes no tables, when a shard exits 2, or when a shard never reports.
