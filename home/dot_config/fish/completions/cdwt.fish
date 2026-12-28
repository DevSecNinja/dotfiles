# Completions for cdwt (defined in functions/cdwt.fish).
# `functions -q cdwt` autoloads cdwt.fish, which also defines _cdwt_names.
complete -c cdwt -f
complete -c cdwt -s l -l list -d "List every known checkout"
complete -c cdwt -s h -l help -d "Show help message"
complete -c cdwt -n "functions -q cdwt; and __fish_is_first_arg" -a "(_cdwt_names)" -d "Worktree or branch"
