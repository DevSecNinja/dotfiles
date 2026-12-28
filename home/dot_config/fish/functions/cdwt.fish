function cdwt --description "cd into a git worktree or repository by branch or folder name"
    # cdwt - cd into a git worktree (or repository) by branch or folder name
    #
    # Scans the project roots for git checkouts and resolves NAME against both
    # the folder name and the checked-out branch, so a worktree whose folder
    # differs from its branch can be reached by either.
    #
    # Usage: cdwt [OPTIONS] [NAME]
    #
    # Options:
    #   -l, --list    List every known checkout (folder, branch, path)
    #   -h, --help    Show help message and exit
    #
    # Examples:
    #   cdwt devsecninja-openclaw-trek-read-only   # by branch name
    #   cdwt devsecninja-didactic-broccoli         # by worktree folder name
    #   cdwt openclaw                              # unique substring
    #   cdwt --list                                # show everything cdwt knows
    #
    # Notes:
    #   - Matching is case-insensitive: an exact folder or branch match wins,
    #     then a unique prefix, then a unique substring. Several matches are
    #     listed, or picked with fzf when it is installed and stdin is a TTY.
    #     Without NAME, fzf opens a picker over every checkout.
    #   - A plain folder scan runs first; an exact folder-name match cds
    #     straight away. Only otherwise is git asked (`git worktree list
    #     --porcelain`), in parallel and only for repositories with linked
    #     worktrees. In WSL, repositories on /mnt/<drive> use git.exe when
    #     available, which is much faster across the Windows mount.
    #   - CDWT_ROOTS: colon-separated roots. Default: ~/projects and
    #     ~/projects/copilot-worktrees; in WSL also /mnt/d/projects and
    #     /mnt/d/projects/copilot-worktrees. Missing roots are skipped.
    #   - CDWT_FZF=0 never opens fzf; ambiguous matches are listed instead.

    argparse --name=cdwt h/help l/list -- $argv
    or return 1

    if set -q _flag_help
        echo "Usage: cdwt [OPTIONS] [NAME]"
        echo ""
        echo "cd into a git worktree or repository by branch or folder name"
        echo ""
        echo "Options:"
        echo "  -l, --list    List every known checkout (folder, branch, path)"
        echo "  -h, --help    Show this help message"
        echo ""
        echo "Matching: exact folder/branch, then unique prefix, then unique substring."
        echo "Roots: \$CDWT_ROOTS (colon-separated); CDWT_FZF=0 disables the fzf picker."
        return 0
    end

    if test (count $argv) -gt 1
        echo "cdwt: expected one NAME, got: $argv" >&2
        return 1
    end
    set -l query $argv[1]

    set -l can_pick 0
    if test "$CDWT_FZF" != 0; and isatty stdin; and command -q fzf
        set can_pick 1
    end

    set -l scan (_cdwt_scan)

    # Fast path: an exact folder-name match needs no git at all.
    if test -n "$query"; and not set -q _flag_list
        set -l hits (_cdwt_match exact $query $scan)
        if test (count $hits) -eq 1
            cd (string split \t -- $hits[1])[3]
            return
        end
    end

    set -l entries (_cdwt_entries $scan)
    if test (count $entries) -eq 0
        echo "cdwt: no git checkouts found under: "(string join ' ' (_cdwt_roots)) >&2
        return 1
    end

    if set -q _flag_list
        if test -n "$query"
            _cdwt_format (_cdwt_match substring $query $entries)
        else
            _cdwt_format $entries
        end
        return 0
    end

    if test -z "$query"
        if test $can_pick -eq 0
            echo "Usage: cdwt [NAME]  (install fzf for an interactive picker; see 'cdwt --list')" >&2
            return 1
        end
        set -l pick (_cdwt_pick '' $entries)
        or return 1
        cd $pick
        return
    end

    for level in exact prefix substring
        set -l hits (_cdwt_match $level $query $entries)
        set -l n (count $hits)
        if test $n -eq 0
            continue
        end
        if test $n -eq 1
            cd (string split \t -- $hits[1])[3]
            return
        end
        if test $can_pick -eq 1
            set -l pick (_cdwt_pick $query $hits)
            or return 1
            cd $pick
            return
        end
        echo "cdwt: '$query' matches $n checkouts; be more specific:" >&2
        _cdwt_format $hits >&2
        return 1
    end

    echo "cdwt: no worktree or repository matches '$query'" >&2
    return 1
