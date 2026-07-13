# neotree-jj-adapter

Feed [Jujutsu](https://jj-vcs.dev/) status into
[neo-tree.nvim](https://github.com/nvim-neo-tree/neo-tree.nvim) filesystem
indicators — the same M/A/D marks normally powered by `git status`.

Useful for jj workspaces that have no `.git` at the workspace root, where
neo-tree's native git integration finds nothing. Colocated repos can keep
using git; workspaces fall back to jj.

## Install (lazy.nvim)

```lua
{
  "filipenf/neotree-jj-adapter",
  dependencies = { "nvim-neo-tree/neo-tree.nvim" },
  opts = {
    -- auto: jj when no .git, or when colocated git discovery fails;
    --       colocated + discoverable git → keep native git (default)
    -- jj:   always prefer jj inside a jj repo
    -- git:  only fall back to jj when git discovery fails
    prefer = "auto",
    -- Watch .jj/working_copy and fire GIT_EVENT so marks refresh after
    -- jj new / undo / etc. (in addition to neo-tree filesystem events)
    watch = true,
  },
  config = function(_, opts)
    require("neotree-jj-adapter").setup(opts)
  end,
},
-- Ensure this loads with neo-tree (load-order hack):
{
  "nvim-neo-tree/neo-tree.nvim",
  dependencies = { "neotree-jj-adapter" },
},
```

## How it works

1. Detects a jj workspace via `.jj` / `jj root`.
2. When selected by `prefer`, runs `jj diff` with a template that emits status
   chars (including conflicts via `target.conflict()`).
3. Maps `A`/`M`/`D`/`R`/`C`/`U` into porcelain-like codes neo-tree already
   understands (`U` → `UU` for conflict highlights).
4. Writes into `neo-tree.git.worktrees` and fires `GIT_STATUS_CHANGED`.
5. Optionally watches `.jj/working_copy` and fires `GIT_EVENT` for refresh.

### Semantics vs git

- Status is working-copy vs parent (`jj diff` default `-r @`), not
  index/worktree staging.
- Renames show as `R` on the target path (not D+A).
- Ignored (`!`) and untracked (`?`) marks are **not** populated. The adapter
  still marks those neo-tree status phases complete so the filesystem source
  does not fall back to `git ls-files` (which fails in jj-only workspaces).
- neo-tree "status vs base" (`base_lookup`) is ignored on the jj path.

## Compatibility

This is an **unofficial adapter** over neo-tree internals
(`neo-tree.git.find_worktree_info` / `status` / `status_async` / `worktrees`).
Setup feature-detects those APIs and refuses to patch if they are missing.
neo-tree upgrades may still require adjustments.

Known requirement: neo-tree filesystem `hide_gitignored` uses
`worktree.status_progress.ignored`. If that flag is unset, neo-tree runs
`git ls-files --ignored` and can assert on non-git roots.

## License

MIT
