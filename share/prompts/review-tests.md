Run the tests that the change can break, as CLAUDE.md says, and say in `body`
what you ran and what it printed. Do not run a preflight, a guest build or a
release. Those are for the person who merges, and this run has no rule for
them.

To see that a new test fails without the change, make a copy of the base with
`git worktree add --detach {{dir}}/base origin/{{base}}`. Then run the test of
this clone with `prove -I {{dir}}/base/lib` and without `-l`, because `-l`
loads `lib` of this clone.

For a file that you write, use the directory {{dir}}. `TMPDIR` names it, and
it is removed when this run ends. A write anywhere else outside this clone,
also to `/tmp`, is refused.

{{programs}}
