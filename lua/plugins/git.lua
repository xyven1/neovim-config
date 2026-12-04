local confirm = function(message, callback)
  return function()
    if vim.fn.confirm(message, '&Yes\n&Cancel', 1) == 1 then
      callback()
    end
  end
end

---@param cmd string[]
---@return string? stdout trimmed, nil on failure or empty output
local function system(cmd)
  local res = vim.system(cmd, { text = true }):wait()
  local out = vim.trim(res.stdout or '')
  return res.code == 0 and out ~= '' and out or nil
end

--- Base branch of the current PR (falling back to the repo default branch), per the gh cli.
--- Prefers the remote-tracking ref since the local branch is often stale.
---@return string?
local function gh_base_branch()
  local branch = system({ 'gh', 'pr', 'view', '--json', 'baseRefName', '-q', '.baseRefName' })
      or system({ 'gh', 'repo', 'view', '--json', 'defaultBranchRef', '-q', '.defaultBranchRef.name' })
  if not branch then return nil end
  local remote = 'origin/' .. branch
  return system({ 'git', 'rev-parse', '--verify', '--quiet', remote }) and remote or branch
end

--- Merge-base of HEAD and a branch.
---@param branch string?
---@return string? sha nil (after notifying) if it can't be resolved
local function merge_base(branch)
  if not branch then
    vim.notify('Could not determine base branch', vim.log.levels.ERROR)
    return nil
  end
  local sha = system({ 'git', 'merge-base', 'HEAD', branch })
  if not sha then vim.notify('No merge-base with ' .. branch, vim.log.levels.ERROR) end
  return sha
end

---@alias ApplyBase fun(rev: string, label: string)

--- Keymap rhs applying the merge-base with the PR base branch (per gh).
---@param apply ApplyBase
local function gh_merge_base(apply)
  return function()
    local branch = gh_base_branch()
    local base = merge_base(branch)
    if base then apply(base, 'merge-base with ' .. branch) end
  end
end

--- Gitsigns base of a repo. Kept per repo root since a base from one repo (e.g. a merge-base sha)
--- usually doesn't exist in others, which gitsigns' global base would apply it to (and error).
--- In `vim.g` as spec files can be loaded more than once.
---@param root string?
---@return string?
local function repo_base(root)
  return root and (vim.g.gitsigns_repo_bases or {})[root]
end

--- Apply its repo's base to a buffer (nil reverts to the default base).
---@param bufnr integer
local function apply_repo_base(bufnr)
  local root = vim.b[bufnr].gitsigns_status_dict.root
  vim.api.nvim_buf_call(bufnr, function() require('gitsigns').change_base(repo_base(root)) end)
end

--- Set the gitsigns base of the cwd's repo, for its open and future (see `on_attach`) buffers.
---@param rev string? nil resets to the index
---@param label string?
local function gitsigns_base(rev, label)
  local root = system({ 'git', 'rev-parse', '--show-toplevel' })
  if not root then return vim.notify('Not in a git repo', vim.log.levels.ERROR) end
  local bases = vim.g.gitsigns_repo_bases or {}
  bases[root] = rev
  vim.g.gitsigns_repo_bases = bases
  for _, bufnr in ipairs(vim.api.nvim_list_bufs()) do
    if (vim.b[bufnr].gitsigns_status_dict or {}).root == root then apply_repo_base(bufnr) end
  end
  vim.notify('Gitsigns base: ' .. (label or 'index'))
end

---@type ApplyBase
local function diffview_base(rev)
  vim.cmd.DiffviewOpen(rev)
end

--- Mark whether a buffer is shown in diffview's inline layout. While `b:diffview_inline` is set
--- ufo's fold providers are disabled (see its `provider_selector`), so that it only renders the
--- layout's own folds. Providers are selected on attach, hence the re-attach.
---@param bufnr integer
---@param inline boolean
local function set_inline(bufnr, inline)
  if not vim.api.nvim_buf_is_valid(bufnr) or (vim.b[bufnr].diffview_inline or false) == inline then return end
  vim.b[bufnr].diffview_inline = inline or nil
  if package.loaded['ufo'] and require('ufo').hasAttached(bufnr) then
    require('ufo').detach(bufnr)
    require('ufo').attach(bufnr)
  end
