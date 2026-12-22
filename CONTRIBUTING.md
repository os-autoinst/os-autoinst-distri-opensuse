## How to contribute

Fork the repository and make some changes.
Once you're done with your changes send a pull request. You have to agree to
the license. Thanks!
If you have questions, visit us in #opensuse-factory on irc.libera.chat,
[Discord](https://discord.gg/opensuse), [Matrix](https://matrix.to/#/#space:opensuse.org) or
ask on our mailing list opensuse-factory@opensuse.org

### How to get started

It can be beneficial to learn how an openQA job is executed. To setup your own
openQA instance, please refer to the documentation of the [openQA project](https://github.com/os-autoinst/openQA).

Please, find up-to-date documentation references on the official [openQA project web-page](https://open.qa/documentation/).

If you are looking for a task to start with, check out the [openQA Tests](https://progress.opensuse.org/projects/openqatests/issues/)
Redmine project. Look for tickets with [easy] or [easy-hack] tags.

## Areas and scope of work

Some areas (domains) have specific conventions for contributions, refer to them when working on those areas:
    - [docs/KERNEL_README.md](docs/KERNEL_README.md) must be followed for:
      - `lib/Kernel`
      - `lib/LTP`
      - `lib/Kselftests`
      - `lib/hpc`
      - `tests/kernel`
      - `tests/hpc`
      - `tests/ipsec`
      - `tests/xfstests`

As a general guideline `tests/kernel`, `lib/security` and `lib/sles4sap` can be considered separate areas, as the names
are specific enough to infer who they belong to, while `tests/helpers`, `lib/Utils` or `lib/Tomcat` are not because they
are too generic, multiple teams can use things from `lib/Tomcat` but `lib/selinux.pm` is more likely to belong to the
`security` area or domain, [CODEOWNERS](.github/CODEOWNERS) can help clarifying domains further if they are not defined
above.

## How to get this repository working

Upon setting up a new openQA instance, it's also necessary to install some
additional dependencies that are inherent to this repository.

* On openSUSE to install an openQA worker and all dependencies do:

```
zypper in os-autoinst-distri-opensuse-deps-worker perl-JSON-Validator gnu_parallel
```

* If you just want to just install the dependencies without the openQA worker:


```
zypper in os-autoinst-distri-opensuse-deps perl-JSON-Validator gnu_parallel
```


* Instructions for a minimal environment such as a distrobox in order to run necessary make tidy for contribution
```
zypper in  perl-XML-LibXML perl-Inline-Python perl-XML-SemanticDiff perl-Net-SSH2 perl-Perl-Critic perl-Perl-Critic-Utils perl-File-Map perl-Time-Moment perl-Test-Mock-Time perl-Test-MockModule perl-Perl-Critic-Policy perl-Net-DBus perl-Devel-Cover perl-Perl-Critic-Community perl-Socket-MsgHdr perl-Cpanel-JSON-XS perl-Crypt-DES perl-DateTime perl-Code-DRY perl-Code-TidyAll python3 python3-PyYAML perl-App-cpanminus awk make os-autoinst-distri-opensuse-deps-worker perl-JSON-Validator gnu_parallel
```

* Otherwise most of the dependencies are available using cpanm (with or without
local::lib, or others), from within the working copy: call
`cpanm -n --mirror http://no.where/ --installdeps .`

* For linting YAML, you need the openSUSE package `python3-yamllint` or install `yamllint` via pip

#### Optional: Enable local git hooks

Starting with git 2.54.0, you can enable local git hooks that automatically validate your commits before they are created. This provides immediate feedback and helps avoid CI failures later.

To enable the optional commit message linter hook:

```
git config --local include.path ../.githooks.config
```

```
git config --local --unset include.path
```

#### Relevant documentation

* All openQA documentation in a single [html page](https://open.qa/docs/)
* openQA [testapi](http://open.qa/api/testapi/) documentation
* (wip) Available test library documentation http://os-autoinst.github.io/openQA/

### Reporting an issue

As mentioned above, we use Redmine as issue tracking tool. In case you found some
problem with the tests, please do not hesitate report [a new issue](https://progress.opensuse.org/projects/openqatests/issues/new)
Please, refer to the [template](https://progress.opensuse.org/projects/openqav3/wiki/#Defects).

If in doubt, contact us, we will be happy to support you.

### Coding style

The project follows the rules of the parent project
[os-autoinst](https://github.com/os-autoinst/os-autoinst#how-to-contribute).
and additionally the following rules:

* Use a "SPDX-License-Identifier" to declare the used license. Do not copy
  verbatim license texts into new files
* Prefer to not update the copyright years in file headers as this is not
  required. In new files the year can be skipped completely, e.g. just
  "Copyright SUSE LLC". See https://progress.opensuse.org/issues/98616 for
  details.
* Take [example boot.pm](https://github.com/os-autoinst/os-autoinst-distri-example/blob/master/tests/boot.pm)
  as a template for new files
* The test code should use simple perl statements, not overly hacky
  approaches, to encourage contributions by newcomers and test writers which
  are not programmers or perl experts
* Use `my ($self) = @_;` for parameter parsing in methods when accessing the
  `$self` object. Do not parse any parameter if you do not need any.
* [DRY](https://en.wikipedia.org/wiki/Don't_repeat_yourself)
* Use defined architecture and backend functions defined in
  'lib/Utils/Architectures.pm' and 'lib/Utils/Backends.pm' for checking specific
  ARCH and BACKEND types instead of calling the function calls `check_var()`.
  If they don't exist, add them.
* Avoid `sleep()`: Do not use `sleep()` or simulate a sleep-like
  functionality. This introduces the risk of either unnecessarily wasting time
  or just shifting race conditions and making them even harder to investigate.
  You *can* use sleep but there are only very limited cases where is the best
  solution (e.g. yield threads in low-level system code). Here you have the
  classical problem in software design of
  [Synchronization](https://en.wikipedia.org/wiki/Synchronization_(computer_science)).
  `sleep()` should not be used in place of proper synchronization methods.
  https://blogs.msmvps.com/peterritchie/2007/04/26/thread-sleep-is-a-sign-of-a-poorly-designed-program/
  is one of multiple references that explains this: "The original problem is
  likely a timing/synchronization issue, ignoring it by hiding it with
  Thread.Sleep is only going to delay the problem and make it occur in random,
  hard to reproduce ways." And if the problem does not occur at least time is
  wasted.
  We are waiting because some condition changes some time ... keyword(s) is/are
  *some time*. It is important to know the exact condition that the code should
  wait for and check for that instead of delaying program execution for an
  arbitrary amount of time. For openQA tests in general just try to do what you
  as a human user would also do. You would not look on your watch waiting for
  exactly 100s before you look at the screen again, right? :)
* Avoid `is_tumbleweed()`: Our tests should always consider openSUSE Tumbleweed
  as the default product without a version. That means any differing behaviour
  should have an explicit exclude rule for the "older products" and potentially
  an explanation why the behaviour should differ. You can try to negate the logic
  check. As alternative consider the approach documented in
  [ui-framework-documentation.md](ui-framework-documentation.md)
* Support openSUSE Tumbleweed as primary product: Because of
  [Factory First](https://opensource.suse.com/suse-open-source-policy)
  Tumbleweed is the default test target. So ensure and test that your code
  changes work with a current Tumbleweed snapshot and then add to the
  according schedule for Tumbleweed tests, e.g. in schedule/ or main.pm.
  Exceptions are any special SLE-specific behaviour or packages not in
  Tumbleweed or the case not being relevant otherwise.
* Avoid "dead code": Is generally discouraged to add disabled code as others will lack
  the context as to why this is not active. Better leave it out and keep in your local git
  repository, either in `git stash` or a temporary "WIP"-commit. If it needs to
  be added, it should come with an accompanying comment stating the reasons why
  it must be there.
* Add comments to the source code if the code is not self-explanatory:
  Comments in the source code should describe the choices made, to answer the
  question "why is the code like this". The git commit message should describe
  "why did we change it".

#### Test module categories: infrastructure vs. product tests

Test modules in this repository fall into two categories. Recognising which
category code belongs to, even within a single file, helps you decide how to
organise the commands in the module.

**Infrastructure / setup modules** bring the SUT into a testable state or tear
it down afterwards. Examples: `tests/boot/boot_to_desktop.pm`,
`tests/console/system_prepare.pm`, `tests/console/consoletest_setup.pm`,
`tests/shutdown/shutdown.pm`.

**Product test modules** validate specific product functionality. Examples:
`tests/console/firewalld.pm`, `tests/console/bind.pm`,
`tests/x11/firefox.pm`, `tests/kernel/kdump.pm`.

The two categories differ in what a failure must tell you. In a product test a
failure must point at one product property, so separate calls matter. In setup
code a failure usually means the environment did not come up, and a trivial
step such as `mkdir` or `touch` failing rarely changes what you investigate.

A setup step can still expose a product bug or regression, especially on a new
product. When a step is such a signal, keep it a separate call so the failing
command is clear.

Consider the runtime cost when choosing between equally readable
options. A setup module runs in a large share of jobs, hundreds of
thousands per year, so a small per-run cost adds up to days of
machine time in aggregate.

Batch related setup commands into a single `assert_script_run` call joined with
`&&` instead of calling `assert_script_run` once per trivial operation. This
reduces the number of serial-console round trips. The `&&` chain short-circuits,
so a later step runs only after the earlier ones succeeded. The wrapping
`assert_script_run` still stops the module if a prerequisite breaks, and each
command's output stays in the serial log. Consider adding a
`fail_message` that names the block. If a setup step is allowed to fail, check
its exit code explicitly rather than asserting on it.

Batch related setup prerequisites. Keep a step separate when its
own failure changes the triage decision (e.g. a network operation
whose error is different from a local `mkdir` or `chmod`).

For a product test, each logical check should be its own assertion so the
openQA log pinpoints the failing command. Consider a `fail_message` when the
command alone does not make the tested property obvious, and omit it when the
command is self-explanatory:

```perl
# The command does not say why the result matters:
assert_script_run('systemctl is-active firewalld');

# The fail_message states the expectation:
assert_script_run('systemctl is-active firewalld',
    fail_message => 'firewalld must be active before rule tests');
```

For richer validation, prefer `validate_script_output` which checks
the command output against a pattern and records a structured result:

```perl
validate_script_output('firewall-cmd --state', qr/^running$/,
    fail_message => 'firewalld must report running state before rule tests');
```

Pitfalls:

* Avoid `script_run` for setup prerequisites. If one fails, the module
  continues on a broken environment.
* Avoid naming a specific failure mode in `fail_message`. A command can fail
  for reasons other than the expected one, and a message such as "firewalld is
  not running" can mislead the investigator.
* Avoid batching a step whose own failure is diagnostic. Keep it a separate
  call.

**Avoid mixing the two roles in one module when possible.** Prefer
splitting environment preparation into a dedicated setup module that
runs earlier in the schedule. When mixing is unavoidable (e.g. a test
that needs a one-off SSH key exchange before testing a network
feature), keep the setup block visually and logically separated from
the test block, and apply the appropriate style to each:

```perl
# --- setup: batch local prerequisites ---
assert_script_run(
    'mkdir -p ~/.ssh'
    . ' && ssh-keygen -t ed25519 -N "" -f ~/.ssh/id_ed25519',
    fail_message => 'local SSH key generation failed'
);

# --- setup: network step kept separate because its failure
#     points at a different problem than the local steps ---
assert_script_run(
    'ssh-copy-id -o StrictHostKeyChecking=no root@node2',
    timeout => 60,
    fail_message => 'SSH key copy to node2 failed'
);

# --- product test (one assertion per check) ---
assert_script_run('ssh root@node2 hostname',
    fail_message => 'key-based SSH login to node2 must work');
assert_script_run('ssh root@node2 systemctl is-active firewalld',
    fail_message => 'firewalld must be running on node2');
```

* Consider "multi-tag `assert_screen` with `match_has_tag`": Please use a
  multi-tag `assert_screen` with `match_has_tag` instead of `check_screen`
  with non-zero timeout to prevent introducing any timing dependent behaviour,
  to save test execution time as well as state more explicitly from the testers
  point of view what are the expected alternatives. For example:

```perl
assert_screen([qw(yast2_console-finished yast2_missing_package)]);
if (match_has_tag('yast2_missing_package')) {
    send_key 'alt-o';  # confirm package installation
    assert_screen 'yast2_console-finished';
}
```
* Avoid use of egrep and fgrep. The two commands are deprecated, so please use 
  `grep -E` and `grep -F` respectively.
* Please add a bug/ticket reference for `record_soft_failure`, otherwise
  CI checks may fail. you can use formats like below:
  bsc#12345 -> Bugzilla bug
  poo#12345 -> Progress ticket
  jsc#SLE-19640 -> Jira ticket
  Maniphest#T5531
  fate.suse.com/123
  $reference or $bsc (for convenience) -> if you have to use a variable to define a reference ticket
  If you don't have a reference ticket, and still want to mark a specific
  step as soft_fail, please use `record_info` with softfail tag:
  record_info($title [, $output] [, result => softfail] [, resultname => $resultname]);

## Submitting changes

Although there is no explicit rule on how big or small changes must be, consider
smaller pull requests with a few commits on some files. Lots of changes being
submitted all at once are harder to review, and less likely to catch the attention
and keep the interest from maintainers in your changes; an exception would be
cases where the changes are all related (e.g: a function has been renamed and
affects many files or some repeated code is being refactored)

Keep commits atomic: if a pull request touches a file or component unrelated
to its main change (e.g. an incidental fix in a different module), split that
into its own commit. Atomic commits are easier to review and can be reverted
independently without pulling in unrelated changes.

### Commit messages

* When changes are ready to be submitted, tidy up your commit messages.
* Be mindful of the reader: Long commit messages with multiple paragraphs
  require more attention from the reader leverage the pull request body or
  ticket when a commit message starts to look like a story.
* Details in commit messages: The commit message should have enough details,
  e.g. what issue is fixed, why this needs to change, to which versions of which
  product it applies, link to a bug or a feature entry, the choices you made,
  etc. Also see https://commit.style/ or http://chris.beams.io/posts/git-commit/
  as a helpful guide how to write good commit messages. And make code
  reviewers fall in love with you :) https://mtlynch.io/code-review-love/
  Keep in mind that the text in the github pull request description is only
  visible on github, not in the git log which can be considered permanent
  information storage.  
 * Commits will be checked automatically by [this workflow defined in
  `os-autoinst/os-autoinst-common`][4] to enforce the following rules:
    * The commit subject **must not**:
        * exceed 72 characters in length.
        * end with a dot.
    * The commit subject **must** start with a `scope:` prefix naming the
      affected area (kernel style). For example:
        * `containers: Fix deep issue in test module`
        * `lib/utils: Fix deep issue in a library`
    * There must be an empty newline between the commit subject and the commit
      body.

    More rules could be added in the check and not necessarily be explicitly
    described in this document. Keep an eye on the pull request check, it will
    report any offending rule defined in the workflow.

#### Commit message example

 An example of a good commit format from https://commit.style/

```commit
docs: Commit message style guide for Git

The first line of a commit message serves as a summary.  When displayed
on the web, it's often styled as a heading, and in emails, it's
typically used as the subject.  As such, you should capitalize it and
omit any trailing punctuation.  Aim for about 50 characters, give or
take, otherwise it may be painfully truncated in some contexts.  Write
it, along with the rest of your message, in the imperative tense: "Fix
bug" and not "Fixed bug" or "Fixes bug".  Consistent wording makes it
easier to mentally process a list of commits.

Oftentimes a subject by itself is sufficient.  When it's not, add a
blank line (this is important) followed by one or more paragraphs hard
wrapped to 72 characters.  Git is strongly opinionated that the author
is responsible for line breaks; if you omit them, command line tooling
will show it as one extremely long unwrapped line.  Fortunately, most
text editors are capable of automating this.
 ```

### Preparing a new Pull Request

* All code needs to be tidy, for this use `make prepare` the first time you
  set up your local environment, use `make tidy` before committing your changes,
  ensure your new code adheres to our coding style or use `make tidy-full` if
  you have already few commits. Shared tooling such as `tidyall` is provided
  via `external/os-autoinst-common` (managed with [git-subrepo](https://github.com/ingydotnet/git-subrepo)).
  Contributors do not need `git-subrepo` installed; maintainers can update it
  with `make subrepo-update`.
* Every pull request is tested by our CI system for different perl versions,
  if something fails, run `make test` (don't forget to `make prepare` if your setup is new)
  but the CI results are available too, in case they need to be investigated further
* Whenever possible, [provide a verification run][1] of a job that runs the code.
  This can also be done by mentioning the job to be cloned via
  `openqa: Clone https://openqa.opensuse.org/tests/<JOB_ID>` in the PR description.
  This only works for jobs on https://openqa.opensuse.org. For other jobs you can
  use the [openqa-clone-custom-git-refspec][2] script.
  Link verification runs in the PR description as openQA SVG badges linking to
  the step deep link, e.g.
  `[![openQA](https://openqa.opensuse.org/tests/<ID>/badge)](https://openqa.opensuse.org/tests/<ID>#step/<module>/<n>)`
* Leverage [collapsed-sections][5] to split large bodies into digestable blocks,
  leaving the most important details to the main section (A a paragraph explaining
  the changes and links to verification runs, ticket, failing test) and the rest
  can be collapsed or left in the ticket.

Also see the [DoD/DoR][3] as a helpful (but not mandatory) guideline for new contributions.

[1]: https://open.qa/docs/#_cloning_existing_jobs_openqa_clone_job
[2]: https://open.qa/docs/#_triggering_tests_based_on_an_any_remote_git_refspec_or_open_github_pull_request
[3]: https://progress.opensuse.org/projects/openqatests/wiki/Wiki#Definition-of-DONEREADY
[4]: https://github.com/os-autoinst/os-autoinst-common/blob/master/.github/workflows/base-commit-message-checker.yml
[5]: https://docs.github.com/en/get-started/writing-on-github/working-with-advanced-formatting/organizing-information-with-collapsed-sections

### Handling separate product codebases or versions

This test distribution manages to support older SLE products as well as
openSUSE Tumbleweed to give the widest span. By default test code should keep
support for all currently supported product versions in mind and where
necessary introduce conditional code (e.g. "if/else") to support all relevant
products, variants and versions.

Consider introducing a branch in version control only if a corresponding
product is also handled in the same way. For example an older SLE version
going to LTSS or ELTSS is a good point in time. In general it is likely still
less effort to keep everything in master and just separate with functional
conditions to manage the differences. Otherwise there would need to be a
diligent process of backporting new features, extended test coverage, etc.
