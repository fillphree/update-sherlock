#!/usr/bin/env bash
# update-sherlock.sh — Investigate pending package updates on Debian-based systems
# Shows current/new versions, relevant changelog entries, and source code links.

set -euo pipefail

# ── Colours ──────────────────────────────────────────────────────────────────
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
CYAN='\033[0;36m'
MAGENTA='\033[0;35m'
BOLD='\033[1m'
DIM='\033[2m'
RESET='\033[0m'

DIVIDER="${BLUE}$(printf '─%.0s' {1..70})${RESET}"

# ── Helpers ───────────────────────────────────────────────────────────────────
die()  { echo -e "${RED}Error:${RESET} $*" >&2; exit 1; }
info() { echo -e "${CYAN}::${RESET} $*"; }
ok()   { echo -e "${GREEN}✔${RESET} $*"; }

check_debian() {
    [[ -f /etc/debian_version ]] || die "This script requires a Debian-based system."
    command -v apt &>/dev/null  || die "'apt' not found."
    command -v apt-cache &>/dev/null || die "'apt-cache' not found."
}

# ── Package list ──────────────────────────────────────────────────────────────
get_upgradable() {
    # Returns lines: "pkgname|current_ver|new_ver"
    apt list --upgradable 2>/dev/null \
        | grep -v '^Listing' \
        | grep -v '^$' \
        | while IFS= read -r line; do
            # apt output: name/repo new_ver arch [upgradable from: old_ver]
            pkg="${line%%/*}"
            new_ver="$(echo "$line" | awk '{print $2}')"
            old_ver="$(echo "$line" | grep -oP 'upgradable from: \K[^\]]+' || true)"
            [[ -z "$old_ver" ]] && old_ver="(unknown)"
            printf '%s|%s|%s\n' "$pkg" "$old_ver" "$new_ver"
        done
}

# ── Metadata ──────────────────────────────────────────────────────────────────
get_meta() {
    local pkg="$1"
    apt-cache show "$pkg" 2>/dev/null | head -60
}

extract_field() {
    local meta="$1" field="$2"
    # grep exits 1 on no match; suppress that so set -e doesn't kill the script
    echo "$meta" | grep -i "^${field}:" | head -1 | cut -d' ' -f2- | xargs || true
}

extract_desc() {
    local meta="$1"
    # Debian uses "Description:" or "Description-en:" depending on locale/apt version
    echo "$meta" | grep -i "^Description\(-en\)\?:" | head -1 | cut -d' ' -f2- | xargs || true
}

get_src_meta() {
    local pkg="$1"
    # apt-cache showsrc needs the source package name; fall back gracefully
    local srcpkg
    srcpkg="$(apt-cache show "$pkg" 2>/dev/null | grep '^Source:' | head -1 | awk '{print $2}' || true)"
    [[ -z "$srcpkg" ]] && srcpkg="$pkg"
    apt-cache showsrc "$srcpkg" 2>/dev/null | head -80 || true
}

# ── Changelog filtering ───────────────────────────────────────────────────────
# Debian changelogs look like:
#   package (new_ver) suite; urgency=...
#     * entry
#    -- maintainer  date
# We print entries until we hit a block whose version <= old_ver.

fetch_changelog() {
    local pkg="$1" old_ver="$2"
    local raw
    raw="$(timeout 20 apt changelog "$pkg" 2>/dev/null || true)"
    [[ -z "$raw" ]] && { echo "  (changelog unavailable)"; return; }

    # Walk through blocks, stop when the block version == old_ver (already installed)
    local in_block=0 block_ver="" printed=0 lines_printed=0 MAX_LINES=120
    # Regex stored in a variable avoids bash parser issues with [^)] inside [[]]
    local blk_re='^[a-zA-Z0-9.+:-]+[[:space:]]\(([^)]+)\)'
    while IFS= read -r line; do
        # Start of a new block: "pkgname (ver) ..."
        if [[ "$line" =~ $blk_re ]]; then
            block_ver="${BASH_REMATCH[1]}"
            # Stop if this block is at or below the currently installed version
            if dpkg --compare-versions "$block_ver" le "$old_ver" 2>/dev/null; then
                break
            fi
            in_block=1
            printed=1
        fi

        if (( in_block )); then
            echo "$line"
            (( lines_printed++ )) || true
            if (( lines_printed >= MAX_LINES )); then
                echo "  ... (truncated — run 'apt changelog $pkg' for full log)"
                break
            fi
        fi
    done <<< "$raw"

    if (( printed == 0 )); then
        # old_ver unknown or version compare failed — just show first block
        echo "$raw" | awk '
            /^ -- / { if(found) { print; exit } }
            { print; found=1 }
        ' | head -60
    fi
}

