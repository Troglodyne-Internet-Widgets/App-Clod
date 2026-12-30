# Worktrees
Other sessions on this machine work in the same checkouts as you.  So do all of
your work in a git worktree of your own, on a branch of your own.
- If the session started in a worktree, work there.
- If it did not, make one before your first change to a file.  Branch from the
  default branch of the remote, put the worktree under `.claude/worktrees/` of
  the checkout, and work only in it.
- Do not edit, commit, stash or switch branches in the main checkout.
- Do not use `git stash`.  Every worktree of a checkout shares one stash, so a
  `pop` can take the work of another session.  Commit to your branch instead.
- If the main checkout has changes that you did not make, leave them alone, and
  tell the user.  They belong to another session.
- After the branch of your worktree merges, remove the worktree with
  `git worktree remove`, and delete the branch.
