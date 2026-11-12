# Run CI jobs in throwaway clones

Run GitHub Actions and GitLab CI jobs on Linux, Windows and macOS. Each job gets a fresh clone of a template, deleted when the job ends. CI runners need [OSMates Pro](editions.md).

## Before you start

- [Add the command line](install.md#add-the-command-line).
- Set up a machine with the tools your jobs need, such as git and your compilers.

## Prepare a template for GitHub

1. Download GitHub's arm64 runner into `actions-runner` in the machine's home folder, as GitHub's download steps show. On Windows, use `C:\actions-runner`.
2. Skip `config.sh`. Each clone registers its own runner.
3. Shut the machine down and make it a template:

```sh
osmates template make <machine>
```

## Add a GitHub runner pool

1. Create a fine-grained token on GitHub with the repository's **Administration** permission set to **Read and write**. For an organization's runners, use **Self-hosted runners** instead.
2. Save the token as a credential. Paste it when asked:

```sh
osmates credential add github-runners --host api.github.com --header Authorization --prefix "Bearer "
```

3. Add the pool:

```sh
osmates runner add linux-ci --from <template> --github <owner>/<repository> --credential github-runners --slots 2
```

Each slot is a clone with a runner waiting for a job. When the job ends, the clone and its runner are deleted. A new clone takes the slot.

In your workflow, choose the runners by their labels:

```yaml
runs-on: [self-hosted, Linux, ARM64]
```

Windows runners have the label `Windows`, and macOS runners `macOS`. Add your own labels with `--label`.

## Remove a pool

```sh
osmates runner list
osmates runner remove linux-ci
```

`runner list` shows each pool and what its slots are doing. Removing a pool cancels the jobs running in it. GitHub marks them as failed.

## Run GitLab jobs

GitLab Runner runs on your Mac and asks OSMates for a clone for each job.

1. Install git and `gitlab-runner` in the machine. Artifacts and caches need `gitlab-runner` on the `PATH`. Windows also needs PowerShell 7.
2. Make the machine a template, as above.
3. Install GitLab Runner on your Mac, and register a runner with the `custom` executor.
4. Point the runner's stages at OSMates in GitLab Runner's `config.toml`:

```toml
[[runners]]
  executor = "custom"
  builds_dir = "/builds"
  cache_dir = "/cache"
  [runners.custom]
    config_exec = "/Applications/OSMates.app/Contents/Helpers/osmates"
    config_args = ["runner", "gitlab", "config", "--from", "<template>"]
    prepare_exec = "/Applications/OSMates.app/Contents/Helpers/osmates"
    prepare_args = ["runner", "gitlab", "prepare"]
    run_exec = "/Applications/OSMates.app/Contents/Helpers/osmates"
    run_args = ["runner", "gitlab", "run"]
    cleanup_exec = "/Applications/OSMates.app/Contents/Helpers/osmates"
    cleanup_args = ["runner", "gitlab", "cleanup"]
```

5. Restart GitLab Runner.

The clone is deleted when the job ends, fails or is canceled. If GitLab Runner stops first, OSMates deletes the clone itself.

For a macOS template, add `limit = 2` to the runner's section. A third job then waits in GitLab.

## Limits

- Your Mac runs two macOS clones at once, across every pool and job.
- A pool has 1 to 16 slots. A macOS pool has at most 2.
- A job waits for its clone to start, unless a slot was ready before the job came.
- Keep the runner in the template up to date. An older runner updates itself in each clone before its job.
- GitHub's runner for Windows on arm64 is a preview at GitHub.
