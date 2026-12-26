#compdef rv

_rv() {
  local -a commands
  commands=(
    'run:Run a command with secrets as placeholders'
    'opencode:Launch OpenCode with workspace write containment'
    'claude:Run Claude Code in a box on the login rv holds'
    'codex:Run Codex in a box on the login rv holds'
    'agy:Run Antigravity CLI in a box on the Gemini key rv holds'
    'pi:Run Pi in a box on the model keys rv holds'
    'box:Run an agent in a box for this repo'
    'browser:Watch or sign in the box browser'
    'workspace:Attach to the persistent workspace host'
    'status:Who rv covers and what it stopped today'
    'test:Evaluate a command'
    'try:Watch rv stop a fake agent in a throwaway repo'
    'term:Watch what rv is doing, full screen'
    'why:Why rv stopped a command, or let it run'
    'undo:Restore what a reset or delete removed'
    'review:Have Opus 5.5 review a box finished code'
    'pause:Pause rv for a while (owner only)'
    'observe:Let everything run, log would-stops (owner only)'
    'analytics:Turn anonymized usage counts off or on'
    'auto:On-device model also stops risky commands'
    'usage:What agents spent today; a daily line'
    'explain:Explain a decision'
    'check:Check a plan before an agent runs it'
    'prompt:One glyph for your shell prompt'
    'news:What is new in this rv, measured on your week'
    'week:Your week with rv'
    'tune:Teach the judge, was rv right to worry'
    'packs:List and enable packs'
    'protect:Protect a tool'
    'policy:Typed rules'
    'rule:Plain English in, a tested rule out'
    'scan:Session forensics'
    'allowlist:Manage permanent user-layer exceptions'
    'service:Service status'
    'hook:Host hook child'
    'setup:Install hooks'
    'init:Generate a runtime resource profile'
    'uninstall:Remove rv-owned files'
    'upgrade:Get the newest rv, rehearsed on your last 7 days'
    'doctor:Read-only health'
    'safety:Show or set normal or strict'
    'proposals:Approve or decline loosen proposals'
    'blocks:List recent denials'
    'log:What rv stopped or would stop'
    'guard:Guard an agent (host mode block)'
    'watch:Watch an agent (host mode observe)'
    'hooks:Each agent, its hook, and on, watch or off'
    'agents:Same as rv hooks'
    'host:Per-host mode: block, observe, or off'
    'audit:Unified audit trail'
    'keep:Keep the key on your clipboard'
    'secrets:Secrets agents use through placeholders'
    'keys:Every key at a glance'
    'auth:Sign in to apps and agents: login, logout, status'
    'login:App logins agents use through rv'
    'mcp:Find, review, and govern MCP servers'
    'connect:Link this machine to an rv Console; status shows last sent, lag, errors'
    'managed:Organization policy: status, verify, keygen, sign'
    'report:Governance posture of this machine (MDM, --json)'
    'operator:Propose and poll identity launches'
    'egress:Review blocked network egress'
  )
  _arguments '1: :->cmds' '*:: :->args'
  case $state in
    cmds) _describe -t commands 'rv command' commands ;;
    args)
      case $words[1] in
        box)
          local -a bx
          bx=('list:List boxes' 'setup:Set up Mac boxes once' 'tidy:Move old box images to the trash')
          _describe -t commands 'box' bx
          ;;
        browser)
          local -a br
          br=('share:Sign the box in to one site' 'forget:Sign out and delete the login')
          _describe -t commands 'browser' br
          ;;
        workspace)
          local -a ws
          ws=('start:Start or attach' 'attach:Attach until stdin closes' 'status:Show the live host' 'close:Close the workspace')
          _describe -t commands 'workspace' ws
          ;;
        allowlist)
          local -a al
          al=('add:Add rule' 'add-command:Add exact command' 'list:List' 'remove:Remove' 'validate:Validate')
          _describe -t commands 'allowlist' al
          ;;
        packs)
          local -a pk
          pk=('enable:Enable a pack' 'disable:Disable a pack' 'info:Pack details')
          _describe -t commands 'packs' pk
          ;;
        rule)
          local -a ru
          ru=('keep:Keep an agent rule for good' 'undo:Take back the last rule')
          _describe -t commands 'rule' ru
          ;;
        policy)
          if [[ $words[2] == ceiling && CURRENT -eq 3 ]]; then
            local -a pc
            pc=('show:Print ceiling.toml' 'set:Replace ceiling.toml')
            _describe -t commands 'policy ceiling' pc
          else
            local -a po
            po=('show:List rules' 'list:List policy revisions' 'draft:Compile English' 'validate:Validate' 'export:Export' 'apply:Apply' 'rollback:Restore an earlier revision' 'check:Check against the ceiling' 'ceiling:Show or set the ceiling')
            _describe -t commands 'policy' po
          fi
          ;;
        scan)
          local -a sc
          sc=('sessions:Scan host session stores')
          _describe -t commands 'scan' sc
          ;;
        safety)
          local -a sf
          sf=('normal:File-tool secrets plus shell evaluate' 'strict:Also deny ls / test / stat of a catalog path')
          _describe -t commands 'safety' sf
          ;;
        proposals)
          local -a pr
          pr=('list:Show proposals' 'approve:Approve one with your owner check' 'reject:Decline one; nothing changes')
          _describe -t commands 'proposals' pr
          ;;
        operator)
          local -a op
          op=('propose:Propose one identity launch' 'proposal-status:Poll one proposal status')
          _describe -t commands 'operator' op
          ;;
        egress)
          local -a eg
          eg=('pending:List network proposals awaiting a human' 'show:Show one network proposal' 'approve:Approve one network proposal' 'deny:Deny one network proposal' 'denials:Show recent proxy denials')
          _describe -t commands 'egress' eg
          ;;
      esac
      ;;
  esac
}

# Autoloaded from fpath, this file is _rv's first call, so it completes too.
if [ "${funcstack[1]}" = _rv ]; then
  _rv "$@"
else
  compdef _rv rv
fi