end

--- Pick a commit on a branch with fzf to use as a base.
---@param branch string
---@param apply ApplyBase
local function pick_commit(branch, apply)
  require('fzf-lua').git_commits({
    prompt = branch .. '> ',
    cmd = require('fzf-lua.config').globals.git.commits.cmd .. ' ' .. vim.fn.shellescape(branch),
    actions = {
      ['enter'] = function(selected)
        local sha = selected[1] and selected[1]:match('^%S+')
        if sha then apply(sha, sha .. ' on ' .. branch) end
      end,
    },
  })
end

--- Pick a branch with fzf to use as a base: its merge-base with HEAD, or its tip (ctrl-t toggles),
--- or a commit on it (ctrl-l).
---@param apply ApplyBase
local function pick_base(apply)
  local use_merge_base = true
  local function branch(selected) return selected[1] and selected[1]:match('%s-[%+%*]?%s+([^ ]+)') end
  require('fzf-lua').git_branches({
    prompt = 'Merge-base> ',
    actions = {
      ['enter'] = function(selected)
        local b = branch(selected)
        if not b then return end
        if not use_merge_base then return apply(b, b) end
        local base = merge_base(b)
        if base then apply(base, 'merge-base with ' .. b) end
      end,
      ['ctrl-t'] = {
        fn = function() use_merge_base = not use_merge_base end,
        exec_silent = true,
        -- flip the prompt in step with the flag; plain `&&`/`||` so it runs under fish and sh alike
        postfix = [[transform-prompt(echo "$FZF_PROMPT" | grep -q Merge && echo "Branch tip> " || echo "Merge-base> ")]],
        header = 'toggle merge-base',
      },
      ['ctrl-l'] = {
        fn = function(selected)
          local b = branch(selected)
          if b then pick_commit(b, apply) end
        end,
        header = 'pick commit',
      },
      ['ctrl-x'] = false,
      ['ctrl-a'] = false,
    },
  })
end