end

# --- helpers ----------------------------------------------------------------
# Defined alongside cdwt: fish sources this whole file when it autoloads cdwt,
# so these helpers come along with it. Entries are "name<TAB>branch<TAB>path"
# lines, with "-" for a missing branch.

function _cdwt_is_wsl
    set -q WSL_DISTRO_NAME; or test -e /proc/sys/fs/binfmt_misc/WSLInterop
end

function _cdwt_roots --description "Print the existing cdwt roots, one per line"
    set -l roots
    if test -n "$CDWT_ROOTS"
        set roots (string split ':' -- $CDWT_ROOTS)
    else
        set roots $HOME/projects $HOME/projects/copilot-worktrees
        if _cdwt_is_wsl
            set roots /mnt/d/projects /mnt/d/projects/copilot-worktrees $roots
        end
    end
    for root in $roots
        if test -n "$root"; and test -d "$root"
            # Physical path, so the scan and git (which reports physical
            # paths) agree on symlinked or relative roots.
            path resolve -- $root
        end
    end | awk '!seen[$0]++'
end

function _cdwt_scan --description "List checkouts one or two levels below the roots"
    # Overlapping roots (one inside another, or the same folder twice) reach a
    # checkout more than once; it is listed, and later queried with git, once.
    for root in (_cdwt_roots)
        for dir in $root/*/ $root/.*/
            set dir (string replace -r '/+$' '' -- $dir)
            if test -e $dir/.git
                printf '%s\t-\t%s\n' (string replace -r '.*/' '' -- $dir) $dir
                continue
            end
            for sub in $dir/*/ $dir/.*/
                set sub (string replace -r '/+$' '' -- $sub)
                if test -e $sub/.git
                    printf '%s\t-\t%s\n' (string replace -r '.*/' '' -- $sub) $sub
                end
            end
        end
    end | awk -F'\t' '!seen[$3]++'
end

function _cdwt_pick --description "Pick an entry in fzf and print its path" --argument-names query
    # Usage: _cdwt_pick QUERY ENTRY... (QUERY may be ""). With a query (the
    # user's NAME), extended search is off so characters such as ' ^ $ ! |
    # are matched literally instead of as fzf operators, which could
    # otherwise filter out every candidate cdwt matched.
    set -l pick
    if test -n "$query"
        set pick (printf '%s\n' $argv[2..-1] | fzf -i --no-extended --prompt='worktree> ' --height=20 --no-multi --query=$query)
        or return 1
    else
        set pick (printf '%s\n' $argv[2..-1] | fzf -i --prompt='worktree> ' --height=20 --no-multi)
        or return 1
    end
    test -n "$pick"; or return 1
    echo (string split \t -- $pick[1])[3]
end

