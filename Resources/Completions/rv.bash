_rv() {
  local cur="${COMP_WORDS[COMP_CWORD]}"
  local cmd="${COMP_WORDS[1]}"
  if [[ $COMP_CWORD -eq 1 ]]; then
    COMPREPLY=( $(compgen -W "run opencode claude codex agy pi box workspace test try term wait undo review why explain check prompt news week tune packs protect policy rule scan unlock allow-once allowlist service hook setup init uninstall upgrade doctor safety proposals blocks log guard watch host hooks agents pause observe auto analytics usage audit secrets keys keep auth login mcp connect managed report operator egress" -- "$cur") )
    return
  fi
  case "$cmd" in
    box)
      COMPREPLY=( $(compgen -W "list setup tidy --linux --mac --profile" -- "$cur") )
      ;;
    workspace)
      COMPREPLY=( $(compgen -W "start attach status close" -- "$cur") )
      ;;
    unlock|allow-once)
      COMPREPLY=( $(compgen -W "mint list clear" -- "$cur") )
      ;;
    allowlist)
      COMPREPLY=( $(compgen -W "add add-command list remove validate" -- "$cur") )
      ;;
    packs)
      COMPREPLY=( $(compgen -W "enable disable info" -- "$cur") )
      ;;
    rule)
      COMPREPLY=( $(compgen -W "keep undo" -- "$cur") )
      ;;
    policy)
      if [[ $COMP_CWORD -eq 3 && "${COMP_WORDS[2]}" == ceiling ]]; then
        COMPREPLY=( $(compgen -W "show set" -- "$cur") )
      else
        COMPREPLY=( $(compgen -W "show list draft validate export apply rollback check ceiling" -- "$cur") )
      fi
      ;;
    scan)
      COMPREPLY=( $(compgen -W "sessions" -- "$cur") )
      ;;
    safety)
      COMPREPLY=( $(compgen -W "normal strict" -- "$cur") )
      ;;
    proposals)
      COMPREPLY=( $(compgen -W "list approve reject" -- "$cur") )
      ;;
    host)
      COMPREPLY=( $(compgen -W "list mode" -- "$cur") )
      ;;
    operator)
      COMPREPLY=( $(compgen -W "propose proposal-status" -- "$cur") )
      ;;
    egress)
      COMPREPLY=( $(compgen -W "pending show approve deny denials" -- "$cur") )
      ;;
  esac
}
complete -F _rv rv