return {
  {
    'lewis6991/gitsigns.nvim',
    dependencies = { 'nvim-lua/plenary.nvim' },
    event = 'LazyFile',
    cmd = { 'Gitsigns' },
    opts = {
      on_attach = function(bufnr)
        local status = vim.b[bufnr].gitsigns_status_dict
        if not repo_base(status and status.root) then return end
        -- apply once the first diff (against the default base) lands, or it overwrites ours
        vim.api.nvim_create_autocmd('User', {
          pattern = 'GitSignsUpdate',
          callback = function(ev)
            if ev.data.buffer ~= bufnr then return end
            apply_repo_base(bufnr)
            return true
          end,
        })
      end,
      signs = {
        add          = { text = '┃' },
        change       = { text = '┃' },
        delete       = { text = '╽' },
        topdelete    = { text = '╿' },
        changedelete = { text = '┣' },
        untracked    = { text = '┆' },
      },
      signs_staged = {
        add          = { text = '┃' },
        change       = { text = '┃' },
        delete       = { text = '╽' },
        topdelete    = { text = '╿' },
        changedelete = { text = '┣' },
        untracked    = { text = '┆' },
      },
    },
    keys = {
      { '[h',         function() require 'gitsigns'.nav_hunk('prev') end,            desc = 'Previous hunk' },
      { ']h',         function() require 'gitsigns'.nav_hunk('next') end,            desc = 'Next hunk' },
      { '<leader>h',  '',                                                            desc = 'Git Hunk' },
      { '<leader>hs', function() require 'gitsigns'.stage_hunk() end,                desc = 'Stage hunk' },
      { '<leader>hi', function() require 'gitsigns'.toggle_current_line_blame() end, desc = 'Toggle current line blame' },
      { '<leader>hr', function() require 'gitsigns'.reset_hunk() end,                desc = 'Reset hunk' },
      { '<leader>hS', function() require 'gitsigns'.stage_buffer() end,              desc = 'Stage buffer' },
      { '<leader>hp', function() require 'gitsigns'.preview_hunk_inline() end,       desc = 'Preview hunk inline' },
      { '<leader>hP', function() require 'gitsigns'.preview_hunk() end,              desc = 'Preview hunk' },
      { '<leader>hb', function() require 'gitsigns'.blame_line({ full = true }) end, desc = 'Blame line' },
      { '<leader>hB', function() require 'gitsigns'.blame() end,                     desc = 'Blame buffer' },
      { '<leader>hd', function() require 'gitsigns'.diffthis() end,                  desc = 'Diff this' },
      { '<leader>hD', function() require 'gitsigns'.diffthis('~') end,               desc = 'Diff this (cached)' },
      { '<leader>hm', gh_merge_base(gitsigns_base),                                  desc = 'Base: merge-base with PR base (gh)' },
      { '<leader>hM', function() pick_base(gitsigns_base) end,                       desc = 'Base: pick branch (fzf)' },
      { '<leader>hc', function() gitsigns_base() end,                                desc = 'Base: reset to index' },
      { 'ah',         function() require 'gitsigns'.select_hunk() end,               desc = 'Select hunk',                       mode = { 'o', 'x' } },

      {
        '<leader>hR',
        confirm('Are you sure you want to reset the buffer?', function() require 'gitsigns'.reset_buffer() end),
        desc = 'Reset buffer',
      },
      {
        '<leader>hs',
        function() require 'gitsigns'.stage_hunk { vim.fn.line('.'), vim.fn.line('v') } end,
        desc = 'Stage hunk',
        mode = 'v',
      },
      {
        '<leader>hr',
        function() require 'gitsigns'.reset_hunk { vim.fn.line('.'), vim.fn.line('v') } end,
        desc = 'Reset hunk',
        mode = 'v'
      },
      {
        '<leader>hw',
        function() require 'gitsigns'.toggle_word_diff() end,
        desc = 'Reset hunk',
        mode = 'v',
      },
    }
  },
  {
    'dlyongemallo/diffview-plus.nvim',
    main = 'diffview',
    dependencies = {
      'nvim-tree/nvim-web-devicons',
    },
    opts = {
      enhanced_diff_hl = true,
      view = {
        default = {
          layout = "diff1_inline",
        },
        inline = {
          fold_unchanged = true,
        },
      },
      hooks = {
        -- keep diffview's tabs out of saved sessions (see save_session in session.lua)
        view_opened = function(view)
          vim.t[view.tabpage].session_ignore = true
        end,
        diff_buf_win_enter = function(bufnr, _, ctx)
          set_inline(bufnr, ctx.layout_name == 'diff1_inline')
        end,
        view_closed = function()
          for _, bufnr in ipairs(vim.api.nvim_list_bufs()) do set_inline(bufnr, false) end
        end,
      },
    },
    cmd = { 'DiffviewOpen', 'DiffviewClose', 'DiffviewFileHistory' },
    keys = {
      { '<leader>gd', '<cmd>DiffviewOpen<cr>',                 desc = 'Open diff view' },
      { '<leader>gm', gh_merge_base(diffview_base),            desc = 'Diff to merge-base with PR base (gh)' },
      { '<leader>gM', function() pick_base(diffview_base) end, desc = 'Diff to picked branch (fzf)' },
      { '<leader>gh', '<cmd>DiffviewFileHistory %<cr>',        desc = 'Git file history' },
    }
  },
  {
    'pwntester/octo.nvim',
    dependencies = {
      'nvim-lua/plenary.nvim',
      'ibhagwan/fzf-lua',
      'nvim-tree/nvim-web-devicons',
    },
    cmd = { 'Octo' },
    keys = {
      { '<leader>go', '<cmd>Octo<cr>', desc = 'Open GitHub UI' }
    },
    opts = {
      picker = 'fzf-lua',
      picker_config = {
        mappings = {
          -- open_in_browser = { lhs = '<C-s-b>', desc = 'open issue in browser' },
        }
      },
      mappings = {
        issue = {
          -- open_in_browser = { lhs = '<C-S-b>', desc = 'open issue in browser' },
        },
        pull_request = {
          -- open_in_browser = { lhs = '<C-S-b>', desc = 'open PR in browser' },
        },
      }
    }
  }
}
