#!/bin/bash
# cdwt - cd into a git worktree (or repository) by branch or folder name
#
# Scans the project roots for git checkouts and resolves NAME against both the
# folder name and the checked-out branch, so a worktree whose folder differs
# from its branch can be reached by either.
#
# Usage: cdwt [NAME]
#   --list, -l   List every known checkout (folder, branch, path)
#   --help, -h   Show help message and exit
#
# Matching is case-insensitive: an exact folder or branch match wins, then a
# unique prefix, then a unique substring. When several checkouts match they are
# listed, or picked with fzf when it is installed and stdin is a TTY. Without
# NAME, fzf opens a picker over every checkout.
#
# Speed: a plain folder scan runs first and an exact folder-name match cds
# straight away. Only otherwise does it ask git (`git worktree list
# --porcelain`), in parallel and only for repositories that have linked
# worktrees. In WSL, repositories on /mnt/<drive> are queried with git.exe when
# it is available, which is much faster across the Windows mount.
#
# Environment:
#   CDWT_ROOTS   Colon-separated roots to scan. Default: ~/projects and
#                ~/projects/copilot-worktrees; in WSL also /mnt/d/projects and
#                /mnt/d/projects/copilot-worktrees. Missing roots are skipped.
#   CDWT_FZF=0   Never open fzf; list ambiguous matches instead.
#
# Examples:
#   cdwt devsecninja-openclaw-trek-read-only   # by branch name
#   cdwt devsecninja-didactic-broccoli         # by worktree folder name
#   cdwt openclaw                              # unique substring
#   cdwt --list                                # show everything cdwt knows

_cdwt_is_wsl() {
    [ -n "${WSL_DISTRO_NAME:-}" ] || [ -e /proc/sys/fs/binfmt_misc/WSLInterop ]
}

# _cdwt_roots -> existing roots, one per line.
_cdwt_roots() {
    local roots="${CDWT_ROOTS:-}" root
    if [ -z "${roots}" ]; then
        roots="${HOME}/projects:${HOME}/projects/copilot-worktrees"
        if _cdwt_is_wsl; then
            roots="/mnt/d/projects:/mnt/d/projects/copilot-worktrees:${roots}"
        fi
    fi
    printf '%s\n' "${roots}" | tr ':' '\n' | while IFS= read -r root; do
        if [ -n "${root}" ] && [ -d "${root}" ]; then
            printf '%s\n' "${root%/}"
        fi
    done
}

# _cdwt_scan -> "name<TAB>-<TAB>path" for every checkout one or two levels
# below a root (a folder with a .git entry). Does not descend into checkouts.
_cdwt_scan() {
    # zsh aborts on an unmatched glob; bash keeps it literal (filtered below).
    [ -n "${ZSH_VERSION:-}" ] && setopt localoptions nullglob
    local root dir sub
    _cdwt_roots | while IFS= read -r root; do
        for dir in "${root}"/*/ "${root}"/.[!.]*/; do
            dir="${dir%/}"
            [ -d "${dir}" ] || continue
            if [ -e "${dir}/.git" ]; then
                printf '%s\t-\t%s\n' "${dir##*/}" "${dir}"
                continue
            fi
            for sub in "${dir}"/*/ "${dir}"/.[!.]*/; do
                sub="${sub%/}"
                if [ -e "${sub}/.git" ]; then
                    printf '%s\t-\t%s\n' "${sub##*/}" "${sub}"
                fi
            done
        done
    done
}