# ── Links ─────────────────────────────────────────────────────────────────────
# Parse the apt Filename field to get exact pool coordinates.
# Filename examples:
#   pool/main/l/linux-signed-amd64/linux-image-amd64_6.1.164-1_amd64.deb
#   pool/updates/main/l/linux-signed-amd64/linux-image-amd64_6.1.164-1_amd64.deb
# Returns: component letter srcpkg
parse_pool_path() {
    local filename="$1"
    # Strip leading "pool/" and optional dist subdir (e.g. "updates/"), then split
    # Remaining format: component/letter/srcpkg/binary_ver_arch.deb
    local stripped="${filename#pool/}"
    # If the next token is not a known component, skip one directory (the dist subdir)
    local first="${stripped%%/*}"
    if [[ "$first" != "main" && "$first" != "contrib" && "$first" != "non-free" \
       && "$first" != "non-free-firmware" && "$first" != "universe" \
       && "$first" != "restricted" && "$first" != "multiverse" ]]; then
        stripped="${stripped#*/}"  # skip the dist subdirectory
    fi
    local component="${stripped%%/*}"; stripped="${stripped#*/}"
    local letter="${stripped%%/*}";    stripped="${stripped#*/}"
    local srcpkg="${stripped%%/*}"
    echo "$component $letter $srcpkg"
}

print_links() {
    local pkg="$1" meta="$2" src_meta="$3" new_ver="$4"

    local homepage vcs_browser vcs_git bugs filename
    homepage="$(extract_field   "$meta"     "Homepage")"
    vcs_browser="$(extract_field "$src_meta" "Vcs-Browser")"
    vcs_git="$(extract_field    "$src_meta" "Vcs-Git")"
    bugs="$(extract_field       "$src_meta" "Bugs")"
    filename="$(extract_field   "$meta"     "Filename")"

    # Build exact changelog URLs from the pool path
    local component="" letter="" srcpkg=""
    if [[ -n "$filename" ]]; then
        read -r component letter srcpkg <<< "$(parse_pool_path "$filename")"
    fi

    # Strip epoch (e.g. "2:1.2.3-4" → "1.2.3-4") — epochs appear in versions but not filenames
    local ver_noepoch="${new_ver#*:}"

    echo -e "  ${BOLD}Package trackers:${RESET}"
    echo -e "    ${CYAN}Debian tracker:${RESET}   https://tracker.debian.org/pkg/${pkg}"
    echo -e "    ${CYAN}Debian packages:${RESET}  https://packages.debian.org/search?keywords=${pkg}"
    echo -e "    ${CYAN}Ubuntu packages:${RESET}  https://packages.ubuntu.com/search?keywords=${pkg}"

    if [[ -n "$homepage" ]]; then
        echo -e "    ${CYAN}Upstream homepage:${RESET} ${MAGENTA}${homepage}${RESET}"
    fi

    echo -e "\n  ${BOLD}Changelog (online):${RESET}"
    if [[ -n "$component" && -n "$letter" && -n "$srcpkg" ]]; then
        echo -e "    ${CYAN}Debian:${RESET} ${MAGENTA}https://metadata.ftp-master.debian.org/changelogs/${component}/${letter}/${srcpkg}/${pkg}_${ver_noepoch}_changelog${RESET}"
        echo -e "    ${CYAN}Ubuntu:${RESET} ${MAGENTA}https://changelogs.ubuntu.com/changelogs/pool/${component}/${letter}/${srcpkg}/${pkg}_${ver_noepoch}/changelog${RESET}"
    else
        # Fallback: guess with first letter and package name as source
        local fl="${pkg:0:1}"
        echo -e "    ${CYAN}Debian:${RESET} ${MAGENTA}https://metadata.ftp-master.debian.org/changelogs/main/${fl}/${pkg}/${pkg}_${ver_noepoch}_changelog${RESET}"
        echo -e "    ${CYAN}Ubuntu:${RESET} ${MAGENTA}https://changelogs.ubuntu.com/changelogs/pool/main/${fl}/${pkg}/${pkg}_${ver_noepoch}/changelog${RESET}"
    fi

    if [[ -n "$vcs_browser" || -n "$vcs_git" ]]; then
        echo -e "\n  ${BOLD}Source code:${RESET}"
        [[ -n "$vcs_browser" ]] && echo -e "    ${CYAN}Browse:${RESET} ${MAGENTA}${vcs_browser}${RESET}"
        [[ -n "$vcs_git"     ]] && echo -e "    ${CYAN}Clone:${RESET}  ${MAGENTA}${vcs_git}${RESET}"
    fi

    if [[ -n "$bugs" ]]; then
        echo -e "\n  ${BOLD}Bug tracker:${RESET}"
        echo -e "    ${MAGENTA}${bugs}${RESET}"
    fi
}