function _cdwt_git_entries --description "Query git worktree lists for the given repositories in parallel"
    test (count $argv) -gt 0; or return 0
    set -l wsl 0
    set -l use_exe 0
    if _cdwt_is_wsl
        set wsl 1
        command -q git.exe; and set use_exe 1
    end
    set -l tmp (mktemp -d); or return 1

    # Background the git calls in sh so fish's job control stays quiet. An
    # inherited GIT_DIR (or similar) would override `-C`, so drop them there.
    command sh -c '
        unset GIT_DIR GIT_WORK_TREE GIT_COMMON_DIR GIT_INDEX_FILE CDPATH
        tmp=$1 use_exe=$2
        shift 2
        i=0
        for repo in "$@"; do
            i=$((i + 1))
            if [ "$use_exe" = 1 ]; then
                case $repo in
                /mnt/[a-z]/*)
                    # git.exe cannot follow gitdirs written by Linux git
                    # (/mnt/...); fall back to Linux git for those.
                    {
                        (cd "$repo" && git.exe worktree list --porcelain >"$tmp/$i" 2>/dev/null) ||
                            git -C "$repo" worktree list --porcelain >"$tmp/$i" 2>/dev/null
                    } &
                    continue
                    ;;
                esac
            fi
            git -C "$repo" worktree list --porcelain >"$tmp/$i" 2>/dev/null &
        done
        wait
    ' sh $tmp $use_exe $argv

    set -l files $tmp/*
    set -l lines (awk -v wsl=$wsl '
        function emit() {
            if (p != "" && !bare) {
                n = p
                sub(/\/+$/, "", n)
                sub(/.*\//, "", n)
                printf "%s\t%s\t%s\n", n, (b == "" ? "-" : b), p
            }
            p = ""; b = ""; bare = 0
        }
        { sub(/\r$/, "") }
        /^worktree / {
            emit()
            p = substr($0, 10)
            # Worktrees created from Windows record D:/... paths.
            if (wsl == 1 && p ~ /^[A-Za-z]:\//) p = "/mnt/" tolower(substr(p, 1, 1)) substr(p, 3)
            next
        }
        /^branch / { b = substr($0, 8); sub(/^refs\/heads\//, "", b); next }
        /^bare$/ { bare = 1; next }
        END { emit() }
    ' $files /dev/null)
    rm -rf $tmp

    for line in $lines
        set -l dir (string split \t -- $line)[3]
        if test -n "$dir"; and test -d "$dir"
            echo $line
        end
    end
end

function _cdwt_entries --description "Merge git worktree entries with the folder scan"
    set -l repos
    for line in $argv
        set -l dir (string split \t -- $line)[3]
        if test -n "$dir"; and test -d "$dir/.git/worktrees"
            set -a repos $dir
        end
    end
    set -l known (_cdwt_git_entries $repos)

    # One linked worktree per repository git has not reported yet, i.e. whose
    # repository lives outside the roots (from the "gitdir:
    # <repo>/.git/worktrees/<name>" line of its .git file). Only checkouts
    # missing from the git output are read, which is usually none.
    set -l wsl 0
    _cdwt_is_wsl; and set wsl 1
    set -l orphans (begin; printf '%s\n' $known; echo '#scan'; printf '%s\n' $argv; end | awk -F'\t' -v wsl=$wsl '
        !scan && $0 == "#scan" { scan = 1; next }
        !scan { if (NF >= 3) { known[$3] = 1; done[$3 "/.git"] = 1 } next }
        NF < 3 || ($3 in known) { next }
        {
            f = $3 "/.git"
            line = ""
            # Fails for a .git directory (a repository without worktrees).
            if ((getline line < f) <= 0) next
            close(f)
            sub(/\r$/, "", line)
            if (line !~ /^gitdir: /) next
            c = substr(line, 9)
            gsub(/\\\\/, "/", c)
            if (c !~ /\/worktrees\/[^\/]+\/?$/) next
            sub(/\/worktrees\/[^\/]+\/?$/, "", c)
            if (wsl == 1 && c ~ /^[A-Za-z]:\//) c = "/mnt/" tolower(substr(c, 1, 1)) substr(c, 3)
            if (!(c in done)) { done[c] = 1; print $3 }
        }
    ')

    begin
        printf '%s\n' $known
        _cdwt_git_entries $orphans
        printf '%s\n' $argv
    end | awk -F'\t' 'NF >= 3 && !seen[$3]++' | LC_ALL=C sort -f
end

function _cdwt_match --description "Filter entries by exact, prefix or substring match" --argument-names level query
    printf '%s\n' $argv[3..-1] | awk -F'\t' -v level=$level -v q=$query '
        BEGIN { q = tolower(q) }
        NF >= 3 {
            n = tolower($1); b = ($2 == "-" ? "" : tolower($2))
            if (level == "exact") ok = (n == q || b == q)
            else if (level == "prefix") ok = (index(n, q) == 1 || (b != "" && index(b, q) == 1))
            else ok = (index(n, q) > 0 || index(b, q) > 0)
            if (ok) print
        }
    '
end

function _cdwt_format
    test (count $argv) -gt 0; or return 0
    printf '%s\n' $argv | awk -F'\t' '{ printf "%-36s %-44s %s\n", $1, $2, $3 }'
end

function _cdwt_names --description "Folder and branch names for completion (cached for 30s)"
    set -l now (date +%s)
    if not set -q _cdwt_names_cache; or test (math $now - $_cdwt_names_time) -ge 30
        set -g _cdwt_names_cache (_cdwt_entries (_cdwt_scan) | awk -F'\t' '{ print $1; if ($2 != "-") print $2 }' | sort -u)
        set -g _cdwt_names_time $now
    end
    printf '%s\n' $_cdwt_names_cache
end