# _cdwt_git_entries REPO... -> "name<TAB>branch<TAB>path" from
# `git worktree list --porcelain`, queried in parallel.
_cdwt_git_entries() {
    [ $# -gt 0 ] || return 0
    [ -n "${ZSH_VERSION:-}" ] && setopt localoptions nullglob
    local tmp use_exe="" wsl="" name branch dir
    tmp="$(mktemp -d)" || return 1
    if _cdwt_is_wsl; then
        wsl=1
        command -v git.exe >/dev/null 2>&1 && use_exe=1
    fi

    # A subshell keeps the shell's job control quiet about the background jobs.
    (
        i=0
        for repo in "$@"; do
            i=$((i + 1))
            case "${repo}" in
            /mnt/[a-z]/*)
                if [ -n "${use_exe}" ]; then
                    (cd "${repo}" && git.exe worktree list --porcelain) >"${tmp}/${i}" 2>/dev/null &
                    continue
                fi
                ;;
            *) ;;
            esac
            git -C "${repo}" worktree list --porcelain >"${tmp}/${i}" 2>/dev/null &
        done
        wait
    )

    awk -v wsl="${wsl}" '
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
            if (wsl && p ~ /^[A-Za-z]:\//) p = "/mnt/" tolower(substr(p, 1, 1)) substr(p, 3)
            next
        }
        /^branch / { b = substr($0, 8); sub(/^refs\/heads\//, "", b); next }
        /^bare$/ { bare = 1; next }
        END { emit() }
    ' "${tmp}"/* /dev/null | while IFS="$(printf '\t')" read -r name branch dir; do
        if [ -d "${dir}" ]; then
            printf '%s\t%s\t%s\n' "${name}" "${branch}" "${dir}"
        fi
    done
    rm -rf "${tmp}"
}

# _cdwt_targets <SCAN -> one checkout per git repository to run
# `git worktree list` in: every repository with linked worktrees, plus a linked
# worktree for each repository that lives outside the roots (found through
# the "gitdir: <repo>/.git/worktrees/<name>" line of its .git file).
_cdwt_targets() {
    local name branch dir wsl=""
    _cdwt_is_wsl && wsl=1
    while IFS="$(printf '\t')" read -r name branch dir; do
        [ -n "${dir}" ] || continue
        if [ -d "${dir}/.git/worktrees" ]; then
            printf 'M\t%s\n' "${dir}"
        elif [ -f "${dir}/.git" ]; then
            printf 'L\t%s\n' "${dir}"
        fi
    done | awk -F'\t' -v wsl="${wsl}" '
        $1 == "M" { main[$2 "/.git"] = 1; print $2; next }
        $1 == "L" { link[++n] = $2 }
        END {
            for (i = 1; i <= n; i++) {
                f = link[i] "/.git"
                line = ""
                if ((getline line < f) <= 0) continue
                close(f)
                sub(/\r$/, "", line)
                if (line !~ /^gitdir: /) continue
                c = substr(line, 9)
                gsub(/\\/, "/", c)
                if (c !~ /\/worktrees\/[^\/]+\/?$/) continue
                sub(/\/worktrees\/[^\/]+\/?$/, "", c)
                if (wsl && c ~ /^[A-Za-z]:\//) c = "/mnt/" tolower(substr(c, 1, 1)) substr(c, 3)
                if (!(c in main) && !(c in seen)) { seen[c] = 1; print link[i] }
            }
        }
    '
}

# _cdwt_entries SCAN -> git entries merged with the folder scan, one line per
# path, sorted by name.
_cdwt_entries() {
    local scan="${1}" dir
    set --
    while IFS= read -r dir; do
        set -- "$@" "${dir}"
    done < <(printf '%s\n' "${scan}" | _cdwt_targets)

    {
        _cdwt_git_entries "$@"
        printf '%s\n' "${scan}"
    } | awk -F'\t' 'NF >= 3 && !seen[$3]++' | LC_ALL=C sort -f
}

# _cdwt_match LEVEL QUERY <ENTRIES -> entries matching at LEVEL
# (exact, prefix or substring), case-insensitively on folder or branch.
_cdwt_match() {
    awk -F'\t' -v level="${1}" -v q="${2}" '
        BEGIN { q = tolower(q) }
        NF >= 3 {
            n = tolower($1); b = ($2 == "-" ? "" : tolower($2))
            if (level == "exact") ok = (n == q || b == q)
            else if (level == "prefix") ok = (index(n, q) == 1 || (b != "" && index(b, q) == 1))
            else ok = (index(n, q) > 0 || index(b, q) > 0)
            if (ok) print
        }
    '
}

_cdwt_format() {
    awk -F'\t' '{ printf "%-36s %-44s %s\n", $1, $2, $3 }'
}

# _cdwt_names_refresh -> fill _CDWT_NAMES_CACHE with folder and branch names
# for tab completion, at most every 30s. Call it directly (not in a command
# substitution) so the cache survives between <Tab> presses.
_cdwt_names_refresh() {
    if [ -z "${_CDWT_NAMES_CACHE:-}" ] || [ $((SECONDS - ${_CDWT_NAMES_TIME:-0})) -ge 30 ]; then
        _CDWT_NAMES_CACHE="$(_cdwt_entries "$(_cdwt_scan)" | awk -F'\t' '{ print $1; if ($2 != "-") print $2 }' | sort -u)"
        _CDWT_NAMES_TIME="${SECONDS}"
    fi
}

_cdwt_names() {
    _cdwt_names_refresh
    printf '%s\n' "${_CDWT_NAMES_CACHE}"
}

cdwt() {
    local query="" list=false
    while [ $# -gt 0 ]; do
        case "${1}" in
        -h | --help)
            echo "Usage: cdwt [NAME]"
            echo "cd into a git worktree or repository by branch or folder name"
            echo ""
            echo "Options:"
            echo "  -l, --list    List every known checkout (folder, branch, path)"
            echo "  -h, --help    Show this help message"
            echo ""
            echo "Matching: exact folder/branch, then unique prefix, then unique substring."
            echo "Roots: \$CDWT_ROOTS (colon-separated); CDWT_FZF=0 disables the fzf picker."
            return 0
            ;;
        -l | --list)
            list=true
            ;;
        -*)
            echo "cdwt: unknown option: ${1}" >&2
            echo "Use 'cdwt --help' for usage information" >&2
            return 1
            ;;
        *)
            if [ -n "${query}" ]; then
                echo "cdwt: expected one NAME, got: ${query} ${1}" >&2
                return 1
            fi
            query="${1}"
            ;;
        esac
        shift
    done

    local can_pick=false
    if [ "${CDWT_FZF:-1}" != "0" ] && [ -t 0 ] && command -v fzf >/dev/null 2>&1; then
        can_pick=true
    fi

    local scan hits
    scan="$(_cdwt_scan)"

    # Fast path: an exact folder-name match needs no git at all.
    if [ -n "${query}" ] && [ "${list}" = false ]; then
        hits="$(printf '%s\n' "${scan}" | _cdwt_match exact "${query}")"
        if [ -n "${hits}" ] && [ "$(printf '%s\n' "${hits}" | wc -l)" -eq 1 ]; then
            cd "$(printf '%s\n' "${hits}" | cut -f3)" || return 1
            return 0
        fi
    fi

    local entries
    entries="$(_cdwt_entries "${scan}")"
    if [ -z "${entries}" ]; then
        echo "cdwt: no git checkouts found under: $(_cdwt_roots | tr '\n' ' ')" >&2
        return 1
    fi

    if [ "${list}" = true ]; then
        if [ -n "${query}" ]; then
            printf '%s\n' "${entries}" | _cdwt_match substring "${query}" | _cdwt_format
        else
            printf '%s\n' "${entries}" | _cdwt_format
        fi
        return 0
    fi

    local pick
    if [ -z "${query}" ]; then
        if [ "${can_pick}" = false ]; then
            echo "Usage: cdwt [NAME]  (install fzf for an interactive picker; see 'cdwt --list')" >&2
            return 1
        fi
        pick="$(printf '%s\n' "${entries}" | fzf --prompt='worktree> ' --height=20 --no-multi)" || return 1
        cd "$(printf '%s\n' "${pick}" | cut -f3)" || return 1
        return 0
    fi

    local level count
    for level in exact prefix substring; do
        hits="$(printf '%s\n' "${entries}" | _cdwt_match "${level}" "${query}")"
        [ -n "${hits}" ] || continue
        count="$(printf '%s\n' "${hits}" | wc -l)"
        if [ "${count}" -eq 1 ]; then
            cd "$(printf '%s\n' "${hits}" | cut -f3)" || return 1
            return 0
        fi
        if [ "${can_pick}" = true ]; then
            pick="$(printf '%s\n' "${hits}" | fzf --prompt='worktree> ' --height=20 --no-multi --query="${query}")" || return 1
            cd "$(printf '%s\n' "${pick}" | cut -f3)" || return 1
            return 0
        fi
        echo "cdwt: '${query}' matches ${count##* } checkouts; be more specific:" >&2
        printf '%s\n' "${hits}" | _cdwt_format >&2
        return 1
    done

    echo "cdwt: no worktree or repository matches '${query}'" >&2
    return 1
}

# If script is executed directly (not sourced), run the function
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    cdwt "$@"
fi