# ── Summary table ─────────────────────────────────────────────────────────────
print_summary_table() {
    local -n _rows="$1"
    printf '\n%b' "${BOLD}"
    printf '%-35s  %-30s  %-30s\n' "PACKAGE" "INSTALLED" "AVAILABLE"
    printf '%b' "${RESET}${DIM}"
    printf '%-35s  %-30s  %-30s\n' "$(printf '─%.0s' {1..35})" "$(printf '─%.0s' {1..30})" "$(printf '─%.0s' {1..30})"
    printf '%b' "${RESET}"
    for row in "${_rows[@]}"; do
        IFS='|' read -r pkg old new <<< "$row"
        printf "${BOLD}%-35s${RESET}  ${RED}%-30s${RESET}  ${GREEN}%-30s${RESET}\n" "$pkg" "$old" "$new"
    done
    echo
}

# ── Main ──────────────────────────────────────────────────────────────────────
main() {
    check_debian

    echo -e "\n${BOLD}${CYAN}  Update Sherlock${RESET}  —  Debian package upgrade investigator\n"

    # Refresh index unless --no-update is passed
    if [[ "${1:-}" != "--no-update" ]]; then
        info "Refreshing package index (sudo apt-get update)..."
        sudo apt-get update -qq 2>&1 | tail -3 || true
        echo
    fi

    info "Collecting upgradable packages..."
    mapfile -t packages < <(get_upgradable)

    if (( ${#packages[@]} == 0 )); then
        ok "All packages are up to date."
        exit 0
    fi

    info "Found ${BOLD}${#packages[@]}${RESET} package(s) with available updates."

    # ── Summary table ──
    print_summary_table packages

    # ── Per-package detail ──
    for entry in "${packages[@]}"; do
        IFS='|' read -r pkg old_ver new_ver <<< "$entry"

        echo -e "$DIVIDER"
        echo -e "${BOLD}  ${pkg}${RESET}"
        echo -e "  ${DIM}Installed:${RESET} ${RED}${old_ver}${RESET}"
        echo -e "  ${DIM}Available:${RESET} ${GREEN}${new_ver}${RESET}\n"

        meta="$(get_meta "$pkg")"
        src_meta="$(get_src_meta "$pkg")"

        section="$(extract_field "$meta" "Section")"
        desc="$(extract_desc "$meta")"
        [[ -n "$section" ]] && echo -e "  ${DIM}Section:${RESET} ${section}"
        [[ -n "$desc"    ]] && echo -e "  ${DIM}Summary:${RESET} ${desc}\n"

        echo -e "  ${BOLD}Links & source:${RESET}"
        print_links "$pkg" "$meta" "$src_meta" "$new_ver"

        echo -e "\n  ${BOLD}Changelog  (${RED}${old_ver}${RESET} → ${GREEN}${new_ver}${RESET}):${RESET}"
        fetch_changelog "$pkg" "$old_ver" | sed 's/^/  /'
        echo
    done

    echo -e "$DIVIDER"
    echo -e "\n${GREEN}${BOLD}Done.${RESET}  Run ${CYAN}sudo apt upgrade${RESET} to apply all updates.\n"
}

main "$@"
